// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Fixture} from "../base/Fixture.sol";
import {AdminStub, VotingStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {Outcome} from "../../src/Outcome.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Gas on the Outcome / UmaAdapter critical paths. External environment is the Fixture default (OOv3 mock with a
/// 0.1 WETH minimum bond, WETH9Mock); Admin / SovereignVoting / Markets are stubs (Markets.depositBond only bumps
/// two counters; the real Markets also pulls 500 through the Converter).
contract OutcomeGasTest is TestBase, Fixture {
    AdminStub admin;
    VotingStub voting;
    MarketsStub markets;
    Outcome o;
    UmaAdapter adapter;

    address constant CREATOR = address(0xC0);
    address constant A = address(0xA1);
    uint256 constant T0 = 1_700_000_000;
    uint40 END;

    function setUp() public {
        deployFixture(); // deploy Fixture first (it precomputes the pocket address from the nonce)
        vm.warp(T0);
        admin = new AdminStub();
        voting = new VotingStub();
        markets = new MarketsStub();
        o = new Outcome(address(markets), address(admin), address(voting));
        adapter = new UmaAdapter(address(oo), address(weth), address(o), address(markets), "ASSERT_TRUTH", 7200);
        admin.setAdapter(address(adapter));
        END = uint40(T0 + 1 days);
        // Market 1: short text, 2 options, creator 0xC0; market 4: creator = this contract (for the creator's first
        // report); market 5: for the closing challenge
        markets.setBrief(1, CREATOR, END, 2, uint40(T0));
        markets.setBrief(4, address(this), END, 2, uint40(T0));
        markets.setBrief(5, CREATOR, END, 2, uint40(T0));
        string[] memory labels = new string[](2);
        labels[0] = "Yes";
        labels[1] = "No";
        markets.setText(1, "Will X happen?", "Resolves YES if X happens before the deadline.", labels);
        // Market 2: 254 options, about 30 KB of text (the long-text test)
        markets.setBrief(2, CREATOR, END, 254, uint40(T0));
        string[] memory many = new string[](254);
        string memory lab = string(_rep("L", 40));
        for (uint256 i = 0; i < 254; ++i) {
            many[i] = lab;
        }
        markets.setText(2, string(_rep("T", 200)), string(_rep("D", 20_000)), many);
        vm.deal(address(this), 10 ether);
    }

    function _rep(bytes1 c, uint256 n) internal pure returns (bytes memory b) {
        b = new bytes(n);
        for (uint256 i = 0; i < n; ++i) {
            b[i] = c;
        }
    }

    /// Minimum gasLimit by bisection, with value (TestBase.minGasLimit sends no value)
    function _minGasValue(address target, bytes memory data, uint256 value, uint256 lo, uint256 hi)
        internal
        returns (uint256)
    {
        uint256 sn = vm.snapshotState();
        (bool ok,) = target.call{gas: hi, value: value}(data);
        vm.revertToState(sn);
        if (!ok) revert("minGasValue: hi too low");
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            sn = vm.snapshotState();
            (bool k,) = target.call{gas: mid, value: value}(data);
            vm.revertToState(sn);
            if (k) hi = mid;
            else lo = mid + 1;
        }
        return hi;
    }

    function _measure(string memory name, bytes memory data, uint256 value) internal {
        uint256 lim = _minGasValue(address(o), data, value, 21_000, 12_000_000);
        uint256 g = gasBefore();
        (bool ok,) = address(o).call{value: value}(data);
        uint256 used = gasAfter(g);
        assertTrue(ok, name);
        assertUnderCap(lim, name);
        reportGas(name, used, lim);
    }

    // ═════ Local reporting ═════

    function test_gas_report_creator() public {
        vm.warp(END + 1 hours);
        _measure("report creator (exclusive period)", abi.encodeCall(Outcome.report, (4, 1, PayIn.STABLE)), 0);
    }

    function test_gas_report_backup_and_challenge() public {
        vm.warp(END + 13 hours);
        _measure("report backup (12-108h, stub depositBond)", abi.encodeCall(Outcome.report, (1, 0, PayIn.STABLE)), 0);
        vm.warp(END + 20 hours);
        vm.prank(A);
        o.challenge(1, 1, PayIn.STABLE);
        vm.warp(END + 30 hours);
        _measure("challenge (reset window)", abi.encodeCall(Outcome.challenge, (1, 0, PayIn.STABLE)), 0);
    }

    /// Only a market with a report submitted before hour 108 takes closing challenges (the whitepaper does not state
    /// this precondition; see docs/known-issues.md). Report at 100h (deadline 112h), then at 110h measure the first
    /// closing challenge (sets contested) and a later one (already contested, contested is not written again)
    function test_gas_closingChallenge() public {
        vm.warp(END + 100 hours);
        vm.prank(A);
        o.report(5, 0, PayIn.STABLE);
        vm.warp(END + 110 hours);
        _measure(
            "closingChallenge (reported at 100h, first join marks contested, 110h)",
            abi.encodeCall(Outcome.closingChallenge, (5, 1, PayIn.STABLE)),
            0
        );
        _measure(
            "closingChallenge (already contested, 110h)",
            abi.encodeCall(Outcome.closingChallenge, (5, 1, PayIn.STABLE)),
            0
        );
    }

    // ═════ UMA ═════

    function test_gas_initiateUma_short() public {
        vm.warp(END + 50 hours);
        _measure("initiateUma short text, 2 options", abi.encodeCall(Outcome.initiateUma, (1, 1)), 0.1 ether);
    }

    function test_gas_initiateUma_long_254() public {
        vm.warp(END + 50 hours);
        _measure("initiateUma ~30KB text, 254 options", abi.encodeCall(Outcome.initiateUma, (2, 7)), 0.1 ether);
    }

    function test_gas_uma_resolve_to_lock() public {
        vm.warp(END + 50 hours);
        o.initiateUma{value: 0.1 ether}(1, 1);
        (,,, bytes32 id) = o.umaRequest(1, 1);
        vm.warp(END + 52 hours);
        bytes memory data = abi.encodeCall(oo.resolve, (id, true));
        uint256 lim = minGasLimit(address(oo), data, 21_000, 3_000_000);
        uint256 g = gasBefore();
        oo.resolve(id, true);
        uint256 used = gasAfter(g);
        reportGas("OOv3 resolve -> adapter -> deliverUma (lock)", used, lim);
    }

    // ═════ Views ═════

    function test_gas_views() public {
        vm.warp(END + 1 hours);
        vm.prank(CREATOR);
        o.report(1, 1, PayIn.STABLE);
        vm.warp(END + 50 hours);
        uint256 g = gasBefore();
        o.resolution(5);
        log("[gas] resolution RESOLVING (uAt path) used=", gasAfter(g));
        g = gasBefore();
        o.resolution(1);
        log("[gas] resolution LOCKED local (no uAt) used=", gasAfter(g));
        vm.warp(END + 121 hours);
        g = gasBefore();
        o.commitGate(5);
        log("[gas] commitGate OPEN used=", gasAfter(g));
        g = gasBefore();
        o.phase(5);
        log("[gas] phase (commit) used=", gasAfter(g));
        vm.warp(END + Windows.B168);
        g = gasBefore();
        o.resolution(5);
        log("[gas] resolution after R (reads SovereignVoting) used=", gasAfter(g));
    }
}
