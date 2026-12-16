// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {
    PayIn,
    PayOut,
    Debit,
    Receipt,
    SettleOrder,
    SettleInputs,
    ClaimInputs
} from "../../src/interfaces/UnrigTypes.sol";
import {Settlement} from "../../src/Settlement.sol";
import {Outcome} from "../../src/Outcome.sol";

/// Callee stubs shared by the Settlement and Outcome test groups (each caller sets up its own stubs, so they are
/// not in test/base/). Each stub implements only what the contract under test calls; return values are settable.
/// Where gas is concerned they stay close to the real contracts:
/// Markets' settleInputs / claimInputs read from a storage struct (cold slot count on the same order as the real
/// Markets); applySettlement / payClaims only write a few accounting slots. The real Markets' transfers, minting,
/// injection and _pay are not here.

/// Admin stub
contract AdminStub {
    uint40 public comp;
    address public adapter; // both fields share one slot (5+20 = 25 bytes)
    mapping(address => uint32) public promoterId;

    function setComp(uint40 c) external {
        comp = c;
    }

    function setAdapter(address a) external {
        adapter = a;
    }

    function setPromoter(address a, uint32 id) external {
        promoterId[a] = id;
    }

    function umaAdapter() external view returns (address) {
        return adapter;
    }
}

/// SovereignVoting stub: tallyOf is settable
contract VotingStub {
    struct Tally {
        uint96 top;
        bool tie;
        uint8 leader;
    }

    mapping(uint256 => Tally) internal t;

    function setTally(uint256 mid, uint96 top, bool tie, uint8 leader) external {
        t[mid] = Tally(top, tie, leader);
    }

    function tallyOf(uint256 mid) external view returns (uint96, bool, uint8, uint96, uint96) {
        Tally storage x = t[mid];
        return (x.top, x.tie, x.leader, 0, 0);
    }
}

/// Converter stub: the two read-only queries of the USDC rail (TO18 = 1e12, same as Fixture)
contract ConverterStub {
    uint8 public rail;

    function setRail(uint8 r) external {
        rail = r;
    }

    function quoteUsdcOut(uint256 amount) external pure returns (uint256, uint256) {
        return (amount / 1e12, amount % 1e12);
    }

    function usdcOutStatus(address, uint256) external view returns (uint8) {
        return rail;
    }
}

/// Markets stub: brief / textRef / settleInputs / claimInputs / applySettlement / payClaims / depositBond /
/// bindCreatorBond
/// Stand-in for Token + EarlyRewards: for an unsettled market, Settlement's claim preview computes Early Rewards on the
/// spot (reads `Markets.TOKEN()`, `Token.earlyRewards()`, `minted()`, `allocated()`, `quoteAllocate`).
/// This stub returns 0 for all of them: the Early Rewards rules are tested against the real contract in
/// `EarlyRewards.t`; here the preview only needs to run.
contract EarlyTokenStub {
    function earlyRewards() external view returns (address) {
        return address(this);
    }

    function minted() external pure returns (uint256) {
        return 0;
    }

    function allocated() external pure returns (uint256) {
        return 0;
    }

    function quoteAllocate(uint256, uint256, uint256, uint256) external pure returns (uint256) {
        return 0;
    }
}

contract MarketsStub {
    address public TOKEN = address(new EarlyTokenStub());

    struct Brief {
        address creator;
        uint40 endTime;
        uint8 n;
        uint40 startTime;
    }

    mapping(uint256 => Brief) internal briefs;
    mapping(uint256 => SettleInputs) internal si;
    mapping(uint256 => mapping(uint8 => ClaimInputs)) internal ci; // set per InputKind
    mapping(uint256 => uint256) public bondEntries;
    mapping(uint256 => mapping(uint8 => uint256)) public bondShares;
    mapping(uint256 => bool) public creatorBondBound;
    mapping(uint256 => uint8) public creatorBondOption;
    mapping(uint256 => SettleOrder) public lastOrder;
    mapping(uint256 => bool) public applied;
    uint256 public payCalls;
    address public lastPayee;
    Debit[] public lastDebits;
    mapping(uint256 => bytes32) internal textHash;
    mapping(uint256 => uint32) internal textLen;
    mapping(uint256 => address[]) internal chunks;

    // ───── Setters ─────
    function setBrief(uint256 mid, address creator, uint40 endTime, uint8 n, uint40 startTime) external {
        briefs[mid] = Brief(creator, endTime, n, startTime);
    }

    function setSettleInputs(uint256 mid, SettleInputs calldata s) external {
        si[mid] = s;
    }

    function setClaimInputs(uint256 mid, uint8 kind, ClaimInputs calldata c) external {
        ci[mid][kind] = c;
    }

    /// Writes the text to code storage the way market creation does: each chunk's runtime code = 0x00 ‖ data,
    /// chunk ≤ 24,000 bytes
    function setText(uint256 mid, string calldata title, string calldata desc, string[] calldata labels) external {
        bytes memory blob = abi.encode(title, desc, labels);
        textHash[mid] = keccak256(blob);
        textLen[mid] = uint32(blob.length);
        delete chunks[mid];
        uint256 off;
        while (off < blob.length) {
            uint256 sz = blob.length - off > 24_000 ? 24_000 : blob.length - off;
            bytes memory rt = new bytes(sz + 1);
            for (uint256 i = 0; i < sz; ++i) {
                rt[i + 1] = blob[off + i];
            }
            chunks[mid].push(_deploy(rt));
            off += sz;
        }
    }

    function _deploy(bytes memory rt) internal returns (address a) {
        // PUSH2 len · DUP1 · PUSH1 0x0c · PUSH1 0 · CODECOPY · PUSH1 0 · RETURN · <rt>
        bytes memory init = abi.encodePacked(
            hex"61", uint16(rt.length), hex"80", hex"600c", hex"6000", hex"39", hex"6000", hex"f3", rt
        );
        assembly ("memory-safe") {
            a := create(0, add(init, 32), mload(init))
        }
        require(a != address(0), "MarketsStub: chunk");
    }

    // ───── IMarkets functions called by the contract under test ─────
    function brief(uint256 mid) external view returns (address, uint40, uint8, uint40) {
        Brief storage b = briefs[mid];
        return (b.creator, b.endTime, b.n, b.startTime);
    }

    function textRef(uint256 mid) external view returns (bytes32, uint32, address[] memory) {
        return (textHash[mid], textLen[mid], chunks[mid]);
    }

    function settleInputs(uint256 mid, uint8) external view returns (SettleInputs memory) {
        return si[mid];
    }

    function claimInputs(uint256 mid, address, uint8 kind, uint8, uint32) external view returns (ClaimInputs memory) {
        return ci[mid][kind];
    }

    function applySettlement(uint256 mid, SettleOrder calldata o) external {
        require(!applied[mid], "MarketsStub: applied");
        applied[mid] = true;
        lastOrder[mid] = o; // eight slots; the real Markets also does protocol transfers, releaseAndMint, inject
    }

    /// Receipt computed here (this stub assumes every option pool role is STABLE-denominated, consistent with
    /// ConverterStub's TO18)
    function payClaims(address user, Debit[] calldata debits, PayOut calldata out) external returns (Receipt memory r) {
        ++payCalls;
        lastPayee = user;
        delete lastDebits;
        for (uint256 i = 0; i < debits.length; ++i) {
            lastDebits.push(debits[i]);
            uint8 role = debits[i].role;
            if (role >= 7) r.unrigTotal += debits[i].amount;
            else r.stableTotal += debits[i].amount;
        }
        if (out.convertStable && r.stableTotal > 0) {
            r.usdcOut = r.stableTotal / 1e12;
            r.stableDust = r.stableTotal % 1e12;
        }
        r.asEth = out.convertEth && r.ethTotal > 0;
    }

    function lastDebitCount() external view returns (uint256) {
        return lastDebits.length;
    }

    function depositBond(uint256 mid, address, uint8 option, PayIn) external {
        ++bondEntries[mid];
        ++bondShares[mid][option]; // the real Markets also pulls 500 STABLE through the Converter
    }

    function bindCreatorBond(uint256 mid, uint8 option) external {
        creatorBondBound[mid] = true;
        creatorBondOption[mid] = option;
        ++bondShares[mid][option];
    }
}

/// Only exposes a private constant to tests; changes no behavior
contract SettlementHarness is Settlement {
    constructor(address m, address o, address a, address c) Settlement(m, o, a, c) {}

    function lockSlot() external pure returns (bytes32) {
        return LOCK_SLOT;
    }
}

contract OutcomeHarness is Outcome {
    constructor(address m, address a, address c) Outcome(m, a, c) {}

    function lockSlot() external pure returns (bytes32) {
        return LOCK_SLOT;
    }
}
