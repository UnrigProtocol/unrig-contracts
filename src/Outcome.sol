// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {PayIn, Status, Source, UmaState, Phase, CommitGateCode} from "./interfaces/UnrigTypes.sol";
import {LocalInfo} from "./interfaces/LensTypes.sol";
import {IOutcome} from "./interfaces/IOutcome.sol";
import {IMarkets} from "./interfaces/IMarkets.sol";
import {IAdmin} from "./interfaces/IAdmin.sol";
import {ISovereignVoting} from "./interfaces/ISovereignVoting.sol";
import {IUmaAdapter} from "./interfaces/IUmaAdapter.sol";
import {Windows} from "./lib/Windows.sol";
import {
    MarketNotFound,
    MarketNotEnded,
    InvalidOption,
    MarketLocked,
    AlreadyReported,
    CreatorExclusivePeriod,
    CreatorCannotReportVoid,
    CreatorCannotBackupReport,
    CreatorDidNotReport,
    ReportWindowClosed,
    NoReportToChallenge,
    ChallengeWindowClosed,
    SameOptionAsCurrent,
    NotInClosingChallengePeriod,
    NoReportBeforeClosingChallenge,
    NotInUmaWindow,
    DuplicateUmaRequest,
    UnauthorizedAdapter,
    Reentrant,
    ZeroAddress
} from "./interfaces/UnrigErrors.sol";

/// @title Outcome
/// @notice Local reporting, UMA external arbitration requests, and the resolution status of each market.
/// @dev State: Local (one slot), UmaReq (one slot), UmaLock (one slot), assertionId (one slot).
/// Write entry points: report, challenge, closingChallenge, initiateUma, deliverUma.
/// Errors are declared only in UnrigErrors.sol.
/// @custom:security-contact security@unrig.io
contract Outcome is IOutcome {
    // ----- Constructor parameters (public getters of the same name) -----
    /// @inheritdoc IOutcome
    address public immutable override MARKETS;
    /// @inheritdoc IOutcome
    address public immutable override ADMIN;
    /// @inheritdoc IOutcome
    address public immutable override VOTING;
    // Resolution window endpoints (seconds after endTime), taken from Windows.
    uint256 internal constant H12 = Windows.B12;
    uint256 internal constant H48 = Windows.B48;
    uint256 internal constant H108 = Windows.B108;
    uint256 internal constant H120 = Windows.B120;
    uint256 internal constant H144 = Windows.B144;
    uint256 internal constant H168 = Windows.B168;

    /// Reentrancy lock slot: keccak256("unrig.lock.outcome"), written as a hex literal
    bytes32 internal constant LOCK_SLOT = 0xc8b10c0a63f33574cde124392ec171e16403669ae04f9c745f01116b9acee01b;

    /// @inheritdoc IOutcome
    /// @custom:impl The three paragraphs of the Standard Protocol Clause (WP Ch.8, "When Void Must Be Selected")
    /// joined with LF, as UTF-8: 1,021 bytes.
    bytes public constant override PROTOCOL_CLAUSE = "Standard Protocol Clause: The market outcome MUST be \"Void\" if ANY of the following conditions "
        "apply.\nCategory A \xe2\x80\x94 Result does not exist or cannot be determined: (1) The event outcome is "
        "ambiguous. (2) Data sources are inaccessible or contradictory. (3) The event is cancelled without a "
        "pre-defined rule. (4) The actual outcome does not correspond to any of the available options. (5) "
        "The outcome cannot be independently verified through publicly accessible information.\nCategory B "
        "\xe2\x80\x94 Market creates destructive incentive: The market creates a direct financial incentive for a "
        "participant to cause harm to a specific identifiable target. This condition is met when BOTH are "
        "true: (a) the market identifies a specific target, including but not limited to a person, group, "
        "organization, facility, location, or asset, AND (b) a participant could directly cause the outcome "
        "through harmful acts, including but not limited to: violence, threats, arson, sabotage, hacking, "
        "kidnapping, blackmail, fraud, or privacy violation.";

    // ----- State -----
    struct Local {
        address reporter; // submitter of the currently published result
        uint8 option; // currently published option 0..n (n = Void)
        bool hasReport;
        // contested: someone posted a closing challenge with a different option during the Closing Challenge Period
        // before the verification window expired
        bool contested;
        bool creatorReported; // the creator reported during the creator exclusive reporting period
        uint40 deadlineAt; // expiry time of the current result's verification window
    }

    mapping(uint256 => Local) internal local;

    struct UmaReq {
        address adapter; // adapter used at initiation; non-zero means already requested (permanent de-duplication)
        UmaState state; // NONE -> PENDING -> one of the final states
        uint40 arrivalAt;
    }

    mapping(uint256 => mapping(uint8 => UmaReq)) internal umaReq;
    mapping(uint256 => mapping(uint8 => bytes32)) internal umaAssertionId;

    /// UMA lock: `set` is true once a UMA result has been written.
    struct UmaLock {
        bool set;
        uint8 option;
        uint40 lockAt;
    }

    mapping(uint256 => UmaLock) internal umaLock;

    /// Output of _natural (a memory struct because of the legacy pipeline's 16-slot stack limit)
    struct Nat {
        uint8 st;
        uint8 result;
        uint8 src;
        uint40 lockAt;
    }

    /// @dev Outcome makes no external calls in the constructor and emits no events.
    /// Reverts: ZeroAddress if any argument is the zero address.
    /// @param markets This version's Markets; immutable.
    /// @param admin This version's Admin; immutable.
    /// @param voting This version's Community Sovereign Voting; immutable.
    constructor(address markets, address admin, address voting) {
        if (markets == address(0) || admin == address(0) || voting == address(0)) revert ZeroAddress();
        MARKETS = markets;
        ADMIN = admin;
        VOTING = voting;
    }

    /// @dev Transient-storage lock, listed first among modifiers; the early returns in deliverUma still clear it
    modifier nonReentrant() {
        bytes32 s = LOCK_SLOT;
        bool held;
        assembly ("memory-safe") {
            held := tload(s)
        }
        if (held) revert Reentrant();
        assembly ("memory-safe") {
            tstore(s, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(s, 0)
        }
    }

    // ----- Shared internal functions (each rule implemented once) -----

    /// @dev Checks only the two locks: the UMA lock first, then the local lock
    function _lockOf(uint256 mid, uint40 nowTs)
        internal
        view
        returns (bool locked, uint8 result, uint8 src, uint40 lockAt)
    {
        UmaLock storage M = umaLock[mid];
        if (M.set) return (true, M.option, uint8(Source.UMA), M.lockAt);
        Local storage L = local[mid];
        if (L.hasReport && !L.contested && nowTs >= L.deadlineAt) {
            return (true, L.option, uint8(Source.LOCAL), L.deadlineAt);
        }
        return (false, 0, 0, 0);
    }

    /// @dev Resolution status, result, source and lock time at block.timestamp
    function _natural(uint256 mid, uint40 endTime) internal view returns (Nat memory v) {
        if (block.timestamp < endTime) {
            v.st = uint8(Status.OPEN);
            return v;
        }
        uint40 nowTs = uint40(block.timestamp);
        (bool locked, uint8 r, uint8 s, uint40 lu) = _lockOf(mid, nowTs);
        if (locked) {
            v.st = uint8(Status.LOCKED);
            v.result = r;
            v.src = s;
            v.lockAt = lu;
            return v;
        }
        uint256 R = uint256(endTime) + H168; // computed in uint256
        if (nowTs < R) {
            v.st = uint8(Status.RESOLVING);
            return v;
        }
        (uint96 top, bool tie, uint8 leader,,) = ISovereignVoting(VOTING).tallyOf(mid); // pure storage read
        v.src = uint8(Source.VOTE);
        v.lockAt = uint40(R);
        if (Windows.govFailed(top, tie)) {
            v.st = uint8(Status.GOV_FAILED);
        } else {
            v.st = uint8(Status.LOCKED);
            v.result = leader;
        }
    }

    /// @inheritdoc IOutcome
    /// @custom:impl The single external resolution predicate.
    function resolution(uint256 mid)
        external
        view
        override
        returns (uint8 status, uint8 result, uint8 source, uint40 lockAt)
    {
        (address creator, uint40 endTime,,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (0, 0, 0, 0);
        Nat memory v = _natural(mid, endTime);
        return (v.st, v.result, v.src, v.lockAt);
    }

    // ----- Common checks -----

    function _common(uint256 mid, uint8 option)
        internal
        view
        returns (address creator, uint8 n, uint40 nowTs, uint256 off)
    {
        nowTs = uint40(block.timestamp);
        uint40 endTime;
        (creator, endTime, n,) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) revert MarketNotFound(mid);
        if (block.timestamp < endTime) revert MarketNotEnded(mid);
        if (option > n) revert InvalidOption();
        Nat memory v = _natural(mid, endTime);
        if (v.st != uint8(Status.RESOLVING)) revert MarketLocked(v.src);
        off = uint256(nowTs) - endTime;
    }

    // ----- report -----

    /// @inheritdoc IOutcome
    function report(uint256 mid, uint8 option, PayIn payIn) external override nonReentrant {
        (address creator, uint8 n, uint40 nowTs, uint256 off) = _common(mid, option);
        Local storage L = local[mid];
        if (L.hasReport) revert AlreadyReported();
        uint40 deadline = uint40(uint256(nowTs) + H12);
        if (off < H12) {
            // creator exclusive reporting period (WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)")
            if (msg.sender != creator) revert CreatorExclusivePeriod();
            if (option == n) revert CreatorCannotReportVoid();
            local[mid] = Local(msg.sender, option, true, false, true, deadline);
            emit ResultReported(mid, msg.sender, option, deadline);
            // the 100 USDC bond was paid at creation; only the option is bound; payIn is ignored
            IMarkets(MARKETS).bindCreatorBond(mid, option);
        } else if (off < H108) {
            // backup reporting (WP Ch.4, "Backup Reporting Period (12 – 108 hours)");
            // Void may be reported (WP Ch.4, "5. Special Cases")
            if (msg.sender == creator) revert CreatorCannotBackupReport();
            local[mid] = Local(msg.sender, option, true, false, false, deadline);
            emit ResultReported(mid, msg.sender, option, deadline);
            IMarkets(MARKETS).depositBond(mid, msg.sender, option, payIn); // last step
        } else {
            revert ReportWindowClosed();
        }
    }

    // ----- challenge -----

    /// @inheritdoc IOutcome
    function challenge(uint256 mid, uint8 option, PayIn payIn) external override nonReentrant {
        (address creator, uint8 n, uint40 nowTs, uint256 off) = _common(mid, option);
        Local storage L = local[mid];
        if (!L.hasReport) revert NoReportToChallenge();
        if (off >= H108) revert ChallengeWindowClosed();
        if (msg.sender == creator) {
            if (!L.creatorReported) revert CreatorDidNotReport();
            if (option == n) revert CreatorCannotReportVoid();
        }
        if (option == L.option) revert SameOptionAsCurrent();
        uint40 deadline = uint40(uint256(nowTs) + H12);
        L.reporter = msg.sender;
        L.option = option;
        L.deadlineAt = deadline; // contested is always false here
        emit ResultChallenged(mid, msg.sender, option, deadline);
        IMarkets(MARKETS).depositBond(mid, msg.sender, option, payIn);
    }

    // ----- closingChallenge: challenge the current report during the Closing Challenge Period [108h, 120h),
    //       only in a market where a result was submitted before 108h -----

    /// @inheritdoc IOutcome
    function closingChallenge(uint256 mid, uint8 option, PayIn payIn) external override nonReentrant {
        (address creator, uint8 n,, uint256 off) = _common(mid, option);
        Local storage L = local[mid];
        // WP Ch.4, "Closing Challenge Period (108 – 120 hours)";
        // WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)";
        // WP Ch.4, "Timeline Overview"
        if (!(off >= H108 && off < H120)) revert NotInClosingChallengePeriod();
        // A market where nobody submitted a result before 108h takes no closing challenges (the whitepaper does not
        // state this precondition; see docs/known-issues.md). hasReport is set only by report before 108h
        // and never cleared, so here it means "a result was submitted before 108h". Such a market ends by UMA,
        // Community Sovereign Voting or governance failure, and the creator's 100 goes to the treasury
        // (WP Ch.4, "Bond Pool Settlement Rules").
        if (!L.hasReport) revert NoReportBeforeClosingChallenge();
        if (msg.sender == creator) {
            if (!L.creatorReported) revert CreatorDidNotReport();
            if (option == n) revert CreatorCannotReportVoid();
        }
        bool nowContested;
        // mutual exclusion is against the currently published result
        if (option == L.option) revert SameOptionAsCurrent();
        if (!L.contested) {
            L.contested = true; // nowTs < deadlineAt holds here (otherwise the market would already be locked)
            nowContested = true;
        }
        emit ClosingChallenged(mid, msg.sender, option, nowContested);
        IMarkets(MARKETS).depositBond(mid, msg.sender, option, payIn);
        // reporter, option and deadlineAt are not changed
    }

    // ----- initiateUma (payable; msg.value is forwarded unchanged to the adapter) -----

    /// @inheritdoc IOutcome
    function initiateUma(uint256 mid, uint8 option) external payable override nonReentrant {
        (, uint8 n,, uint256 off) = _common(mid, option);
        // WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)";
        // WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)"
        if (!(off >= H48 && off < H120)) revert NotInUmaWindow();
        UmaReq storage q = umaReq[mid][option];
        if (q.adapter != address(0)) revert DuplicateUmaRequest(); // permanent de-duplication
        address adapter = IAdmin(ADMIN).umaAdapter(); // the single UMA adapter fixed at deployment; never zero
        q.adapter = adapter; // write the de-duplication slot first
        q.state = UmaState.PENDING;
        bytes32 id = IUmaAdapter(adapter).submit{value: msg.value}(mid, option, n, msg.sender);
        umaAssertionId[mid][option] = id; // can only be written after submit returns
        emit UmaRequested(mid, option, msg.sender, adapter, id, msg.value);
    }

    // ----- deliverUma: delivery rules, checked top to bottom; the first match applies -----

    /// @inheritdoc IOutcome
    function deliverUma(uint256 mid, uint8 option, bool truthful) external override nonReentrant {
        UmaReq storage q = umaReq[mid][option];
        // not the requesting adapter (includes never requested: adapter == 0)
        if (msg.sender != q.adapter) revert UnauthorizedAdapter();
        if (q.state != UmaState.PENDING) {
            emit UmaDuplicateIgnored(mid, option); // already delivered
            return;
        }
        uint40 nowTs = uint40(block.timestamp);
        q.arrivalAt = nowTs; // every rule below records arrivalAt = nowTs (same slot as state)
        if (!truthful) {
            q.state = UmaState.REJECTED;
            emit UmaAssertionRejected(mid, option, nowTs);
            return;
        }
        (, uint40 endTime,,) = IMarkets(MARKETS).brief(mid); // a request exists => the market exists and has ended
        if (nowTs >= uint256(endTime) + H120) {
            q.state = UmaState.LATE; // at or after 120h: recorded only
            emit UmaLateIgnored(mid, option, nowTs);
            return;
        }
        (bool locked,, uint8 src,) = _lockOf(mid, nowTs);
        if (locked) {
            q.state = UmaState.IGNORED_LOCKED; // already locked by another path
            emit UmaIgnoredLocked(mid, option, src, nowTs);
            return;
        }
        umaLock[mid] = UmaLock(true, option, nowTs); // UMA locks the result at nowTs
        q.state = UmaState.LOCKED;
        emit UmaResultLocked(mid, option, nowTs);
    }

    // ----- commitGate -----

    /// @inheritdoc IOutcome
    function commitGate(uint256 mid)
        external
        view
        override
        returns (uint8 code, uint8 source, uint40 E, uint8 n, uint40 startTime)
    {
        (address creator, uint40 endTime, uint8 nn, uint40 st) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return (uint8(CommitGateCode.NOT_FOUND), 0, 0, 0, 0);
        if (block.timestamp < endTime) return (uint8(CommitGateCode.NOT_ENDED), 0, 0, 0, 0);
        uint40 nowTs = uint40(block.timestamp);
        (bool locked,, uint8 src,) = _lockOf(mid, nowTs);
        if (locked) return (uint8(CommitGateCode.LOCKED), src, 0, 0, 0);
        if (!Windows.commitOpen(nowTs, endTime)) return (uint8(CommitGateCode.NOT_IN_COMMIT_PHASE), 0, 0, 0, 0);
        return (uint8(CommitGateCode.OPEN), 0, endTime, nn, st);
    }

    // ----- Other views -----

    struct PhaseOut {
        uint8 ph;
        uint40 E;
        uint40 nextAt;
        uint8 option;
        bool hasReport;
        bool contested;
        bool creatorReported;
        uint40 deadlineAt;
    }

    /// @inheritdoc IOutcome
    function phase(uint256 mid)
        external
        view
        override
        returns (
            uint8 ph,
            uint40 E,
            uint40 nextAt,
            uint8 option,
            bool hasReport,
            bool contested,
            bool creatorReported,
            uint40 deadlineAt
        )
    {
        PhaseOut memory p = _phase(mid);
        return (p.ph, p.E, p.nextAt, p.option, p.hasReport, p.contested, p.creatorReported, p.deadlineAt);
    }

    function _phase(uint256 mid) internal view returns (PhaseOut memory p) {
        (address creator, uint40 endTime,, uint40 startTime) = IMarkets(MARKETS).brief(mid);
        if (creator == address(0)) return p; // 0: market does not exist
        Local storage L = local[mid];
        p.option = L.option;
        p.hasReport = L.hasReport;
        p.contested = L.contested;
        p.creatorReported = L.creatorReported;
        p.deadlineAt = L.deadlineAt;
        uint40 nowTs = uint40(block.timestamp);
        Nat memory v = _natural(mid, endTime);
        uint8 st = v.st;
        if (block.timestamp >= endTime) p.E = endTime; // E is returned for locked markets too
        if (st == uint8(Status.LOCKED)) {
            p.ph = uint8(Phase.LOCKED);
        } else if (st == uint8(Status.GOV_FAILED)) {
            p.ph = uint8(Phase.GOV_FAILED);
        } else if (block.timestamp < startTime) {
            p.ph = uint8(Phase.NOT_STARTED);
        } else if (block.timestamp < endTime) {
            p.ph = uint8(Phase.TRADING);
        } else {
            (p.ph, p.nextAt) = _slot(uint256(nowTs) - p.E, p.E);
        }
    }

    /// @dev Phase 3-8 during resolution and the next fixed boundary
    function _slot(uint256 off, uint256 E) internal pure returns (uint8 ph, uint40 nextAt) {
        if (off < H12) return (uint8(Phase.CREATOR_EXCLUSIVE), uint40(E + H12));
        if (off < H48) return (uint8(Phase.BACKUP), uint40(E + H48));
        if (off < H108) return (uint8(Phase.BACKUP_UMA), uint40(E + H108));
        if (off < H120) return (uint8(Phase.CLOSING_CHALLENGE_UMA), uint40(E + H120));
        if (off < H144) return (uint8(Phase.COMMIT), uint40(E + H144));
        return (uint8(Phase.REVEAL), uint40(E + H168));
    }

    /// @inheritdoc IOutcome
    function localView(uint256 mid) external view override returns (LocalInfo memory) {
        Local storage L = local[mid];
        return LocalInfo(L.reporter, L.option, L.hasReport, L.contested, L.creatorReported, L.deadlineAt);
    }

    /// @inheritdoc IOutcome
    function umaRequest(uint256 mid, uint8 option)
        external
        view
        override
        returns (address adapter, uint8 state, uint40 arrivalAt, bytes32 assertionId)
    {
        UmaReq storage q = umaReq[mid][option];
        return (q.adapter, uint8(q.state), q.arrivalAt, umaAssertionId[mid][option]);
    }
}
