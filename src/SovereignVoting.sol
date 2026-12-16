// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ISovereignVoting} from "./interfaces/ISovereignVoting.sol";
import {IOutcome} from "./interfaces/IOutcome.sol";
import {IStaking} from "./interfaces/IStaking.sol";
import {CommitItem, RevealItem} from "./interfaces/UnrigTypes.sol";
import {Windows} from "./lib/Windows.sol";
import {
    ZeroAddress,
    ZeroVote,
    MarketNotFound,
    MarketNotEnded,
    NotInCommitPhase,
    NotInRevealPhase,
    MarketLocked,
    NotCommitted,
    AlreadyRevealed,
    InvalidOption,
    HashMismatch
} from "./interfaces/UnrigErrors.sol";

/// @title SovereignVoting
/// @notice Community Sovereign Voting: commit-reveal voting and the per-market tally.
/// @custom:security-contact security@unrig.io
contract SovereignVoting is ISovereignVoting {
    // ----- Storage (each struct fits in one slot) -----
    struct Case {
        uint40 E;
        uint8 n;
        uint40 startTime;
        uint96 committed;
        uint8 leader;
        bool tie;
        bool opened;
    }

    struct Votes {
        uint96 revealed;
        uint96 topVotes;
    }

    struct CBallot {
        uint96 amount;
        uint8 option;
        bool revealed;
    }

    struct Agg {
        uint96 win;
        uint96 loss;
    }

    mapping(uint256 => Case) internal cases;
    mapping(uint256 => Votes) internal votesAgg;
    mapping(uint256 => mapping(address => bytes32)) internal commitHash;
    mapping(uint256 => mapping(address => CBallot)) internal ballot;
    mapping(uint256 => mapping(uint8 => uint96)) internal votes;
    mapping(uint32 => Agg) internal periodAggS; // the getter is periodAgg; the storage name differs to avoid a clash

    // ----- Constructor parameters (immutable) -----
    /// @inheritdoc ISovereignVoting
    address public immutable STAKING;
    /// @inheritdoc ISovereignVoting
    address public immutable OUTCOME;
    uint256 internal constant H168 = Windows.B168;

    uint256 internal immutable U0;

    /// keccak256("unrig.lock.court") (inline assembly accepts only a literal constant; the preimage is given here)
    bytes32 private constant LOCK_SLOT = 0x590d5b1064ba23664ed6d2c703d44a728812c48b3ca7b75fd3bd48be44296ff7;

    modifier nonReentrant() {
        assembly {
            if tload(LOCK_SLOT) {
                mstore(0, 0xed3ba6a6) // Reentrant()
                revert(0x1c, 4)
            }
            tstore(LOCK_SLOT, 1)
        }
        _;
        assembly {
            tstore(LOCK_SLOT, 0)
        }
    }

    /// @dev Makes no external calls and emits no events.
    /// Reverts: ZeroAddress if staking_ or outcome_ is the zero address.
    /// @param staking_ This version's Staking contract, which escrows the votes.
    /// @param outcome_ This version's Outcome contract.
    /// @param u0_ Start of staking period 0 (same value as Staking's ORIGIN; not checked here).
    constructor(address staking_, address outcome_, uint256 u0_) {
        if (staking_ == address(0) || outcome_ == address(0)) revert ZeroAddress();
        STAKING = staking_;
        OUTCOME = outcome_;
        U0 = u0_;
    }

    /// @inheritdoc ISovereignVoting
    function ORIGIN() external view returns (uint256) {
        return U0;
    }

    // ----- Internal -----

    /// @dev Contribution to the period aggregate: success -> (topVotes, committed - topVotes);
    /// failure -> (0, committed - revealed)
    function _contrib(Case memory c, Votes memory v) internal pure returns (uint96 win, uint96 loss) {
        if (!Windows.govFailed(v.topVotes, c.tie)) {
            win = v.topVotes;
            loss = c.committed - v.topVotes;
        } else {
            loss = c.committed - v.revealed;
        }
    }

    function _keyOf(uint40 e) internal view returns (uint32) {
        return uint32(Windows.per(uint256(e) + H168, U0));
    }

    function _bumpAgg(uint32 g, uint96 w0, uint96 l0, uint96 w1, uint96 l1) internal {
        if (w0 == w1 && l0 == l1) return;
        Agg memory a = periodAggS[g];
        // Checked arithmetic; (w0, l0) is this market's contribution already included in the aggregate.
        periodAggS[g] = Agg(a.win - w0 + w1, a.loss - l0 + l1);
    }

    /// @dev Leader update: leader increases / new leader / tie / unchanged
    function _updateLeader(Case memory c, Votes memory v, uint8 option, uint96 x) internal pure {
        if (x > v.topVotes) {
            v.topVotes = x;
            c.leader = option;
            c.tie = false;
        } else if (x == v.topVotes && option != c.leader) {
            c.tie = true;
        }
    }

    // ----- User write entry points -----

    /// @inheritdoc ISovereignVoting
    function commit(uint256 mid, bytes32 hash, uint96 amount, uint32 maxClassify) external nonReentrant {
        _commitOne(msg.sender, mid, hash, amount, maxClassify);
    }

    /// @inheritdoc ISovereignVoting
    function commitMany(CommitItem[] calldata items) external nonReentrant {
        for (uint256 i = 0; i < items.length; ++i) {
            _commitOne(msg.sender, items[i].mid, items[i].hash, items[i].amount, items[i].maxClassify);
        }
    }

    function _commitOne(address voter, uint256 mid, bytes32 hash, uint96 amount, uint32 maxClassify) internal {
        uint96 prev = ballot[mid][voter].amount;
        uint40 nowTs = uint40(block.timestamp);
        if (amount == 0) revert ZeroVote();

        Case memory c = cases[mid];
        if (!c.opened) {
            c = _openCase(mid);
        } else if (!Windows.commitOpen(nowTs, c.E)) {
            revert NotInCommitPhase();
        }

        _writeCommit(c, mid, voter, hash, amount, prev);

        // last step; Staking errors bubble up unchanged
        IStaking(STAKING).setVoteEscrow(voter, mid, amount, uint40(uint256(c.E) + H168), c.startTime, maxClassify);
    }

    /// @dev First commit of a case: the only place Outcome is read
    function _openCase(uint256 mid) internal view returns (Case memory c) {
        (uint8 code, uint8 src, uint40 e, uint8 n, uint40 st) = IOutcome(OUTCOME).commitGate(mid);
        if (code == 1) revert MarketNotFound(mid);
        if (code == 2) revert MarketNotEnded(mid);
        if (code == 3) revert NotInCommitPhase();
        if (code == 4) revert MarketLocked(src);
        c = Case({E: e, n: n, startTime: st, committed: 0, leader: 0, tie: false, opened: true});
    }

    function _writeCommit(Case memory c, uint256 mid, address voter, bytes32 hash, uint96 amount, uint96 prev)
        internal
    {
        Votes memory v = votesAgg[mid]; // always (0, 0) during the commit phase
        (uint96 w0, uint96 l0) = _contrib(c, v);
        c.committed = c.committed - prev + amount;
        (uint96 w1, uint96 l1) = _contrib(c, v);
        _bumpAgg(_keyOf(c.E), w0, l0, w1, l1);

        cases[mid] = c;
        commitHash[mid][voter] = hash;
        ballot[mid][voter] = CBallot({amount: amount, option: 0, revealed: false});
        emit VoteCommitted(mid, voter, amount);
    }

    /// @inheritdoc ISovereignVoting
    function withdrawCommit(uint256 mid) external nonReentrant {
        uint40 nowTs = uint40(block.timestamp);
        Case memory c = cases[mid];
        if (!c.opened || !Windows.commitOpen(nowTs, c.E)) revert NotInCommitPhase();
        uint96 a = ballot[mid][msg.sender].amount;
        if (a == 0) revert NotCommitted();

        Votes memory v = votesAgg[mid];
        (uint96 w0, uint96 l0) = _contrib(c, v);
        c.committed -= a;
        (uint96 w1, uint96 l1) = _contrib(c, v);
        _bumpAgg(_keyOf(c.E), w0, l0, w1, l1);

        cases[mid] = c;
        delete ballot[mid][msg.sender];
        delete commitHash[mid][msg.sender];
        emit VoteWithdrawn(mid, msg.sender, a);

        IStaking(STAKING).setVoteEscrow(msg.sender, mid, 0, uint40(uint256(c.E) + H168), c.startTime, 0);
    }

    /// @inheritdoc ISovereignVoting
    function reveal(uint256 mid, uint8 option, bytes32 salt) external nonReentrant {
        (Case memory c, Votes memory v, uint96 w0, uint96 l0) = _revealPre(mid);
        uint8 code = _reveal(c, v, mid, msg.sender, option, salt);
        if (code == 1) revert NotCommitted();
        if (code == 2) revert AlreadyRevealed();
        if (code == 3) revert InvalidOption();
        if (code == 4) revert HashMismatch();
        _revealPost(mid, c, v, w0, l0);
    }

    /// @inheritdoc ISovereignVoting
    function revealFor(uint256 mid, RevealItem[] calldata items) external nonReentrant returns (uint8[] memory status) {
        (Case memory c, Votes memory v, uint96 w0, uint96 l0) = _revealPre(mid);
        status = new uint8[](items.length);
        for (uint256 i = 0; i < items.length; ++i) {
            uint8 code = _reveal(c, v, mid, items[i].voter, items[i].option, items[i].salt);
            if (code != 0) {
                status[i] = code;
                emit RevealSkipped(mid, items[i].voter, code); // skipped by a business rule; no try/catch
            }
        }
        _revealPost(mid, c, v, w0, l0);
    }

    function _revealPre(uint256 mid) internal view returns (Case memory c, Votes memory v, uint96 w0, uint96 l0) {
        uint40 nowTs = uint40(block.timestamp);
        c = cases[mid];
        if (!c.opened || !Windows.revealOpen(nowTs, c.E)) revert NotInRevealPhase();
        v = votesAgg[mid];
        (w0, l0) = _contrib(c, v);
    }

    function _reveal(Case memory c, Votes memory v, uint256 mid, address voter, uint8 option, bytes32 salt)
        internal
        returns (uint8)
    {
        CBallot memory b = ballot[mid][voter];
        if (b.amount == 0) return 1;
        if (b.revealed) return 2;
        if (option > c.n) return 3;
        if (keccak256(abi.encode(block.chainid, address(this), mid, voter, option, salt)) != commitHash[mid][voter]) {
            return 4;
        }

        b.revealed = true;
        b.option = option;
        ballot[mid][voter] = b;
        uint96 x = votes[mid][option] + b.amount;
        votes[mid][option] = x;
        v.revealed += b.amount;
        _updateLeader(c, v, option, x);
        emit VoteRevealed(mid, voter, option, b.amount);
        return 0;
    }

    function _revealPost(uint256 mid, Case memory c, Votes memory v, uint96 w0, uint96 l0) internal {
        (uint96 w1, uint96 l1) = _contrib(c, v);
        _bumpAgg(_keyOf(c.E), w0, l0, w1, l1);
        cases[mid] = c;
        votesAgg[mid] = v;
    }

    // ----- Pure storage-read views (no lock, never revert) -----

    /// @inheritdoc ISovereignVoting
    function tallyOf(uint256 mid)
        external
        view
        returns (uint96 topVotes, bool tie, uint8 leader, uint96 committed, uint96 revealed)
    {
        Case memory c = cases[mid];
        Votes memory v = votesAgg[mid];
        return (v.topVotes, c.tie, c.leader, c.committed, v.revealed);
    }

    /// @inheritdoc ISovereignVoting
    function periodAgg(uint32 g) external view returns (uint96 win, uint96 loss) {
        Agg memory a = periodAggS[g];
        return (a.win, a.loss);
    }

    /// @inheritdoc ISovereignVoting
    function ballotOf(uint256 mid, address voter) external view returns (uint96 amount, bool revealed, uint8 option) {
        CBallot memory b = ballot[mid][voter];
        return (b.amount, b.revealed, b.option);
    }

    /// @inheritdoc ISovereignVoting
    function verdictOf(uint256 mid) external view returns (bool failed, uint8 winner) {
        Case memory c = cases[mid];
        failed = Windows.govFailed(votesAgg[mid].topVotes, c.tie);
        winner = c.leader;
    }

    /// @inheritdoc ISovereignVoting
    function caseOf(uint256 mid) external view returns (uint40 E, uint8 n, uint40 startTime, bool opened, uint32 g) {
        Case memory c = cases[mid];
        return (c.E, c.n, c.startTime, c.opened, c.opened ? _keyOf(c.E) : uint32(0));
    }

    /// @inheritdoc ISovereignVoting
    function commitHashOf(uint256 mid, address voter) external view returns (bytes32) {
        return commitHash[mid][voter];
    }

    /// @inheritdoc ISovereignVoting
    function votesOf(uint256 mid, uint8 option) external view returns (uint96) {
        return votes[mid][option];
    }
}
