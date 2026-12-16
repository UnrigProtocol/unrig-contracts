// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {Staking} from "../../src/Staking.sol";
import {ClipOp, PayOut, KeyRaw} from "../../src/interfaces/UnrigTypes.sol";
import {Vm} from "../base/Vm.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";

/// A lying SovereignVoting: the test decides what `periodAgg` returns.
/// This is what the defense is for: the global ledger does not trust this reading; it clamps it, accepts the
/// clamped value and emits an event as a record.
contract LyingVoting {
    address public stk;
    mapping(uint32 => uint96) internal _w;
    mapping(uint32 => uint96) internal _l;

    function setStk(address a) external {
        stk = a;
    }

    function setAgg(uint32 g, uint96 win, uint96 loss) external {
        _w[g] = win;
        _l[g] = loss;
    }

    function periodAgg(uint32 g) external view returns (uint96, uint96) {
        return (_w[g], _l[g]);
    }

    /// Registers an escrow as if sent by SovereignVoting; the single-contract layout's `setVoteEscrow` accepts only
    /// SovereignVoting
    function escrowFor(address v, uint256 mid, uint96 a, uint40 R) external {
        (bool ok, bytes memory ret) = stk.call(
            abi.encodeWithSignature(
                "setVoteEscrow(address,uint256,uint96,uint40,uint40,uint32)", v, mid, a, R, uint40(0), type(uint32).max
            )
        );
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    // The two reads classification needs. All zero by default: only markets set explicitly have a reading,
    // so tests that never set them are unaffected.
    mapping(uint256 => mapping(address => uint96)) internal _bAmt;
    mapping(uint256 => mapping(address => bool)) internal _bRev;
    mapping(uint256 => mapping(address => uint8)) internal _bOpt;
    mapping(uint256 => bool) internal _vFailed;
    mapping(uint256 => uint8) internal _vWinner;

    function setBallot(uint256 mid, address v, uint96 a, bool revealed, uint8 opt) external {
        _bAmt[mid][v] = a;
        _bRev[mid][v] = revealed;
        _bOpt[mid][v] = opt;
    }

    function setVerdict(uint256 mid, bool failed, uint8 winner) external {
        _vFailed[mid] = failed;
        _vWinner[mid] = winner;
    }

    function ballotOf(uint256 mid, address v) external view returns (uint96, bool, uint8) {
        return (_bAmt[mid][v], _bRev[mid][v], _bOpt[mid][v]);
    }

    function verdictOf(uint256 mid) external view returns (bool, uint8) {
        return (_vFailed[mid], _vWinner[mid]);
    }
}

/// Cross-contract trust boundaries and three caps.
///
/// `OnlyStaking`, `OnlyVoting`, `AggClamped` and `RewardExceedsCredited` are the staking side's external trust
/// boundaries: in the split layout the global ledger accepts only the personal ledger, the fund ledger accepts only
/// the vote ledger, a lying SovereignVoting is clamped, and payouts never exceed what was injected.
///
/// The `onlyStaking` entry points and `RewardExceedsCredited`: each caller gate is tried one by one and the full
/// revert data is compared (not just "it reverted"); every gate has a positive control, and counters at the end
/// assert that each check actually ran.
contract TrustBoundaryTest is TestBase {
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;

    AdminStub admin;
    Token tok;
    ERC20Mock a0;
    ERC20Mock a1;
    StakeLedger ledger;
    StakeFund fund;
    StakeVote vote;
    Staking one;
    LyingVoting lying;
    StakingOracleHarness stk;

    address constant STK = address(0x57A4); // stands in for the personal-ledger Staking
    address constant VOTING = address(0xC0C0);
    address constant STRANGER = address(0x5AAA);
    address VOTE; // the only caller the split layout's fund ledger accepts: the StakeVote deployed below
    address constant SINK = address(0x5111);

    /// Full revert data of `OnlyStaking()`
    bytes4 constant ONLY_STAKING = bytes4(keccak256("OnlyStaking()"));
    bytes4 constant REWARD_EXCEEDS = bytes4(keccak256("RewardExceedsCredited(uint8)"));
    bytes4 constant ONLY_VOTING = bytes4(keccak256("OnlyVoting()"));
    bytes4 constant ESCROW_WINDOW = bytes4(keccak256("EscrowWindow()"));
    bytes4 constant ESCROW_CLOSED = bytes4(keccak256("EscrowClosed()"));
    bytes32 constant AGG_TOPIC = keccak256("AggClamped(uint32,uint8,uint256,uint256,uint256)");
    bytes32 constant RECYCLE_TOPIC = keccak256("RewardRecycled(address,uint32,uint256,uint8,address)");
    /// `P = 1e18` (not read from the implementation)
    uint256 constant P_SPEC = 1e18;

    uint256 internal gatesTried; // every (outsider, entry point) pair was actually tried (not vacuous)
    uint256 internal positives; // number of positive controls run

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        tok = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        ledger = new StakeLedger(
            StakingCfg({
                voting: VOTING,
                token: address(tok),
                asset0: address(a0),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: STK,
                u0: U0,
                minterIndex: 0
            })
        );
        // Single-contract layout: voting is a plain EOA. This file only hits the gates and never calls into
        // SovereignVoting.
        one = new Staking(_cfg(VOTING, address(0)));
        // Split layout: the fund ledger accepts the vote ledger, the vote ledger accepts SovereignVoting; the two
        // roles are two addresses. The fund ledger is deployed first, so compute the vote ledger's address from
        // the nonce.
        VOTE = _addr(address(this), vm.getNonce(address(this)) + 1);
        fund = new StakeFund(_cfg(VOTING, address(ledger)), VOTE);
        vote = new StakeVote(VOTING, address(fund), address(tok), U0, 0);
        assertEq(address(vote), VOTE, "predicted vote ledger address must match, or everything below is vacuous");

        // Lying SovereignVoting + a harness that exposes the key tables (single-contract layout)
        lying = new LyingVoting();
        stk = new StakingOracleHarness(_cfg(address(lying), address(0)));
        lying.setStk(address(stk));
    }

    /// Contract address from deployer and nonce (RLP, as in LensSplit.t.sol)
    function _addr(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _cfg(address voting_, address ledger_) internal view returns (StakingCfg memory) {
        return StakingCfg({
            voting: voting_,
            token: address(tok),
            asset0: address(a0),
            asset1: address(a1),
            converter: address(0xC0f7),
            ledger: ledger_,
            staking: address(0),
            u0: U0,
            minterIndex: 0
        });
    }

    /// Calldata for `setVoteEscrow` (same signature in both layouts)
    function _escrowCall(uint40 revealEndAt, uint96 amount) internal pure returns (bytes memory) {
        return abi.encodeWithSignature(
            "setVoteEscrow(address,uint256,uint96,uint40,uint40,uint32)",
            address(0xB0B),
            uint256(1),
            amount,
            revealEndAt,
            uint40(0),
            uint32(0)
        );
    }

    /// Calls `target` as `who`; returns the revert selector (0 on success)
    function _sel(address who, address target, bytes memory data) internal returns (bytes4) {
        vm.prank(who);
        (bool ok, bytes memory ret) = target.call(data);
        if (ok) return bytes4(0);
        return ret.length >= 4 ? bytes4(ret) : bytes4(0xffffffff);
    }

    // ===== Helpers =====

    /// Low-level call to the global ledger as `who`; returns (success, return data)
    function _as(address who, bytes memory data) internal returns (bool ok, bytes memory ret) {
        vm.prank(who);
        (ok, ret) = address(ledger).call(data);
    }

    /// Called by an outsider: must revert, with full revert data equal to `OnlyStaking()`
    function _denied(address who, bytes memory data, string memory tag) internal {
        (bool ok, bytes memory ret) = _as(who, data);
        assertFalse(ok, string.concat(tag, " must revert"));
        assertEq(ret.length, 4, string.concat(tag, " revert data should be the selector only"));
        assertEq(bytes32(ret), bytes32(ONLY_STAKING), string.concat(tag, " OnlyStaking()"));
        gatesTried += 1;
    }

    /// Positive control: the same call sent by STAKING must succeed.
    ///
    /// If this only asserted "not `OnlyStaking`", no assertion would run when `ok == true`, and widening the gate to
    /// `msg.sender != STAKING && msg.sender != VOTING_` would still pass on both sides. All three contracts set
    /// `VOTING_` to the real SovereignVoting, so that would let SovereignVoting call `payReward` directly and pay out
    /// the global ledger's funds. So success is asserted unconditionally and counted separately.
    /// (The arguments of the five calls below are chosen so they always succeed when sent by STAKING: `writeCut`
    /// with d = 0, `escrow(1,0,false)`, `payReward(0,0)` with both legs skipped in `PayoutLib`, `flush` all zeros.)
    function _passesGate(bytes memory data, string memory tag) internal {
        (bool ok,) = _as(STK, data);
        assertTrue(ok, string.concat(tag, " positive control: STAKING itself must get through"));
        positives += 1;
    }

    // ===== The five onlyStaking entry points =====

    /// `sync`, `writeCut`, `flush`, `escrow`, `payReward`: accept only the personal-ledger Staking.
    function test_only_staking_five_entries() public {
        ClipOp[] memory ops = new ClipOp[](0);
        uint256[2] memory zero;
        PayOut memory out;

        bytes[5] memory calls = [
            abi.encodeWithSignature("sync()"),
            abi.encodeWithSignature(
                "writeCut(int256,(uint32,int128)[],uint256[2],address)", int256(0), ops, zero, SINK
            ),
            abi.encodeWithSignature("flush(uint256[2],address)", zero, SINK),
            abi.encodeWithSignature("escrow(uint32,int256,bool)", uint32(1), int256(0), false),
            abi.encodeWithSignature("payReward(address,uint256,uint256,(bool,bool))", SINK, uint256(0), uint256(0), out)
        ];
        string[5] memory tags = ["sync", "writeCut", "flush", "escrow", "payReward"];

        // Outsider x entry-point matrix. One outsider is not enough: if one entry point's gate were widened to also
        // accept VOTING_, the stranger would still be rejected and STAKING would still succeed, so both assertions
        // would pass.
        address[4] memory outsiders = [STRANGER, VOTING, address(admin), address(this)];
        for (uint256 i = 0; i < 5; ++i) {
            for (uint256 k = 0; k < outsiders.length; ++k) {
                _denied(outsiders[k], calls[i], tags[i]);
            }
            _passesGate(calls[i], tags[i]);
        }
        assertEq(gatesTried, 20, "5 entry points x 4 outsiders: all 20 pairs actually tried");
        assertEq(positives, 5, "all 5 positive controls actually ran");
    }

    /// The role wiring itself is asserted too: all three contracts set `VOTING_` to the real SovereignVoting, and
    /// only the fund ledger's `_onlyEscrowCaller` accepts the vote ledger.
    /// This pairs with the matrix above: the matrix shows SovereignVoting cannot call the global ledger; this test
    /// shows that the rejected SovereignVoting is the very address stored in each contract's `VOTING_`.
    /// Otherwise the matrix might only be rejecting an address that is nobody.
    function test_role_wiring_matches_the_deployment() public view {
        assertEq(ledger.VOTING(), VOTING, "global ledger's VOTING_ is the real SovereignVoting");
        assertEq(fund.VOTING(), VOTING, "fund ledger's VOTING_ is the real SovereignVoting, not the vote ledger");
        assertEq(vote.VOTING(), VOTING, "vote ledger's VOTING is the real SovereignVoting");
        assertEq(fund.VOTE(), address(vote), "the fund ledger's vote ledger is the one deployed");
        assertEq(ledger.STAKING(), STK, "the only personal ledger address the global ledger accepts");
        assertTrue(fund.VOTING() != fund.VOTE(), "the two roles must be two addresses");
    }

    // ===== RewardExceedsCredited: payouts must not exceed what was injected =====

    /// `RewardExceedsCredited` is the last gate stopping "more paid out than came in".
    /// This test calls `payReward` directly.
    function test_b7_reward_exceeds_credited() public {
        // Inject something first so injected is non-zero; otherwise a0 = 1 would also exceed it, and "exceeded"
        // could not be told apart from "nothing injected"
        a0.mint(address(ledger), 1_000e18);
        vm.prank(STK);
        ledger.inject(address(a0));
        a1.mint(address(ledger), 2e18);
        vm.prank(STK);
        ledger.inject(address(a1));

        // Asset 0: exactly equal to injected passes; 1 wei more reverts with RewardExceedsCredited
        _payOk(1_000e18, 0, "exactly equal to injected");
        _payB7(1, 0, 0, "asset 0 over by 1 wei");

        // Asset 1 keeps its own ledger; run it again separately
        _payB7(0, 2e18 + 1, 1, "asset 1 over");
        _payOk(0, 2e18, "asset 1 exactly equal to injected");

        assertEq(gatesTried, 2, "RewardExceedsCredited actually fired for each asset");
    }

    function _payOk(uint256 a, uint256 b, string memory tag) internal {
        PayOut memory out;
        vm.prank(STK);
        (bool ok,) = address(ledger)
            .call(abi.encodeWithSignature("payReward(address,uint256,uint256,(bool,bool))", SINK, a, b, out));
        assertTrue(ok, string.concat(tag, " should pass"));
    }

    function _payB7(uint256 a, uint256 b, uint8 idx, string memory tag) internal {
        PayOut memory out;
        vm.prank(STK);
        (bool ok, bytes memory ret) = address(ledger)
            .call(abi.encodeWithSignature("payReward(address,uint256,uint256,(bool,bool))", SINK, a, b, out));
        assertFalse(ok, string.concat(tag, " must revert"));
        assertEq(
            keccak256(ret),
            keccak256(abi.encodeWithSelector(REWARD_EXCEEDS, idx)),
            string.concat(tag, " must be RewardExceedsCredited(i), with i the right asset")
        );
        gatesTried += 1;
    }

    // ===== OnlyVoting: the two layouts accept different roles =====

    /// In the split layout, "who may call `setVoteEscrow`" and `VOTING_` are two roles and must not be merged into
    /// one address. All three contracts set `VOTING_` to the real SovereignVoting; only the fund ledger's
    /// `_onlyEscrowCaller` accepts the vote ledger.
    ///
    /// The point of this test: the split layout's fund ledger must reject the real SovereignVoting. If the
    /// `_onlyEscrowCaller` override were removed (falling back to the base class, which accepts `VOTING_`),
    /// SovereignVoting could bypass the two window hooks the fund ledger overrides as empty: `_escrowUpGate` (the
    /// first escrow's `escrowWindow`) and `_escrowDownGate` (`state == OPEN ∧ nowTs + 24h < R`).
    /// Concretely: a first escrow could use an arbitrarily distant `revealEndAt`, putting the key flag in a far-off
    /// period, which breaks "`_step` runs at most M + ⌈48h/Δ⌉ + 1 times in any transaction" (33 on mainnet); and the
    /// amount could be changed or withdrawn within 24 hours of the reveal.
    /// The allowance check cannot be bypassed: it stays in the fund ledger (StakeFund's `_escrowQuotaGate` calls
    /// back `VOTE.quotaOf`) and still runs with the caller override removed.
    function test_only_voting_two_layouts() public {
        bytes memory data = _escrowCall(uint40(block.timestamp + 36 hours), 1e18);
        uint256 tried;

        // (1) Single-contract layout: accepts only SovereignVoting
        assertEq(bytes32(_sel(STRANGER, address(one), data)), bytes32(ONLY_VOTING), "single-contract: stranger");
        assertEq(bytes32(_sel(VOTE, address(one), data)), bytes32(ONLY_VOTING), "single-contract: not the vote ledger");
        assertTrue(
            _sel(VOTING, address(one), data) != ONLY_VOTING, "single-contract positive control: SovereignVoting passes"
        );
        tried += 2;

        // (2) Split layout, fund ledger: accepts only the vote ledger, not even the real SovereignVoting
        assertEq(bytes32(_sel(STRANGER, address(fund), data)), bytes32(ONLY_VOTING), "fund ledger: stranger");
        assertEq(
            bytes32(_sel(VOTING, address(fund), data)),
            bytes32(ONLY_VOTING),
            "fund ledger must reject the real SovereignVoting: the window and allowance checks live on the vote ledger"
        );
        assertTrue(_sel(VOTE, address(fund), data) != ONLY_VOTING, "fund ledger positive control: vote ledger passes");
        tried += 2;

        // (3) Split layout, vote ledger: accepts only the real SovereignVoting
        assertEq(bytes32(_sel(STRANGER, address(vote), data)), bytes32(ONLY_VOTING), "vote ledger: stranger");
        assertEq(
            bytes32(_sel(address(fund), address(vote), data)),
            bytes32(ONLY_VOTING),
            "vote ledger: not the fund ledger either"
        );
        assertTrue(
            _sel(VOTING, address(vote), data) != ONLY_VOTING, "vote ledger positive control: SovereignVoting passes"
        );
        tried += 2;

        assertEq(tried, 6, "three gates, two outsiders each, all actually tried");
    }

    // ===== EscrowWindow: both endpoints at the call site =====

    /// `Windows.escrowWindow(nowTs, R) = R > nowTs+24h ∧ R ≤ nowTs+48h`.
    /// The library-level boundaries are covered by `Lib.t.sol` (`test_escrowWindow`); this test covers only the call
    /// site: whether the first escrow (`state == 0`) uses this check, and passes `(nowTs, revealEndAt)` rather than
    /// some other pair. Each of four points is hit once: two endpoints inside, two outside.
    ///
    /// Catches the defect: replacing `revealEndAt` at the call site with another value, or writing `>` as `>=`, flips
    /// at least one of the four points.
    function test_escrow_window_endpoints_at_call_site() public {
        uint40 n = uint40(block.timestamp); // AdminStub's comp = 0, so nowTs == block.timestamp

        // Outside: exactly 24h (strictly greater, so excluded)
        assertEq(
            bytes32(_sel(VOTING, address(vote), _escrowCall(n + 24 hours, 1e18))),
            bytes32(ESCROW_WINDOW),
            "R == nowTs+24h is outside the window (strictly greater)"
        );
        // Inside: 24h + 1 second
        assertTrue(
            _sel(VOTING, address(vote), _escrowCall(n + 24 hours + 1, 1e18)) != ESCROW_WINDOW,
            "R == nowTs+24h+1 is inside the window"
        );
        // Inside: exactly 48h (closed end)
        assertTrue(
            _sel(VOTING, address(vote), _escrowCall(n + 48 hours, 1e18)) != ESCROW_WINDOW,
            "R == nowTs+48h is inside the window (closed end)"
        );
        // Outside: 48h + 1 second
        assertEq(
            bytes32(_sel(VOTING, address(vote), _escrowCall(n + 48 hours + 1, 1e18))),
            bytes32(ESCROW_WINDOW),
            "R == nowTs+48h+1 is outside the window"
        );

        // Negative control: the decrease branch ignores this window (amount ≤ prevAmt takes another path and reports
        // EscrowClosed, not EscrowWindow). Without it, the four points above might only show "this error is reported
        // for everything".
        assertTrue(
            _sel(VOTING, address(vote), _escrowCall(n + 24 hours, 0)) != ESCROW_WINDOW,
            "decrease branch must not hit EscrowWindow"
        );
    }

    // ===== AggClamped: a lying SovereignVoting is clamped =====

    /// `StakingGlobal._stepStart` uses an external contract's reading directly as accounting input:
    /// `(w, l) = ISovereignVoting(VOTING_).periodAgg(gS)`. The defense here is to clamp, not revert:
    /// `addW = min(w, C)`, `rem = C − addW`, `lossR = min(l, rem)`, emitting `AggClamped` as a record when a value is
    /// out of range. It errs toward paying less, and a lying SovereignVoting never stalls the whole advance.
    ///
    /// If the two `min`s were plain assignments, a compromised SovereignVoting reporting `win = 2C` could inflate the
    /// global denominator `D` by `99·C` out of nothing, diluting everyone's staking dividend.

    /// Registers a committed amount `amt` on one key; returns the key index and that key's `C`
    function _escrowOnce(uint96 amt) internal returns (uint32 g, uint96 c) {
        address voter = address(0xB0B);
        tok.transfer(voter, uint256(amt) * 20);
        vm.startPrank(voter);
        tok.approve(address(stk), type(uint256).max);
        stk.stake(uint96(uint256(amt) * 20), 0); // the allowance is 1/10 of the stake; stake 20x to leave room
        vm.stopPrank();
        // The allowance uses the staked balance 3 days before the commit (WP Ch.5, "Voting Eligibility and
        // Allowance"); right after staking it is 0, so wait past 72 hours first
        vm.warp(block.timestamp + 80 hours);
        uint40 R = uint40(block.timestamp + 36 hours); // falls in (nowTs+24h, nowTs+48h]
        lying.escrowFor(voter, 1, amt, R);
        g = uint32(Windows.per(uint256(R), U0));
        (c,,) = stk.xKeyC(g);
        assertEq(uint256(c), uint256(amt), "precondition: the committed amount was recorded in the key table");
    }

    /// `_stepStart` runs only after passing the key's start boundary and advancing
    function _advancePast(uint32 g) internal {
        vm.warp(Windows.bnd(uint256(g) + 1, U0) + 1);
        stk.advance(type(uint32).max);
    }

    function _hasClamp(Vm.Log[] memory ls, uint32 g, uint8 w, uint256 x, uint256 y, uint256 z)
        internal
        pure
        returns (bool)
    {
        for (uint256 i = 0; i < ls.length; ++i) {
            if (ls[i].topics.length == 0 || ls[i].topics[0] != AGG_TOPIC) continue;
            (uint32 gg, uint8 ww, uint256 xx, uint256 yy, uint256 zz) =
                abi.decode(ls[i].data, (uint32, uint8, uint256, uint256, uint256));
            if (gg == g && ww == w && xx == x && yy == y && zz == z) return true;
        }
        return false;
    }

    /// I1: `cut.D == Σ stake + 99·Σ_{started, not yet ended}(addW − clipped)`.
    /// This fixture has a single staker, so `D == stake + 99·(addW − clipped)`.
    ///
    /// This is the crux of the three AggClamped tests: `_stepStart` does two things,
    /// `keyB[gS] = (addW, pre)` and `D' += 99·(addW − pre)`.
    /// Asserting only the first, an implementation with `dNew += 99 * uint256(w - pre);`
    /// (keyB still holding the clamped addW, the event still emitted) passes all three tests while `cut.D` is
    /// inflated by the misreported `w`: exactly the "dilutes everyone's dividend" outcome described above.
    function _assertD(uint256 stakeAll, uint32 g, string memory tag) internal view {
        (uint96 addW, uint96 clipped) = stk.xKeyB(g);
        assertEq(
            uint256(stk.xCutD()),
            stakeAll + 99 * (uint256(addW) - clipped),
            string.concat(tag, unicode" I1: cut.D == Σstake + 99·(addW − clipped)")
        );
    }

    /// I3: `clipped ≤ addW ≤ C`, `lossR ≤ C − addW`.
    /// In the three tests `clipped` is always 0, so they would pass either way on the `pre = min(clipped, addW)`
    /// line (catching a defect there needs a `ClipOp(δ<0)` before the start);
    /// these three assertions at least pin the clamp's upper and lower bounds.
    function _assertI3(uint32 g, string memory tag) internal view {
        (uint96 addW, uint96 clipped) = stk.xKeyB(g);
        (uint96 c, uint96 lossR,) = stk.xKeyC(g);
        assertLe(uint256(clipped), uint256(addW), string.concat(tag, " I3 clipped <= addW"));
        assertLe(uint256(addW), uint256(c), string.concat(tag, " I3 addW <= C"));
        assertLe(uint256(lossR), uint256(c) - addW, string.concat(tag, " I3 lossR <= C - addW"));
    }

    function _hasAnyClamp(Vm.Log[] memory ls) internal pure returns (bool) {
        for (uint256 i = 0; i < ls.length; ++i) {
            if (ls[i].topics.length != 0 && ls[i].topics[0] == AGG_TOPIC) return true;
        }
        return false;
    }

    /// SovereignVoting misreports the win amount: `w = 2C`
    function test_agg_clamped_on_lying_voting_contract() public {
        (uint32 g, uint96 c) = _escrowOnce(40_000e18);
        lying.setAgg(g, uint96(uint256(c) * 2), 0);

        vm.recordLogs();
        _advancePast(g);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint96 addW,) = stk.xKeyB(g);
        (uint96 cc, uint96 lossR, uint8 started) = stk.xKeyC(g);
        assertTrue(started != 0, "precondition: the key must have started, or _stepStart never ran");
        assertEq(uint256(cc), uint256(c), "C");
        assertEq(uint256(addW), uint256(c), "clamped: addW == C, not the 2C SovereignVoting reported");
        assertEq(uint256(lossR), 0, "rem == 0, so the loss amount is clamped to 0 too");
        assertTrue(_hasClamp(logs, g, 0, uint256(c) * 2, 0, uint256(c)), "must emit AggClamped as a record");
        _assertD(uint256(c) * 20, g, "misreport 2C");
        _assertI3(g, "misreport 2C");
    }

    /// Only the loss amount is out of range (`w` in range, `l > rem`)
    function test_agg_clamped_loss_only() public {
        (uint32 g, uint96 c) = _escrowOnce(30_000e18);
        lying.setAgg(g, c, 7e18);

        vm.recordLogs();
        _advancePast(g);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint96 addW,) = stk.xKeyB(g);
        (, uint96 lossR,) = stk.xKeyC(g);
        assertEq(uint256(addW), uint256(c), "w in range, accepted as is");
        assertEq(uint256(lossR), 0, "l clamped to 0 by rem");
        assertTrue(_hasClamp(logs, g, 0, uint256(c), 7e18, uint256(c)), "one value out of range still emits a record");
        _assertD(uint256(c) * 20, g, "loss only out of range");
        _assertI3(g, "loss only out of range");
    }

    /// Negative control: an honest SovereignVoting must not emit a single `AggClamped`.
    /// Without it, the two tests above might only show "this event is emitted no matter what".
    function test_no_clamp_when_voting_contract_is_honest() public {
        (uint32 g, uint96 c) = _escrowOnce(20_000e18);
        lying.setAgg(g, uint96(uint256(c) / 4), uint96(uint256(c) / 4)); // w + l ≤ C

        vm.recordLogs();
        _advancePast(g);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint96 addW,) = stk.xKeyB(g);
        (, uint96 lossR,) = stk.xKeyC(g);
        assertEq(uint256(addW), uint256(c) / 4, "honest reading accepted as is");
        assertEq(uint256(lossR), uint256(c) / 4, "same for the loss amount");
        assertTrue(!_hasAnyClamp(logs), "honest SovereignVoting must not emit AggClamped");
        _assertD(uint256(c) * 20, g, "honest");
        _assertI3(g, "honest");
    }

    /// `lossR` is clamped to `rem`, not zeroed. Both tests above sit at `w == c ⇒ rem == 0`, so they cannot check the
    /// "clamp to the remainder" part of `lossR = min(l, rem)`: they assert `0 == 0`.
    /// An implementation with `lossR = l > rem ? 0 : l` (zero when out of range) passes both, while the rule is
    /// `min(l, C − addW)`.
    function test_agg_clamped_loss_is_capped_to_rem_not_zeroed() public {
        (uint32 g, uint96 c) = _escrowOnce(24_000e18);
        uint96 half = uint96(uint256(c) / 2);
        lying.setAgg(g, half, c); // w in range, l out of range, and rem = C/2 is non-zero

        vm.recordLogs();
        _advancePast(g);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint96 addW,) = stk.xKeyB(g);
        (, uint96 lossR,) = stk.xKeyC(g);
        assertEq(uint256(addW), uint256(half), "w in range, accepted as is: C/2");
        assertEq(uint256(lossR), uint256(half), "clamped to rem = C/2, not zeroed");
        assertTrue(lossR > 0, "precondition: lossR must be non-zero here, or this degenerates to 0 == 0 again");
        assertTrue(_hasClamp(logs, g, 0, uint256(half), uint256(c), uint256(c)), "record emitted");
        _assertD(uint256(c) * 20, g, "clamp to rem");
        _assertI3(g, "clamp to rem");
    }

    /// Boundary: no event when `l == rem` exactly; pins the `>` in `w > c || l > rem` (not `>=`).
    function test_no_clamp_when_loss_equals_rem() public {
        (uint32 g, uint96 c) = _escrowOnce(16_000e18);
        uint96 half = uint96(uint256(c) / 2);
        lying.setAgg(g, half, half); // rem = C − C/2 = C/2, so l equals rem exactly

        vm.recordLogs();
        _advancePast(g);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint96 addW,) = stk.xKeyB(g);
        (, uint96 lossR,) = stk.xKeyC(g);
        assertEq(uint256(addW), uint256(half), "addW");
        assertEq(uint256(lossR), uint256(half), "l == rem, accepted as is");
        assertTrue(!_hasAnyClamp(logs), "equality is not out of range: no AggClamped (> not >=)");
        _assertD(uint256(c) * 20, g, "l == rem");
        _assertI3(g, "l == rem");
    }

    /// The other call site: `test_escrow_window_endpoints_at_call_site` hits only `StakeVote.setVoteEscrow`, and
    /// never reaches the single-contract layout's check (the `escrowWindow` call in `StakingPersonal._escrowUpGate`):
    /// delete that check and that test still passes. Both layouts must behave the same, so this test covers the
    /// single-contract layout.
    ///
    /// It also adds a fifth point: the increase branch with `state == 1` checks `nowTs + 24h < b.R` (the `R`
    /// recorded at the first escrow; the `revealEndAt` passed in by SovereignVoting is no longer trusted), so an
    /// increase with an arbitrarily distant `revealEndAt` must not report `EscrowWindow`.
    /// Copying `escrowWindow` into the `state == 1` branch would not be caught by the call-site test.
    function test_escrow_window_single_contract_and_state1() public {
        address voter = address(0xB0B);
        tok.transfer(voter, 4_000_000e18);
        vm.startPrank(voter);
        tok.approve(address(stk), type(uint256).max);
        stk.stake(4_000_000e18, 0);
        vm.stopPrank();
        // The allowance uses the balance 3 days before the commit (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(block.timestamp + 80 hours);

        uint40 n0 = uint40(block.timestamp);
        // The two outside points: must be EscrowWindow
        assertEq(
            bytes32(_escrowSel(voter, 1, 1_000e18, n0 + 24 hours)),
            bytes32(ESCROW_WINDOW),
            "single-contract: R == nowTs+24h is outside the window"
        );
        assertEq(
            bytes32(_escrowSel(voter, 2, 1_000e18, n0 + 48 hours + 1)),
            bytes32(ESCROW_WINDOW),
            "single-contract: R == nowTs+48h+1 is outside the window"
        );
        // The two inside points: must succeed (in the single-contract layout the fund ledger is stk itself, so no
        // other gate stops it)
        assertEq(
            bytes32(_escrowSel(voter, 3, 1_000e18, n0 + 24 hours + 1)),
            bytes32(0),
            "single-contract: R == nowTs+24h+1 is inside the window, should succeed"
        );
        assertEq(
            bytes32(_escrowSel(voter, 4, 1_000e18, n0 + 48 hours)),
            bytes32(0),
            "single-contract: R == nowTs+48h (closed end) is inside the window, should succeed"
        );

        // Fifth point: increase the escrow on market 4, passing an arbitrarily distant revealEndAt
        assertEq(
            bytes32(_escrowSel(voter, 4, 2_000e18, n0 + 1000 hours)),
            bytes32(0),
            "the state == 1 increase branch ignores escrowWindow and checks only nowTs + 24h < the first R"
        );
    }

    /// Sends one `setVoteEscrow` to the single-contract layout via the lying SovereignVoting; returns the revert
    /// selector (0 on success)
    function _escrowSel(address voter, uint256 mid, uint96 amt, uint40 R) internal returns (bytes4) {
        (bool ok, bytes memory ret) =
            address(lying).call(abi.encodeWithSignature("escrowFor(address,uint256,uint96,uint40)", voter, mid, amt, R));
        if (ok) return bytes4(0);
        return ret.length >= 4 ? bytes4(ret) : bytes4(0xffffffff);
    }

    // ===== Re-inject kind 0: at the window end, the losing side's share is re-injected =====

    /// The branch of `_step` for the key whose window ends at k:
    ///   `(A, Rk, orphan, carryN) = _accTo(bnd(k));  aAt[k] = A;  D' = cut.D;  gE = k − 1 − M`
    ///   `if k ≥ M + 1 && keyC[gE].started:`
    ///   `   D' −= 99·(keyB[gE].addW − keyB[gE].clipped);  l = keyC[gE].lossR`
    ///   `   if l ≠ 0: for a: dA = A[a] − aAt[k − M][a]`
    ///   `      if dA ≤ ((Rk[a] + 1)·P − 1)/l: y = l·dA; r = ⌊y/P⌋; carryN[a] += y mod P` (R3)
    ///   `      r = min(r, Rk[a]);  if r ≠ 0: _appendRec(a, k, r, kind 0, 0)`
    /// with `kind` a `RecycleKind`: 0 = window-end re-inject, 1 = no-staker period, 2 = stopped boost;
    /// and R2: `x = dR·P + carry[a]; A[a] = aCut[a] + ⌊x / cut.D⌋; carryN[a] = x mod cut.D`.
    ///
    /// Of the three re-inject kinds, kind 1 (no-staker period) is tested in `StakingIgnoresAdmin.t.sol` and kind 2
    /// (stopped boost) in `SettleDiff.t.sol`; this test covers kind 0, which is exactly "the losing side does not
    /// share this window's release". The same branch's `D' −= 99·(addW − clipped)` (the window end removes the
    /// boost) is asserted here too: this file's three `_assertD` tests all stop on the start side, so they pass
    /// whether or not the end removes it.
    ///
    /// It uses this file's existing path: the lying SovereignVoting gives an honest reading this time (win C/2,
    /// loss C/2, nothing clamped); both assets are injected first (in deliberately different amounts), then the
    /// ledger passes the start `bnd(g+1)` and moves on to the end `bnd(g+1+M)`.
    /// Every expected value follows the formulas above: ΔR and `carry` give `dA` via R2; `dA` and `lossR` give `r`
    /// via R3. `P = 1e18` is not read from the implementation.
    struct K0 {
        uint32 kS; // start boundary g+1
        uint32 kE; // end boundary g+1+M
        uint256 stakeAll;
        uint256 lossR;
        uint256 dBoost; // cut.D after the start step (includes 99·addW)
        uint256[2] aS; // aAt[kS]
        uint256[2] relS; // cumulative release at bnd(kS) (= relCut)
        uint256[2] carryS;
        uint256[2] aE; // aAt[kE]
        uint256[2] relE; // Rk in the formulas above
        uint256[2] dA;
        uint256[2] r;
    }

    function test_recycle_kind0_at_window_end() public {
        K0 memory z;
        // The committed amount is deliberately not a multiple of P: `lossR = 12,000e18 + 3` ⇒ `y = lossR·dA` is not
        // a multiple of P, so R3's `carryN[a] += y mod P` can catch a defect. With 24,000e18, `y mod P` is always 0
        // and deleting that line still passes (a degenerate fixture turns the assertion into 0 == 0).
        (uint32 g, uint96 c) = _escrowOnce(24_000e18 + 6);
        uint96 half = uint96(uint256(c) / 2);
        lying.setAgg(g, half, half); // honest reading: w + l == C, nothing clamped
        z.kS = uint32(uint256(g) + 1);
        z.kE = uint32(uint256(g) + 1 + M);
        z.stakeAll = uint256(c) * 20;

        // Inject before the start: the release counts from bnd(g), and by the end the 30 days have long run out
        assertEq(
            Windows.per(block.timestamp, U0) + 1,
            uint256(g),
            "precondition: now is the period before the key, so the injected release counts from bnd(g)"
        );
        a0.mint(address(stk), 3_000e18);
        stk.inject(address(a0));
        a1.mint(address(stk), 5_000e18); // the two assets' injected amounts differ on purpose
        stk.inject(address(a1));

        // (1) Pass the start: `_stepStart` writes keyB / keyC and raises D by 99·addW
        _advanceToBnd(z.kS);
        (, uint96 lossR, uint8 started) = stk.xKeyC(g);
        assertTrue(started != 0, "precondition: the key has started, or the end branch returns immediately");
        assertEq(uint256(lossR), uint256(half), "precondition: lossR is non-zero, or the l == 0 check returns");
        z.lossR = lossR;
        z.dBoost = stk.xCutD();
        assertEq(z.dBoost, z.stakeAll + 99 * uint256(half), unicode"precondition: D after the start includes 99·addW");
        (z.aS[0], z.aS[1]) = stk.xAAt(z.kS);
        for (uint256 a = 0; a < 2; ++a) {
            z.relS[a] = stk.assetRaw(a).relCut;
            z.carryS[a] = stk.assetRaw(a).carry;
            assertEq(
                uint256(stk.assetRaw(a).nRec),
                0,
                "precondition: no re-inject entry yet, so this takes the append branch, not the merge branch"
            );
        }

        // (2) Move to the end bnd(g+1+M)
        vm.recordLogs();
        _advanceToBnd(z.kE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (z.aE[0], z.aE[1]) = stk.xAAt(z.kE);
        for (uint256 a = 0; a < 2; ++a) {
            z.relE[a] = stk.assetRaw(a).relCut;
        }

        _k0Math(z);
        _k0Events(z, logs);
        _k0State(z, g);
    }

    /// Warps to boundary `k` exactly (not +1): `relCut` / `carry` hold the values written at that moment.
    function _advanceToBnd(uint32 k) internal {
        vm.warp(Windows.bnd(uint256(k), U0));
        stk.advance(type(uint32).max);
    }

    /// `dA` via R2, `r` via R3; the non-degeneracy preconditions are written as assertions
    function _k0Math(K0 memory z) internal pure {
        for (uint256 a = 0; a < 2; ++a) {
            uint256 dR = z.relE[a] - z.relS[a];
            assertTrue(dR != 0, "precondition: something is released in the window, or dA is always 0");
            z.dA[a] = (dR * P_SPEC + z.carryS[a]) / z.dBoost;
            assertEq(z.aE[a] - z.aS[a], z.dA[a], unicode"R2: accumulator increment == ⌊(ΔR·P + carry) / D⌋");
            assertLe(
                z.dA[a],
                ((z.relE[a] + 1) * P_SPEC - 1) / z.lossR,
                "precondition: in R3's normal branch, not the one only a code defect can reach"
            );
            z.r[a] = z.lossR * z.dA[a] / P_SPEC;
            assertTrue(z.r[a] != 0, unicode"precondition: re-inject amount non-zero, or the if r ≠ 0 line is vacuous");
            assertTrue(
                (z.lossR * z.dA[a]) % P_SPEC != 0,
                "precondition: R3's remainder is non-zero, or the carryN[a] += y mod P line is 0 == 0"
            );
            assertTrue(z.r[a] < z.relE[a], "precondition: min(r, Rk) has no effect; this tests R3, not the clamp");
        }
        assertTrue(z.dA[0] != z.dA[1], "precondition: the two assets' accumulator increments differ");
        assertTrue(z.r[0] != z.r[1], "precondition: the two re-inject amounts differ too");
    }

    /// The two events emitted by `_appendRec(a, k, r, kind 0, 0)`
    function _k0Events(K0 memory z, Vm.Log[] memory logs) internal view {
        uint256 cnt;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != RECYCLE_TOPIC) continue;
            (uint32 key, uint256 amt, uint8 kind, address from) =
                abi.decode(logs[i].data, (uint32, uint256, uint8, address));
            bool isA0 = logs[i].topics[1] == bytes32(uint256(uint160(address(a0))));
            assertTrue(
                isA0 || logs[i].topics[1] == bytes32(uint256(uint160(address(a1)))), "asset must be one of these two"
            );
            assertEq(uint256(kind), 0, "kind == 0 (window-end re-inject), not 1 or 2");
            assertEq(from, address(0), "window-end re-inject has no trigger: from is the zero address");
            assertEq(uint256(key), uint256(z.kE), "key is the end boundary k, not the key index gE");
            assertEq(amt, z.r[isA0 ? 0 : 1], unicode"re-inject amount == ⌊lossR·dA / P⌋");
            ++cnt;
        }
        assertEq(cnt, 2, "one RewardRecycled per asset");
        assertTrue(!_hasAnyClamp(logs), "the normal branch must not emit AggClamped");
    }

    /// The three state writes: the re-inject table, `D' −= 99·(addW − clipped)` and `carryN[a] += y mod P`
    function _k0State(K0 memory z, uint32 g) internal view {
        for (uint256 a = 0; a < 2; ++a) {
            assertEq(uint256(stk.assetRaw(a).nRec), 1, "one new re-inject entry (not merged into an old one)");
            assertEq(uint256(stk.entryRaw(a, true, 1).s0), z.r[a], "re-inject table prefix sum == r");
            assertEq(uint256(stk.entryRaw(a, true, 1).key), uint256(z.kE), "re-inject entry key == k");
            // The remainder has two parts: R2's `x mod D` plus R3's `y mod P`
            uint256 dR = z.relE[a] - z.relS[a];
            assertEq(
                stk.assetRaw(a).carry,
                (dR * P_SPEC + z.carryS[a]) % z.dBoost + (z.lossR * z.dA[a]) % P_SPEC,
                "carryN = x mod D plus y mod P"
            );
        }
        (uint96 addW, uint96 clipped) = stk.xKeyB(g);
        assertEq(uint256(clipped), 0, unicode"precondition: nothing clipped here, so the whole 99·addW is removed");
        assertTrue(addW != 0, "precondition: addW is non-zero, or the boost-removal step is 0 == 0");
        assertEq(uint256(stk.xCutD()), z.dBoost - 99 * uint256(addW), unicode"the end removes 99·(addW − clipped)");
        assertEq(
            uint256(stk.xCutD()),
            z.stakeAll,
            "after the removal D is the plain staked amount (the key is no longer started-not-ended under I1)"
        );
    }

    // ===== `AggClamped` with `where_ == 1`: the window-end re-inject is clamped too =====

    /// The `else` branch of `_stepEnd`:
    ///   `else: r = Rk[a]; emit AggClamped(gE, 1, a, dA, l)`
    ///
    /// All three `AggClamped` tests in this file hit `where_ == 0` (the `_stepStart` site).
    ///
    /// How to reach this branch:
    /// `r > Rk` needs `l·dA > Rk·P`, and `dA ≈ ΔR·P / D`, so what it really needs is `lossR > D`.
    /// With an honest SovereignVoting, `lossR ≤ D` is guaranteed by the personal lock:
    /// `_lockedUpper = Σ(c − X − ready·W)` stays locked until `lockEnd(g) = bnd(g+1+M)`,
    /// and `lossR` equals the same voters' real loss amount.
    /// But a SovereignVoting that lies only in `periodAgg` can split the two apart:
    /// the per-ballot reading says "governance failed, everyone exempt" ⇒ `X = c` ⇒ the personal lock drops to zero ⇒
    /// the voter unstakes down to a small remainder; meanwhile `periodAgg` reports `(win 0, loss C)` ⇒ `lossR = C`.
    /// So `lossR ≫ D`, and the window-end re-inject would take back more than everything ever released; this branch
    /// clamps it to `Rk` and records it.
    ///
    /// Note that the `where_ == 0` side must stay silent in this test: `w = 0 ≤ C` and `l = C ≤ C − addW`, so each
    /// of the two values SovereignVoting reports is in range on its own. What is out of range is their relation to
    /// the personal ledger, which cannot be seen at the start; it only shows up at the end, once multiplied by `dA`.
    struct C1 {
        uint32 g;
        uint32 kS;
        uint32 kE;
        uint256 lossR;
        uint256 dLeft; // cut.D after unstaking
        uint256[2] carryS;
        uint256[2] relE; // Rk (0 at the start, so it is also the window's ΔR)
        uint256[2] dA;
    }

    function test_agg_clamped_where1_at_window_end() public {
        C1 memory z;
        uint96 amt = 24_000e18 + 6;
        // The remaining stake is deliberately not round, so `x mod D` is not exactly 0 and the "else branch adds no
        // remainder" check means something
        uint96 left = 1_000e18 + 7;
        z.g = _escrowExemptThenUnstake(amt, left);
        z.kS = uint32(uint256(z.g) + 1);
        z.kE = uint32(uint256(z.g) + 1 + M);
        z.dLeft = left;
        lying.setAgg(z.g, 0, amt); // the lie: nothing won, the whole amount lost

        // (1) Start: AggClamped must not fire on this side
        vm.recordLogs();
        _advanceToBnd(z.kS);
        assertTrue(
            !_hasAnyClamp(vm.getRecordedLogs()),
            "precondition: both readings are in range at the start, so where_ == 0 does not fire"
        );
        (uint96 addW,) = stk.xKeyB(z.g);
        (, uint96 lossR, uint8 started) = stk.xKeyC(z.g);
        assertTrue(started != 0, "precondition: the key has started");
        assertEq(uint256(addW), 0, "precondition: nothing won, no boost");
        assertEq(uint256(lossR), uint256(amt), "precondition: loss amount accepted as is (l == rem)");
        z.lossR = lossR;
        assertEq(uint256(stk.xCutD()), z.dLeft, "precondition: D is only the small amount left after unstaking");
        assertTrue(
            z.lossR > z.dLeft, "the crux of this test: lossR exceeds D, impossible with an honest SovereignVoting"
        );
        for (uint256 a = 0; a < 2; ++a) {
            assertEq(
                stk.assetRaw(a).relCut,
                0,
                unicode"precondition: nothing released yet at the start ⇒ Rk is the window's ΔR"
            );
            z.carryS[a] = stk.assetRaw(a).carry;
        }
        (uint256 s0, uint256 s1) = stk.xAAt(z.kS);
        assertTrue(s0 == 0 && s1 == 0, unicode"precondition: accumulator is zero at the start ⇒ aAt at the end is dA");

        // (2) Inject after the start (now is period g+1), so the whole release falls inside the window
        a0.mint(address(stk), 3_000e18);
        stk.inject(address(a0));
        a1.mint(address(stk), 5_000e18); // the two assets differ
        stk.inject(address(a1));

        // (3) End: else branch + two AggClamped(·, 1, ·)
        vm.recordLogs();
        _advanceToBnd(z.kE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 e0, uint256 e1) = stk.xAAt(z.kE);
        z.dA[0] = e0;
        z.dA[1] = e1; // aAt at the start is 0 (this test starts from zero), asserted above
        _c1Check(z, logs);
    }

    /// Builds a key where the per-ballot reading says governance failed ⇒ fully exempt ⇒ personal lock zero, then
    /// unstakes down to `left`
    function _escrowExemptThenUnstake(uint96 amt, uint96 left) internal returns (uint32 g) {
        address voter = address(0xB0B);
        tok.transfer(voter, uint256(amt) * 20);
        vm.startPrank(voter);
        tok.approve(address(stk), type(uint256).max);
        stk.stake(uint96(uint256(amt) * 20), 0); // the allowance is 1/10 of the stake; stake 20x to leave room
        vm.stopPrank();
        // The allowance uses the balance 3 days before the commit (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(block.timestamp + 80 hours);
        uint40 R = uint40(block.timestamp + 36 hours);
        lying.escrowFor(voter, 1, amt, R);
        g = uint32(Windows.per(uint256(R), U0));
        (uint96 c,,) = stk.xKeyC(g);
        assertEq(uint256(c), uint256(amt), "precondition: the committed amount was recorded in the key table");

        // Per-ballot reading: revealed, but governance failed ⇒ `_voteState` returns 4 (EXEMPT) ⇒ `X += a`
        lying.setBallot(1, voter, amt, true, 1);
        lying.setVerdict(1, true, 1);

        vm.warp(uint256(R)); // this ballot's reveal end, so classification can run
        assertEq(
            stk.xLockedUpper(voter, uint40(block.timestamp)),
            uint256(amt),
            "precondition: c fully locked before classifying; the exemption, not a key sweep, frees it"
        );
        stk.classifyBallots(voter, type(uint32).max);
        assertEq(
            stk.xLockedUpper(voter, uint40(block.timestamp)),
            0,
            unicode"precondition: fully exempt ⇒ coef = c − X − 0 == 0, personal lock is zero"
        );

        vm.prank(voter);
        stk.unstake(uint96(uint256(amt) * 20 - left), type(uint32).max);
        assertEq(uint256(stk.stakeOf(voter)), uint256(left), "precondition: only this much stake is left");
    }

    function _c1Check(C1 memory z, Vm.Log[] memory logs) internal view {
        for (uint256 a = 0; a < 2; ++a) {
            z.relE[a] = stk.assetRaw(a).relCut;
            assertTrue(z.relE[a] != 0, "precondition: something was released in the window");
            // R2: aAt and relCut are both 0 at the start, so dA is exactly the value computed here
            assertEq(z.dA[a], (z.relE[a] * P_SPEC + z.carryS[a]) / z.dLeft, unicode"R2: dA = ⌊(ΔR·P + carry)/D⌋");
            // R3's condition does not hold ⇒ the else branch
            assertTrue(
                z.dA[a] > ((z.relE[a] + 1) * P_SPEC - 1) / z.lossR,
                "the condition under test: dA exceeds R3's bound and falls into the else branch"
            );
            assertTrue(
                _hasClamp(logs, z.g, 1, a, z.dA[a], z.lossR), "must emit AggClamped(gE, 1, a, dA, l) as a record"
            );
            // The else branch sets `r = Rk[a]` and leaves carryN untouched (that line has no remainder term)
            assertEq(
                uint256(stk.assetRaw(a).nRec),
                1,
                "only this entry in the re-inject table (the unstake had no stopped boost to write out)"
            );
            assertEq(uint256(stk.entryRaw(a, true, 1).s0), z.relE[a], "clamped to Rk: whole release re-injected");
            assertEq(uint256(stk.entryRaw(a, true, 1).key), uint256(z.kE), "re-inject entry key == k");
            assertEq(
                stk.assetRaw(a).carry,
                (z.relE[a] * P_SPEC + z.carryS[a]) % z.dLeft,
                "else branch adds no remainder: carry is only R2's part"
            );
            assertTrue(
                stk.assetRaw(a).carry != 0, "precondition: R2's remainder is non-zero, so this check is not 0 == 0"
            );
        }
        assertTrue(z.dA[0] != z.dA[1], "precondition: the two assets' dA differ");
        assertTrue(z.relE[0] != z.relE[1], "precondition: the two assets' Rk differ too");
        assertEq(_countWhere(logs, 0), 0, "no where_ == 0 record at all in this run");
        assertEq(_countWhere(logs, 1), 2, "exactly two, both where_ == 1");
    }

    /// Number of recorded `AggClamped` events with `where_ == w`
    function _countWhere(Vm.Log[] memory ls, uint8 w) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < ls.length; ++i) {
            if (ls[i].topics.length == 0 || ls[i].topics[0] != AGG_TOPIC) continue;
            (, uint8 ww,,,) = abi.decode(ls[i].data, (uint32, uint8, uint256, uint256, uint256));
            if (ww == w) ++n;
        }
    }

    /// The point on the bound: when `dA` equals `⌊((Rk + 1)·P − 1) / l⌋` exactly, R3 applies and no AggClamped is
    /// emitted; this pins the `≤` in R3's condition (not `<`). The test above is far from the bound (over by more
    /// than 20x), so changing `≤` to `<` would still pass it; this test adds that point.
    ///
    /// Landing exactly on the bound: with `l = P = 1e18` the bound is `⌊((Rk+1)·P − 1)/P⌋ = Rk`;
    /// with `D` after unstaking also set to `P` and `carry == 0` at the start,
    /// `dA = ⌊(ΔR·P + 0)/P⌋ = ΔR = Rk`, so the two sides are exactly equal.
    /// At this point both branches give the same `r` (both equal `Rk`), and
    /// `y mod P = (P·Rk) mod P = 0` is the same too; the only thing that tells them apart is the event.
    function test_no_clamp_when_dA_is_exactly_at_the_bound() public {
        C1 memory z;
        uint96 amt = 24_000e18;
        z.g = _escrowExemptThenUnstake(amt, uint96(P_SPEC)); // unstake down to D = P
        z.kS = uint32(uint256(z.g) + 1);
        z.kE = uint32(uint256(z.g) + 1 + M);
        z.dLeft = P_SPEC;
        lying.setAgg(z.g, 0, uint96(P_SPEC)); // addW = 0, lossR = P

        _advanceToBnd(z.kS);
        (, uint96 lossR,) = stk.xKeyC(z.g);
        assertEq(uint256(lossR), P_SPEC, "precondition: l is P, so the bound lands exactly on Rk");
        z.lossR = lossR;
        assertEq(uint256(stk.xCutD()), z.dLeft, "precondition: D is P too");
        for (uint256 a = 0; a < 2; ++a) {
            assertEq(stk.assetRaw(a).carry, 0, unicode"precondition: zero remainder at the start, so dA is exactly ΔR");
            z.carryS[a] = 0;
        }

        a0.mint(address(stk), 3_000e18);
        stk.inject(address(a0));
        a1.mint(address(stk), 5_000e18);
        stk.inject(address(a1));

        vm.recordLogs();
        _advanceToBnd(z.kE);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 e0, uint256 e1) = stk.xAAt(z.kE);
        z.dA[0] = e0;
        z.dA[1] = e1;

        for (uint256 a = 0; a < 2; ++a) {
            z.relE[a] = stk.assetRaw(a).relCut;
            assertTrue(z.relE[a] != 0, "precondition: something was released in the window");
            assertEq(z.dA[a], z.relE[a], unicode"D == P, carry == 0 ⇒ dA equals ΔR exactly");
            assertEq(
                z.dA[a],
                ((z.relE[a] + 1) * P_SPEC - 1) / z.lossR,
                unicode"exactly on the bound: dA == ⌊((Rk+1)·P − 1)/l⌋"
            );
            // On the bound R3 applies; the result equals the else branch's, only the event tells them apart
            assertEq(uint256(stk.entryRaw(a, true, 1).s0), z.relE[a], unicode"r = ⌊l·dA/P⌋ = Rk");
        }
        assertTrue(z.relE[0] != z.relE[1], "precondition: the two assets' Rk differ");
        assertEq(_countWhere(logs, 1), 0, unicode"on the bound is not out of range: no where_ == 1 at all (≤ not <)");
        assertEq(_countWhere(logs, 0), 0, "none on the start side either");
    }

    // ===== The start step's `pre = min(clipped, addW)` =====

    /// The start step:
    ///   `addW = min(w, c);  lossR = min(l, c − addW);  pre = min(keyB[gS].clipped, addW)`
    ///   `keyB[gS] = (addW, pre);  keyC[gS] = (c, lossR, started 1);  D' += 99·(addW − pre)`
    ///
    /// In the three AggClamped tests `clipped` is always 0, so the `pre` line is asserted as `0 == 0`
    /// (see the comment on `_assertI3`). To catch a defect there, a `ClipOp(δ < 0)` must come before the start:
    /// the key is ready with correct-vote amount `W > 0`, and the voter unstakes below `W` before `bnd(g+1)`.
    /// That path takes the `started == 0` branch of `_applyClips`, where `clipped` accumulates as is, regardless of
    /// `addW` (the comment on that line in `StakingGlobal._applyClips`, "deducted as min(clipped, addW) when the key
    /// starts", refers to the `pre` above).
    ///
    /// The two sub-cases are tested one by one:
    ///   (1) `clipped > addW`: `pre` must be clamped to `addW`, so `D' += 0`;
    ///   (2) `clipped < addW`: `pre` is kept as is, and `D' += 99·(addW − clipped)` is non-zero.
    /// Without (2), hard-coding `pre` to `addW` is not caught; without (1), removing the `min` is not caught.

    /// (1) `clipped > addW`: clamped to `addW`
    function test_pre_is_clipped_down_to_addW() public {
        uint96 amt = 24_000e18;
        uint96 left = 6_000e18; // unstaked below W ⇒ clipped before the start = amt − left = 18,000
        uint96 w = 12_000e18; // addW = 12,000 < clipped = 18,000
        (uint32 g, uint96 clip0) = _winThenUnstakeBeforeStart(amt, left);
        assertTrue(clip0 > w, "precondition: clipped before the start exceeds addW, so the min actually clamps");
        lying.setAgg(g, w, 0);

        vm.recordLogs();
        _advanceToBnd(uint32(uint256(g) + 1));
        assertTrue(!_hasAnyClamp(vm.getRecordedLogs()), unicode"w ≤ C and l ≤ rem: both readings in range");

        (uint96 addW, uint96 pre) = stk.xKeyB(g);
        assertEq(uint256(addW), uint256(w), "addW = min(w, C)");
        assertEq(uint256(pre), uint256(addW), "pre is clamped to addW, not the raw clipped");
        assertTrue(uint256(pre) < uint256(clip0), "precondition: it was clamped down (otherwise this test is 0 == 0)");
        assertEq(uint256(stk.xCutD()), uint256(left), unicode"I1: D = stake + 99·(addW − pre) = stake + 0");
        _assertI3(g, "pre clamped to addW");
    }

    /// (2) `clipped < addW`: kept as is; the boost adds only `99·(addW − clipped)`
    function test_pre_kept_when_below_addW() public {
        uint96 amt = 24_000e18;
        uint96 left = 20_000e18; // clipped before the start = 4,000
        uint96 w = 12_000e18; // addW = 12,000 > clipped = 4,000
        (uint32 g, uint96 clip0) = _winThenUnstakeBeforeStart(amt, left);
        assertTrue(clip0 < w, "precondition: clipped before the start is below addW, so the min must leave it alone");
        assertTrue(clip0 != 0, "precondition: clipped is non-zero, otherwise back to 0 == 0");
        lying.setAgg(g, w, 0);

        _advanceToBnd(uint32(uint256(g) + 1));

        (uint96 addW, uint96 pre) = stk.xKeyB(g);
        assertEq(uint256(addW), uint256(w), "addW = min(w, C)");
        assertEq(uint256(pre), uint256(clip0), "pre kept as is, not overwritten with addW");
        assertEq(
            uint256(stk.xCutD()),
            uint256(left) + 99 * (uint256(addW) - clip0),
            unicode"I1: D = stake + 99·(addW − pre), non-zero this time"
        );
        assertTrue(
            99 * (uint256(addW) - clip0) != 0, "precondition: the boost term is non-zero, so the sub-cases differ"
        );
        _assertI3(g, "pre kept as is");
    }

    /// Pinning test: on governance failure the exemption restores only 1x and grants no boost.
    ///
    /// WP Ch.5, "Governance Failure": voters who revealed are exempt from penalties and their assets unlock at once,
    /// since they met their reveal obligation and the failure is not their fault; no weight boost is triggered,
    /// because with no result there is no correct side.
    ///
    /// `StakingPersonal._classifyApply` writes this as two parallel branches:
    /// ```
    /// if (st == 4) { k2.X += a;  if (late) _addOwed(u, a, aE, aB[0]); }          // exempt: 1x
    /// …
    /// if (k1.W > 0 && late) _addOwed(u, 100 * uint256(k1.W), aE, aB[0]);         // voted correctly: 100x
    /// ```
    /// If the exempt branch were also changed to `100 * a`, every voter who revealed would get a free 99x boost
    /// whenever governance fails.
    ///
    /// `st == 4` (EXEMPT) requires `_voteState` to see both "revealed" and "`verdictOf` says failed".
    ///
    /// Non-degeneracy rests on three checks: (1) this ballot is actually classified as 4; (2) the exemption does not
    /// go into W ⇒ the 100x branch is never triggered (the two branches are cleanly isolated, so a failure can only
    /// come from the exempt branch); (3) the catch-up amount is non-zero and distinguishable from the 100x figure.
    function test_governance_failure_restores_1x_not_100x() public {
        address voter = address(0xB0B);
        uint96 amt = 24_000e18;

        tok.transfer(voter, uint256(amt) * 20);
        vm.startPrank(voter);
        tok.approve(address(stk), type(uint256).max);
        stk.stake(uint96(uint256(amt) * 20), 0);
        vm.stopPrank();
        // The allowance uses the balance 3 days before the commit (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(block.timestamp + 80 hours);

        // Inject both dividend assets: if the accumulator does not move, `_addOwed` adds 0 and the test is vacuous
        a0.mint(address(stk), 3_000e18);
        stk.inject(address(a0));
        a1.mint(address(stk), 7_000e18);
        stk.inject(address(a1));

        uint40 R = uint40(block.timestamp + 36 hours);
        lying.escrowFor(voter, 1, amt, R);
        uint32 g = uint32(Windows.per(uint256(R), U0));

        // Governance failure + revealed ⇒ `_voteState` returns 4 (EXEMPT)
        lying.setBallot(1, voter, amt, true, 1);
        lying.setVerdict(1, true, 0);

        // Move past `bnd(g+1)` and settle without classifying first ⇒ `late = t1 > bnd(g+1)` holds
        _advanceToBnd(uint32(uint256(g) + 2));
        stk.classifyBallots(voter, 0);

        (uint256 o0, uint256 o1) = stk.xOwed(voter);
        (uint256 ap0, uint256 ap1) = stk.xAPaid(voter);
        (uint256 s0, uint256 s1) = stk.xAAt(uint32(uint256(g) + 1));
        assertTrue(ap0 > s0, "precondition: the accumulator moved over [bnd(g+1), lastAt), or the catch-up is always 0");
        assertTrue(ap1 > s1, "precondition: same for asset 1");

        stk.classifyBallots(voter, type(uint32).max);

        assertEq(
            uint256(stk.ballotRaw(voter, 1).state),
            4,
            "precondition: this ballot is classified EXEMPT (governance failure + revealed)"
        );
        KeyRaw memory k = stk.keyAt(voter, 0);
        assertEq(
            uint256(k.W),
            0,
            unicode"non-degenerate: the exemption does not go into W ⇒ the 100x branch never fires; branches isolated"
        );
        assertEq(uint256(k.X), uint256(amt), "precondition: the exempt amount goes into X");
        assertTrue(k.ready, "precondition: the whole key is ready");

        (uint256 n0, uint256 n1) = stk.xOwed(voter);
        assertTrue(n0 - o0 > 0, "precondition: the catch-up amount is non-zero, otherwise this test is 0 == 0");
        assertEq(n0 - o0, uint256(amt) * (ap0 - s0), "pin: the exemption restores only 1x (no weight boost)");
        assertEq(n1 - o1, uint256(amt) * (ap1 - s1), "pin: same formula for asset 1");
        assertTrue(
            n0 - o0 != 100 * uint256(amt) * (ap0 - s0),
            "non-degenerate: distinguishable from the 100x a correct vote would get"
        );
    }

    /// Pinning test: when a boost is restored, the amount restored is capped by how much was clipped.
    ///
    /// The `d > 0` branch of `StakingGlobal._applyClips`:
    /// ```
    /// uint256 dg = mag < kb.clipped ? mag : kb.clipped;
    /// keyB[g].clipped = uint96(kb.clipped - dg);
    /// if (started) dD += int256(99 * dg);
    /// ```
    /// Without this `min`, the restored amount could exceed what was clipped ⇒ either `clipped` underflows in a
    /// checked subtraction, or `D` gains a boost that was never clipped, and the user gets more boost than the
    /// principal cap allows.
    ///
    /// (1) With an honest SovereignVoting this `min` never takes effect, so it can only be tested from the
    /// trust-boundary side. The reasoning, in three steps:
    /// (a) a ClipOp is emitted only for keys with `ready ∧ W>0` (`StakingPersonal._rebaseOps`);
    /// (b) the moment `ready` turns true, `S ≥ W` must hold: while not ready, `_lockedUpper` holds back
    ///     `coef = c − X`, and each ballot goes into W or X, never both (`_classifyApply`) ⇒ `W + X ≤ c` ⇒
    ///     `stake ≥ c − X ≥ W`;
    /// (c) hence `clipped ≥ W − min(W, sOld)`, while the positive branch has
    ///     `mag = min(W,sNew) − min(W,sOld) ≤ W − min(W,sOld)` ⇒ `mag ≤ clipped`, and the `min` always picks `mag`.
    /// The only gap is `pre = min(clipped, addW)` in `_stepStart`: it needs `addW < Σ own correct-vote amount`,
    /// while an honest SovereignVoting has `periodAgg.win ⊇ Σ own correct-vote amount`. Here `lying.setAgg` pushes
    /// `addW` down to 12,000e18, so the start step clamps `clipped` from 18,000 to 12,000 and
    /// `mag(18,000) > clipped(12,000)` occurs.
    ///
    /// (2) With this `min` removed, the only observable difference is `clipped - dg` underflowing (when
    /// `mag ≤ clipped` both implementations give the same value). So this test asserts the exact increase in D;
    /// a test that only a crash can fail would not show that it pins the accounting.
    function test_boost_restore_is_capped_by_what_was_clipped() public {
        uint96 amt = 24_000e18;
        uint96 left = 6_000e18;
        uint96 w = 12_000e18; // the lying SovereignVoting pushes addW down to this

        (uint32 g, uint96 clip0) = _winThenUnstakeBeforeStart(amt, left);
        assertEq(uint256(clip0), 18_000e18, unicode"precondition: 24,000 − 6,000 = 18,000 clipped before the start");
        lying.setAgg(g, w, 0);
        _advanceToBnd(uint32(uint256(g) + 1));

        (uint96 addW, uint96 pre) = stk.xKeyB(g);
        assertEq(uint256(addW), uint256(w), "precondition: addW = min(w, C) = 12,000");
        assertEq(uint256(pre), uint256(w), "precondition: the start step clamped clipped to addW = 12,000");
        assertEq(uint256(stk.xCutD()), uint256(left), "precondition: D is now the remaining stake; boost term is 0");

        // Stake back: δ = min(W, sNew) − min(W, sOld) = 24,000 − 6,000 = +18,000 > clipped(12,000)
        vm.prank(address(0xB0B));
        stk.stake(18_000e18, type(uint32).max);

        (, uint96 pre2) = stk.xKeyB(g);
        assertEq(uint256(pre2), 0, unicode"pin: the restore is capped by clipped ⇒ clipped is exactly zero");
        assertEq(
            uint256(stk.xCutD()),
            uint256(amt) + 99 * uint256(w),
            unicode"pin: D only gains 99·clipped(12,000), not 99·δ(18,000)"
        );
        assertTrue(99 * uint256(w) != 99 * 18_000e18, "non-degenerate: the two candidate values differ");
    }

    /// Builds a key that is "voted correctly, fully ready, and unstaked below `W` before the start";
    /// returns the key index and `clipped` before the start step (= `amt − left`, how far the stake fell below `W`).
    function _winThenUnstakeBeforeStart(uint96 amt, uint96 left) internal returns (uint32 g, uint96 clip0) {
        address voter = address(0xB0B);
        tok.transfer(voter, uint256(amt) * 20);
        vm.startPrank(voter);
        tok.approve(address(stk), type(uint256).max);
        stk.stake(uint96(uint256(amt) * 20), 0);
        vm.stopPrank();
        // The allowance uses the balance 3 days before the commit (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(block.timestamp + 80 hours);
        uint40 R = uint40(block.timestamp + 36 hours);
        lying.escrowFor(voter, 1, amt, R);
        g = uint32(Windows.per(uint256(R), U0));

        lying.setBallot(1, voter, amt, true, 1);
        lying.setVerdict(1, false, 1); // not failed, and the winner is the option voted for ⇒ "voted correctly"
        vm.warp(uint256(R));
        stk.classifyBallots(voter, type(uint32).max);
        assertEq(
            stk.xLockedUpper(voter, uint40(block.timestamp)),
            0,
            unicode"precondition: key ready, correct votes unlocked (coef = c − X − W == 0), so the unstake proceeds"
        );

        vm.prank(voter);
        stk.unstake(uint96(uint256(amt) * 20 - left), type(uint32).max);

        uint96 addW0;
        (addW0, clip0) = stk.xKeyB(g);
        (,, uint8 started) = stk.xKeyC(g);
        assertEq(uint256(started), 0, "precondition: this unstake lands before the start");
        assertEq(uint256(addW0), 0, "precondition: the start is not processed yet, addW is still 0");
        assertEq(
            uint256(clip0),
            uint256(amt) - left,
            "precondition: before the start, clip accumulates as is, regardless of addW (_applyClips, started == 0)"
        );
    }

    // ===== No vote changes once the reveal window opens (WP Ch.5, "Blind Voting") =====
    //
    // The guard is `nowTs + H24 < R` (`StakingPersonal._escrowDownGate` for decrease/withdrawal,
    // `StakingPersonal._escrowUpGate` for increase; the split layout has the same two in `StakeVote.setVoteEscrow`).
    // `R` is the reveal end `E + 168h`, so this is equivalent to `nowTs < E + 144h`: before the reveal window opens.
    //
    // `SovereignVoting.withdrawCommit` has its own `Windows.commitOpen(nowTs, c.E)`, whose upper bound
    // `nowTs < E + 144h` coincides exactly with this staking-side guard.
    // So through an honest SovereignVoting the staking-side guard never fires: delete the `+ H24` and not a single
    // test on the normal path fails.
    //
    // It is a second line of defense against a lying SovereignVoting, so it can only be tested from the
    // trust-boundary side. Without it, a compromised SovereignVoting could let a voter withdraw their own vote during
    // the reveal window after seeing others' votes. That defeats blind voting: each vote can be revealed only by its
    // owner, and the only positive-expected-value strategy is to vote for the answer one truly believes is correct.
    //
    // Mutations to catch: removing `+ H24` from the single-contract decrease/withdrawal branch, from the same branch
    // in the split layout, and from the split increase branch. The related single-contract increase-branch change
    // `H24 → H48` tightens the gate and fails on the normal path at once; these three loosen it and are never visible
    // on the normal path.

    /// Sets up stake for `voter` and waits out the 72-hour lookback
    function _stakeAndWait(address voter, uint96 amt) internal {
        tok.transfer(voter, uint256(amt) * 20);
        vm.startPrank(voter);
        tok.approve(address(stk), type(uint256).max);
        stk.stake(uint96(uint256(amt) * 20), 0);
        vm.stopPrank();
        // The allowance uses the balance 3 days before the commit (WP Ch.5, "Voting Eligibility and Allowance")
        vm.warp(block.timestamp + 80 hours);
    }

    /// Pinning test (single-contract layout): withdrawal/decrease is allowed only before the reveal window opens
    /// (WP Ch.5, "Blind Voting").
    ///
    /// Two markets share the same `R`, with "inside" and "outside" placed one second apart:
    /// `nowTs + 24h == R − 1` passes, `nowTs + 24h == R` is blocked.
    /// Only a one-second gap tells them apart; with a wider gap, a change such as `<` to `<=` would still pass.
    function test_single_contract_withdraw_is_closed_once_the_reveal_window_opens() public {
        address voter = address(0xB0B);
        uint96 amt = 1_000e18;
        _stakeAndWait(voter, amt);

        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(bytes32(_escrowSel(voter, 1, amt, R)), bytes32(0), "precondition: first escrow on market 1 succeeds");
        assertEq(
            bytes32(_escrowSel(voter, 2, amt, R)),
            bytes32(0),
            "precondition: market 2 succeeds too, both ballots with the same R"
        );

        // -- Inside: one second before the reveal window --
        vm.warp(uint256(R) - 24 hours - 1);
        assertTrue(uint256(block.timestamp) + 24 hours < R, "precondition: nowTs + 24h is strictly less than R");
        assertEq(
            bytes32(_escrowSel(voter, 1, 0, R)),
            bytes32(0),
            "positive control: withdrawal allowed before the reveal window opens"
        );

        // -- Outside: exactly at the cutoff --
        vm.warp(uint256(R) - 24 hours);
        assertEq(uint256(block.timestamp) + 24 hours, uint256(R), "precondition: nowTs + 24h equals R exactly");
        assertEq(
            bytes32(_escrowSel(voter, 2, 0, R)),
            bytes32(ESCROW_CLOSED),
            "pin: once the reveal window opens, withdrawal is blocked with EscrowClosed"
        );
    }

    /// Pinning test (the other half of the test above): a decrease (not to 0) takes the same branch and must be
    /// blocked too.
    function test_single_contract_decrease_is_closed_too() public {
        address voter = address(0xB0C);
        uint96 amt = 1_000e18;
        _stakeAndWait(voter, amt);

        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(bytes32(_escrowSel(voter, 3, amt, R)), bytes32(0), "precondition: first escrow succeeds");

        vm.warp(uint256(R) - 24 hours);
        assertEq(
            bytes32(_escrowSel(voter, 3, amt / 2, R)),
            bytes32(ESCROW_CLOSED),
            "pin: decrease shares the withdrawal branch and is blocked once the reveal window opens"
        );
    }

    /// Pins the increase branch (the "loosening" direction).
    ///
    /// Note that the increase branch uses the `R` recorded at the first escrow, not the one passed in this call,
    /// so an arbitrarily distant `revealEndAt` cannot get around it (see the fifth point in
    /// `test_escrow_window_single_contract_and_state1`).
    function test_single_contract_increase_is_closed_once_the_reveal_window_opens() public {
        address voter = address(0xB0D);
        uint96 amt = 1_000e18;
        _stakeAndWait(voter, amt);

        uint40 R = uint40(block.timestamp + 36 hours);
        assertEq(bytes32(_escrowSel(voter, 5, amt, R)), bytes32(0), "precondition: first escrow succeeds");

        vm.warp(uint256(R) - 24 hours - 1);
        assertEq(
            bytes32(_escrowSel(voter, 5, amt + 1, R)),
            bytes32(0),
            "positive control: increase allowed before the reveal window opens"
        );

        vm.warp(uint256(R) - 24 hours);
        assertEq(
            bytes32(_escrowSel(voter, 5, amt + 2, uint40(uint256(R) + 1000 hours))),
            bytes32(ESCROW_CLOSED),
            "pin: the increase branch checks the first recorded R; a distant revealEndAt cannot get around it"
        );
    }
}
