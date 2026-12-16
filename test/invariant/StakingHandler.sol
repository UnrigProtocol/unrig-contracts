// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Token} from "../../src/Token.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// Action generator for StakingInvariants: random actions on a random timeline. It never asserts anything itself.
/// All assertions are the `invariant_*` functions in `StakingInvariants.t.sol`, run after every step.
///
/// Three rules:
///   (1) every action is wrapped in a low-level call, so a call rejected by protocol rules does not end the
///       sequence (rejections are normal, e.g. not enough allowance, window not open);
///   (2) time only moves forward, in bounded steps, so the commit and reveal windows have a chance to be hit;
///   (3) windows are hit by choosing, not by luck: `hReveal` looks for a case whose reveal window is open now.
///       Otherwise a random walk almost never manages a reveal, and the sequence is left with only staking and
///       claiming.
contract StakingHandler is TestBase {
    StakingOracleHarness public immutable stk;
    SovereignVoting public immutable voting;
    MarketsStub public immutable markets;
    Token public immutable unrig;
    ERC20Mock public immutable a0;
    ERC20Mock public immutable a1;

    address constant CREATOR = address(0xC0);
    bytes32 constant SALT = keccak256("x9");

    address[4] internal actors;

    /// Cases opened so far, and the key of each
    uint256[] internal mids;
    mapping(uint256 => uint32) internal keyOfMid;
    uint32[] internal keys;
    mapping(uint32 => bool) internal keySeen;

    /// How many times each action actually succeeded (for the coverage self-check in StakingInvariants.t.sol)
    mapping(bytes32 => uint256) public hits;

    constructor(
        StakingOracleHarness s,
        SovereignVoting c,
        MarketsStub m,
        Token t,
        ERC20Mock x0,
        ERC20Mock x1,
        address[4] memory who
    ) {
        stk = s;
        voting = c;
        markets = m;
        unrig = t;
        a0 = x0;
        a1 = x1;
        actors = who;
    }

    // ───── Reads for the assertion side ─────

    function actorAt(uint256 i) external view returns (address) {
        return actors[i % 4];
    }

    function nMids() external view returns (uint256) {
        return mids.length;
    }

    function midAt(uint256 i) external view returns (uint256) {
        return mids[i];
    }

    function nKeys() external view returns (uint256) {
        return keys.length;
    }

    function keyIdxAt(uint256 i) external view returns (uint32) {
        return keys[i];
    }

    function keyOf(uint256 mid) external view returns (uint32) {
        return keyOfMid[mid];
    }

    function hit(string memory k) external view returns (uint256) {
        return hits[keccak256(bytes(k))];
    }

    // ───── Actions ─────

    /// Time only moves forward, 1 hour to 3 days per step
    function hWarp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1 hours, 3 days));
        _bump("warp");
    }

    function hAdvance(uint256 steps) external {
        _try(address(stk), abi.encodeWithSignature("advance(uint32)", uint32(bound(steps, 1, 64))), "advance");
    }

    function hStake(uint256 who, uint256 amt) external {
        address u = actors[who % 4];
        uint96 x = uint96(bound(amt, 1e18, 400_000e18));
        vm.prank(u);
        _try(address(stk), abi.encodeWithSignature("stake(uint96,uint32)", x, type(uint32).max), "stake");
    }

    function hUnstake(uint256 who, uint256 amt) external {
        address u = actors[who % 4];
        uint256 st = stk.stakeOf(u);
        if (st == 0) return;
        uint96 x = uint96(bound(amt, 1, st));
        vm.prank(u);
        _try(address(stk), abi.encodeWithSignature("unstake(uint96,uint32)", x, type(uint32).max), "unstake");
    }

    function hClaim(uint256 who) external {
        address u = actors[who % 4];
        vm.prank(u);
        _try(
            address(stk),
            abi.encodeWithSignature("claimReward((bool,bool),uint32)", PayOut(false, false), type(uint32).max),
            "claim"
        );
    }

    function hClassify(uint256 who, uint256 budget) external {
        address u = actors[who % 4];
        _try(
            address(stk),
            abi.encodeWithSignature("classifyBallots(address,uint32)", u, uint32(bound(budget, 0, 8))),
            "classify"
        );
    }

    function hInject(uint256 which, uint256 amt) external {
        bool zero = which % 2 == 0;
        ERC20Mock t = zero ? a0 : a1;
        uint256 x = zero ? bound(amt, 1e18, 5_000e18) : bound(amt, 1e15, 3e18);
        t.mint(address(stk), x);
        _try(address(stk), abi.encodeWithSignature("inject(address)", address(t)), "inject");
    }

    /// Opens a case that is in its commit window right now, and has this user commit a vote with their current
    /// allowance
    function hOpenAndCommit(uint256 who, uint256 opt) external {
        address u = actors[who % 4];
        uint256 nowTs = block.timestamp;
        if (nowTs < 200 hours) return;
        uint256 mid = mids.length + 1;
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));

        uint256 q = _quota(u, mid);
        if (q == 0) {
            return; // case opened but nobody voted; the next round opens another; no effect on the assertions
        }
        uint8 o = uint8(bound(opt, 1, 3));
        vm.prank(u);
        (bool ok,) = address(voting)
            .call(
                abi.encodeWithSignature(
                    "commit(uint256,bytes32,uint96,uint32)", mid, _h(mid, u, o), uint96(q), uint32(0)
                )
            );
        if (!ok) return;

        mids.push(mid);
        uint32 g = uint32(Windows.per(uint256(uint40(nowTs - 121 hours)) + Windows.B168, stk.xU0()));
        keyOfMid[mid] = g;
        if (!keySeen[g]) {
            keySeen[g] = true;
            keys.push(g);
        }
        _bump("commit");
    }

    /// Picks, among the open cases, one whose reveal window is open now and where this user has an unrevealed
    /// vote, and reveals it
    function hReveal(uint256 who, uint256 optSeed) external {
        address u = actors[who % 4];
        for (uint256 i = 0; i < mids.length; ++i) {
            uint256 mid = mids[i];
            (uint96 amt, bool revealed,) = voting.ballotOf(mid, u);
            if (amt == 0 || revealed) continue;
            // Try all three options: only the committed one matches the hash; the others revert with HashMismatch
            for (uint8 o = 1; o <= 3; ++o) {
                uint8 oo = uint8(bound(uint256(o) + optSeed, 1, 3));
                vm.prank(u);
                (bool ok,) =
                    address(voting).call(abi.encodeWithSignature("reveal(uint256,uint8,bytes32)", mid, oo, SALT));
                if (ok) {
                    _bump("reveal");
                    return;
                }
            }
        }
    }

    /// Has another user vote on an existing case: only different options on the same case produce a losing side,
    /// so that `lossR` and the exemption terms are not always zero
    function hCommitOnExisting(uint256 who, uint256 midSeed, uint256 opt) external {
        if (mids.length == 0) return;
        address u = actors[who % 4];
        uint256 mid = mids[midSeed % mids.length];
        (uint40 E,,, bool opened,) = voting.caseOf(mid);
        if (!opened) return;
        if (!Windows.commitOpen(block.timestamp, uint256(E))) return;
        (uint96 had,,) = voting.ballotOf(mid, u);
        if (had != 0) return; // this action only adds new voters
        uint256 q = _quota(u, mid);
        if (q == 0) return;
        uint8 o = uint8(bound(opt, 1, 3));
        vm.prank(u);
        (bool ok,) = address(voting)
            .call(
                abi.encodeWithSignature(
                    "commit(uint256,bytes32,uint96,uint32)", mid, _h(mid, u, o), uint96(q), uint32(0)
                )
            );
        if (ok) _bump("commit2");
    }

    /// A full voting round: open a case → four users commit to their options → jump to the reveal window → some
    /// of them reveal.
    ///
    /// Why a macro action: the commit and reveal windows are 24 hours each with a day between them, and the
    /// boundary-advancing actions keep jumping past them. A purely random walk never manages a single reveal, so
    /// losing votes, exemptions and boosts never occur, and the cross-contract checks and the boost term of the
    /// `cut.D` invariant run on nothing.
    /// The randomness stays in who votes, how much, for which option, and who does not reveal: those are the
    /// dimensions the assertions need to stress.
    function hVotingRound(uint256 seed) external {
        uint256 nowTs = block.timestamp;
        if (nowTs < 300 hours) return;
        uint256 mid = mids.length + 1;
        markets.setBrief(mid, CREATOR, uint40(nowTs - 121 hours), 3, uint40(nowTs - 200 hours));

        uint8[4] memory opts;
        bool any;
        for (uint256 i = 0; i < 4; ++i) {
            address u = actors[i];
            uint256 q = _quota(u, mid);
            if (q == 0) continue;
            uint256 amt = ((seed >> (i * 3)) & 1) == 1 ? q / 2 + 1 : q; // sometimes less than the full allowance
            if (amt == 0 || amt > q) continue;
            uint8 o = uint8(1 + ((seed >> (i * 5 + 1)) % 3));
            vm.prank(u);
            (bool ok,) = address(voting)
                .call(
                    abi.encodeWithSignature(
                        "commit(uint256,bytes32,uint96,uint32)", mid, _h(mid, u, o), uint96(amt), uint32(0)
                    )
                );
            if (ok) {
                opts[i] = o;
                any = true;
            }
        }
        if (!any) return;

        mids.push(mid);
        uint32 g = uint32(Windows.per(uint256(uint40(nowTs - 121 hours)) + Windows.B168, stk.xU0()));
        keyOfMid[mid] = g;
        if (!keySeen[g]) {
            keySeen[g] = true;
            keys.push(g);
        }
        _bump("commit");

        // The reveal window is [E+144h, E+168h) = [nowTs+23h, nowTs+47h)
        vm.warp(nowTs + 24 hours);
        for (uint256 i = 0; i < 4; ++i) {
            if (opts[i] == 0) continue;
            if (((seed >> (i * 7 + 2)) & 3) == 0) continue; // about a quarter of voters do not reveal
            vm.prank(actors[i]);
            (bool ok,) =
                address(voting).call(abi.encodeWithSignature("reveal(uint256,uint8,bytes32)", mid, opts[i], SALT));
            if (ok) _bump("reveal");
        }
        _bump("round");
    }

    /// Moves time into the reveal window, then reveals. Random steps almost never land in that 24-hour window;
    /// left to luck, the sequence never has a reveal and the cross-contract checks are all vacuous.
    /// Time still only moves forward.
    function hJumpToReveal(uint256 who) external {
        address u = actors[who % 4];
        for (uint256 i = 0; i < mids.length; ++i) {
            uint256 mid = mids[i];
            (uint96 amt, bool rv,) = voting.ballotOf(mid, u);
            if (amt == 0 || rv) continue;
            (uint40 E,,,,) = voting.caseOf(mid);
            uint256 lo = uint256(E) + Windows.B144;
            uint256 hi = uint256(E) + Windows.B168;
            if (block.timestamp >= hi) continue; // this vote missed its window; keep it as a "did not reveal" sample
            if (block.timestamp < lo) vm.warp(lo + 1 hours);
            for (uint8 o = 1; o <= 3; ++o) {
                vm.prank(u);
                (bool ok,) =
                    address(voting).call(abi.encodeWithSignature("reveal(uint256,uint8,bytes32)", mid, o, SALT));
                if (ok) {
                    _bump("reveal");
                    return;
                }
            }
            return;
        }
    }

    /// Moves time past a key's start (or end), then advances, so that `_stepStart` / `_stepEnd` actually run.
    /// Without this `keyC[g].started` stays 0, and the cross-contract checks and the boost term of the `cut.D`
    /// invariant are all vacuous.
    function hJumpPastBoundary(uint256 seed, bool end) external {
        if (keys.length == 0) return;
        uint32 g = keys[seed % keys.length];
        uint256 k = end ? uint256(g) + 1 + stk.xM() : uint256(g) + 1;
        uint256 b = Windows.bnd(k, stk.xU0());
        if (block.timestamp < b) vm.warp(b + 1 hours);
        _try(address(stk), abi.encodeWithSignature("advance(uint32)", type(uint32).max), "advance");
        _bump(end ? "jumpEnd" : "jumpStart");
    }

    // ───── Internal ─────

    function _h(uint256 mid, address v, uint8 opt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, SALT));
    }

    function _quota(address v, uint256 mid) internal returns (uint256 q) {
        (,,, uint40 st) = markets.brief(mid);
        (bool ok, bytes memory ret) = address(stk)
            .call(abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", v, mid, st, uint32(0)));
        if (ok || ret.length < 36) return 0;
        assembly { q := mload(add(ret, 0x24)) }
    }

    function _try(address t, bytes memory data, string memory tag) internal {
        (bool ok,) = t.call(data);
        if (ok) _bump(tag);
    }

    function _bump(string memory tag) internal {
        hits[keccak256(bytes(tag))] += 1;
    }
}
