// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub, MarketsStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Outcome} from "../../src/Outcome.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {CommitItem, RevealItem} from "../../src/interfaces/UnrigTypes.sol";

/// Targeted tests: per-item skipping in batch reveal-on-behalf (`revealFor`),
/// `periodAgg` agreeing with the tally, and the `capSet` / `capEff` cache.
contract RevealBatchAndAggregatesTest is TestBase {
    AdminStub admin;
    MarketsStub markets;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;
    Outcome o;
    SovereignVoting voting;

    address constant CREATOR = address(0xC0);
    address[5] VOTERS = [address(0xA001), address(0xA002), address(0xA003), address(0xA004), address(0xA005)];

    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 U0;
    uint256 constant MID = 1;
    uint40 END;
    bytes32 constant SALT = keccak256("s");

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        markets = new MarketsStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);

        address predicted = _addrOf(address(this), vm.getNonce(address(this)) + 2);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: predicted,
                token: address(unrig),
                asset0: address(a0),
                asset1: address(a1),
                converter: address(0xC0f7),
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        o = new Outcome(address(markets), address(admin), predicted);
        voting = new SovereignVoting(address(stk), address(o), U0);
        assertEq(address(voting), predicted, "predicted voting");

        END = uint40(T0 + 1 days);
        markets.setBrief(MID, CREATOR, END, 3, uint40(T0));

        for (uint256 i = 0; i < VOTERS.length; ++i) {
            unrig.transfer(VOTERS[i], 1_000_000e18);
            vm.startPrank(VOTERS[i]);
            unrig.approve(address(stk), type(uint256).max);
            stk.stake(500_000e18, 0);
            vm.stopPrank();
        }
    }

    function _addrOf(address d, uint64 n) internal pure returns (address) {
        bytes memory data = n <= 0x7f
            ? abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n))
            : abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(data))));
    }

    function _h(uint256 mid, address v, uint8 opt, bytes32 salt) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(voting), mid, v, opt, salt));
    }

    function _openCommit() internal {
        vm.warp(END + Windows.B120);
    }

    // ============== Per-item skipping in batch reveal-on-behalf ==============

    /// A batch of 5: one already revealed by the voter (code 2), one with a wrong salt (code 4), one with an
    /// out-of-range option (code 3), one with no commit (code 1); the rest are tallied and the call succeeds.
    /// An implementation that reverts the whole call on any bad item must fail this test.
    function test_per_item_skip_with_codes() public {
        _openCommit();
        // 0, 1, 2, 3 commit; 4 does not (code 1)
        for (uint256 i = 0; i < 4; ++i) {
            vm.prank(VOTERS[i]);
            voting.commit(MID, _h(MID, VOTERS[i], 1, SALT), uint96(1000e18 * (i + 1)), 0);
        }
        vm.warp(END + Windows.B144);

        // Voter 0 reveals first → that batch item should get code 2
        vm.prank(VOTERS[0]);
        voting.reveal(MID, 1, SALT);

        RevealItem[] memory items = new RevealItem[](5);
        items[0] = RevealItem(VOTERS[0], 1, SALT); // code 2, already revealed
        items[1] = RevealItem(VOTERS[1], 1, keccak256("wrong")); // code 4, wrong salt
        items[2] = RevealItem(VOTERS[2], 99, SALT); // code 3, option out of range
        items[3] = RevealItem(VOTERS[3], 1, SALT); // valid
        items[4] = RevealItem(VOTERS[4], 1, SALT); // code 1, no commit

        uint8[] memory status = voting.revealFor(MID, items);
        assertEq(uint256(status[0]), 2, "code 2: already revealed");
        assertEq(uint256(status[1]), 4, "code 4: wrong salt");
        assertEq(uint256(status[2]), 3, "code 3: option out of range");
        assertEq(uint256(status[3]), 0, "valid item: status = 0");
        assertEq(uint256(status[4]), 1, "code 1: no commit");

        // Tally = the reference value with only voters 0 and 3 revealed
        (,,, uint96 committed, uint96 revealed) = voting.tallyOf(MID);
        assertEq(uint256(revealed), uint256(1000e18 + 4000e18), "only the votes of voters 0 and 3 were tallied");
        assertEq(uint256(committed), uint256(1000e18 + 2000e18 + 3000e18 + 4000e18), "committed unchanged");
    }

    /// Positive control: an all-valid batch; all five items get 0 and are all tallied
    function test_all_valid_batch() public {
        _openCommit();
        for (uint256 i = 0; i < 5; ++i) {
            vm.prank(VOTERS[i]);
            voting.commit(MID, _h(MID, VOTERS[i], 1, SALT), uint96(1000e18), 0);
        }
        vm.warp(END + Windows.B144);
        RevealItem[] memory items = new RevealItem[](5);
        for (uint256 i = 0; i < 5; ++i) {
            items[i] = RevealItem(VOTERS[i], 1, SALT);
        }
        uint8[] memory status = voting.revealFor(MID, items);
        for (uint256 i = 0; i < 5; ++i) {
            assertEq(uint256(status[i]), 0, "every item is 0 when all are valid");
        }
        (,,,, uint96 revealed) = voting.tallyOf(MID);
        assertEq(uint256(revealed), 5000e18, "all five votes tallied");
    }

    // ============== periodAgg agrees with the tally ==============

    /// After a mixed sequence of commits, overwrites, withdrawals, reveals and reveals on behalf,
    /// `periodAgg[g] == Σ_{cases on key g} _contrib(current tally)`.
    /// An implementation that computes the "before" contribution only after writing the tally (so it reads the
    /// same tally twice and the delta is always 0) must fail this test.
    function test_periodAgg_matches_contrib() public {
        _openCommit();
        // Commits
        vm.prank(VOTERS[0]);
        voting.commit(MID, _h(MID, VOTERS[0], 1, SALT), 3000e18, 0);
        vm.prank(VOTERS[1]);
        voting.commit(MID, _h(MID, VOTERS[1], 2, SALT), 2000e18, 0);
        vm.prank(VOTERS[2]);
        voting.commit(MID, _h(MID, VOTERS[2], 1, SALT), 1000e18, 0);
        // Overwrite without increasing the amount (change of option)
        vm.prank(VOTERS[2]);
        voting.commit(MID, _h(MID, VOTERS[2], 2, SALT), 1000e18, 0);
        // Withdrawal
        vm.prank(VOTERS[1]);
        voting.withdrawCommit(MID);

        vm.warp(END + Windows.B144);
        vm.prank(VOTERS[0]);
        voting.reveal(MID, 1, SALT);
        RevealItem[] memory items = new RevealItem[](1);
        items[0] = RevealItem(VOTERS[2], 2, SALT);
        voting.revealFor(MID, items);

        _assertPeriodAggMatches();
    }

    /// Checks after every step: with the assertion inside the sequence, a failure points to the step that broke
    function test_periodAgg_matches_after_every_step() public {
        _openCommit();
        for (uint256 i = 0; i < 4; ++i) {
            vm.prank(VOTERS[i]);
            voting.commit(MID, _h(MID, VOTERS[i], uint8(1 + (i % 2)), SALT), uint96(1000e18 * (i + 1)), 0);
            _assertPeriodAggMatches();
        }
        vm.prank(VOTERS[1]);
        voting.withdrawCommit(MID);
        _assertPeriodAggMatches();

        vm.warp(END + Windows.B144);
        for (uint256 i = 0; i < 4; ++i) {
            if (i == 1) continue; // the one that withdrew has nothing to reveal
            vm.prank(VOTERS[i]);
            voting.reveal(MID, uint8(1 + (i % 2)), SALT);
            _assertPeriodAggMatches();
        }
    }

    /// `periodAgg[g]` must equal the sum of `_contrib` over all cases on that key.
    /// This test has a single case, so it compares directly with that case's `_contrib`.
    function _assertPeriodAggMatches() internal view {
        (uint40 E,,, bool opened, uint32 g) = voting.caseOf(MID);
        if (!opened) return;
        E;
        (uint96 top, bool tie,, uint96 committed, uint96 revealed) = voting.tallyOf(MID);
        // success → (topVotes, committed − topVotes); governance failure → (0, committed − revealed)
        uint96 wantWin;
        uint96 wantLoss;
        if (!Windows.govFailed(top, tie)) {
            wantWin = top;
            wantLoss = committed - top;
        } else {
            wantLoss = committed - revealed;
        }
        (uint96 win, uint96 loss) = voting.periodAgg(g);
        assertEq(uint256(win), uint256(wantWin), "periodAgg.win must equal _contrib.win");
        assertEq(uint256(loss), uint256(wantLoss), "periodAgg.loss must equal _contrib.loss");
    }

    // ============== capSet / capEff cache ==============

    /// `capSet` is set only once the next minter registration has taken effect; until then it is re-read each time.
    /// Here `minterIndex = 0` and the Token holds only the genesis entry, so `minterAt(1)` is always empty →
    /// never capped, and `capSet` is never set. This test pins "no caching when there is no next entry".
    function test_no_cap_when_no_next_minter() public {
        _openCommit();
        // The commit goes through, so _quota was not blocked by a spurious cap
        vm.prank(VOTERS[0]);
        voting.commit(MID, _h(MID, VOTERS[0], 1, SALT), 1000e18, 0);
        (uint96 amt,,) = voting.ballotOf(MID, VOTERS[0]);
        assertEq(uint256(amt), 1000e18, "no cap when there is no next registration");

        // The Token really has no second entry
        (address m2,) = _minterAt(1);
        assertEq(m2, address(0), "minterAt(1) must be empty; the test means something only if this holds");
    }

    function _minterAt(uint256 i) internal view returns (address m, uint40 eff) {
        (bool ok, bytes memory ret) = address(unrig).staticcall(abi.encodeWithSignature("minterAt(uint256)", i));
        if (!ok || ret.length < 64) return (address(0), 0);
        (m, eff) = abi.decode(ret, (address, uint40));
    }
}
