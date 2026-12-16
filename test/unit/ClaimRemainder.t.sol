// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {AdminStub} from "../mocks/SettlementStubs.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {Token} from "../../src/Token.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakingOracleHarness} from "../base/StakingOracleHarness.sol";
import {PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// A claim pays only whole units; the remainder below 1 wei must stay on the books.
///
/// `StakingPersonal.claimReward`:
/// ```
/// uint256 p0 = ow[0] / P;   // whole units
/// ow[0] -= p0 * P;          // <- mutation: ow[0] = 0
/// ```
/// That mutation wipes out the remainder. The harm: the more often you claim, the more you lose. Every claim
/// would permanently drop the sub-unit part, which is money already credited to this user, and it would stay
/// stuck in the contract with no one able to claim it.
///
/// "Dust" is the few wei left over after entitlements have been credited to everyone, which nobody is entitled
/// to. The remainder wiped out here is already credited to someone; that is a different thing.
///
/// ===== Why the rest of the suite misses this: every fixture amount is a multiple of `1e18` =====
///
/// `owed` accumulates `stake·ΔA + cr − db`. In every existing fixture `stake` and `W` are multiples of `1e18`
/// (`1_000_000e18`, `200_000e18`, ...), and `P == 1e18` (`StakingBase.P`) ⇒ `owed % P` is always 0 ⇒
/// `ow[0] -= p0 * P` and `ow[0] = 0` write the same value ⇒ on those fixtures the mutation is a literal no-op.
///
/// So the whole point of these tests is a staked amount that is not a multiple: `1_000_000e18 + 7`.
/// The remainder is `(S·A) mod 1e18 = (7·A) mod 1e18`, nonzero unless `A` is a multiple of `1e18/7`, and
/// `A = ⌊(dR·P + carry)/D⌋` with the non-multiple denominator `D = S` will not hit that by coincidence.
/// A precondition assertion pins "the remainder really is nonzero", so the tests cannot quietly start passing
/// either way if the fixture is ever rounded off.
contract ClaimRemainderTest is TestBase {
    AdminStub admin;
    Token unrig;
    ERC20Mock a0;
    ERC20Mock a1;
    StakingOracleHarness stk;

    address constant U = address(0xB0B);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant DELTA = 1 days;
    uint256 constant M = 30;
    uint256 constant P = 1e18;

    /// Deliberately not a multiple of `1e18`: with a multiple, the mutation is a literal no-op
    uint96 constant S = uint96(1_000_000e18 + 7);

    uint256 U0;

    function setUp() public {
        U0 = (T0 / DELTA) * DELTA - 200 * DELTA;
        vm.warp(T0);
        admin = new AdminStub();
        unrig = new Token(address(this), address(this), address(0x7A5E), address(0x9E11));
        a0 = new ERC20Mock("DAI", "DAI", 18);
        a1 = new ERC20Mock("WETH", "WETH", 18);
        stk = new StakingOracleHarness(
            StakingCfg({
                voting: address(0xC0C0),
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
        unrig.transfer(U, uint256(S) * 2);
        vm.prank(U);
        unrig.approve(address(stk), type(uint256).max);
        vm.prank(U);
        stk.stake(S, 0);

        // One injection per dividend asset (amounts also non-multiples, and different for the two assets)
        vm.warp(T0 + 1 hours);
        a0.mint(address(stk), 3_000e18 + 11);
        stk.inject(address(a0));
        a1.mint(address(stk), 7_000e18 + 13);
        stk.inject(address(a1));

        vm.warp(T0 + 5 * DELTA); // advance so the release actually accrues
    }

    // ══════════════════════════════════════════════════════════════

    /// Pinning test: after a claim, `owed` must hold exactly the remainder.
    function test_claim_keeps_the_sub_unit_remainder() public {
        stk.classifyBallots(U, 0); // settle first so owed accrues

        (uint256 o0, uint256 o1) = stk.owedOf(U);
        assertTrue(
            o0 > P, "precondition: asset 0 accrued at least one whole unit, else claimReward reverts NothingToClaim"
        );
        assertTrue(
            o0 % P != 0, "non-degeneracy precondition: remainder is nonzero (on a multiple, the mutation is a no-op)"
        );
        assertTrue(o1 % P != 0, "non-degeneracy precondition: asset 1 remainder is nonzero too");
        assertTrue(o0 % P != o1 % P, "non-degenerate: the two remainders differ, so a swapped-assets change shows");

        uint256 r0 = o0 % P;
        uint256 r1 = o1 % P;

        vm.prank(U);
        stk.claimReward(PayOut(false, false), 0);

        (uint256 n0, uint256 n1) = stk.owedOf(U);
        assertEq(n0, r0, "asset 0 keeps exactly the remainder after the claim, not 0");
        assertEq(n1, r1, "asset 1: same");
    }

    /// The money side: only whole units are paid. Counterpart to the previous test, which pins what is left;
    /// this one pins what is paid out. Without it, changing `p0 = ow[0] / P` to `p0 = 0` would also keep the
    /// previous test green (`ow` untouched).
    function test_claim_pays_exactly_the_whole_units() public {
        stk.classifyBallots(U, 0);

        (uint256 o0, uint256 o1) = stk.owedOf(U);
        uint256 b0 = a0.balanceOf(U);
        uint256 b1 = a1.balanceOf(U);
        assertEq(b0, 0, "precondition: recipient holds none of asset 0 before the claim");
        assertEq(b1, 0, "precondition: same for asset 1");

        vm.prank(U);
        stk.claimReward(PayOut(false, false), 0);

        assertEq(a0.balanceOf(U), o0 / P, "pays exactly the whole units (rounded down)");
        assertEq(a1.balanceOf(U), o1 / P, "asset 1: same");
        assertTrue(a0.balanceOf(U) != a1.balanceOf(U), "non-degenerate: the two legs pay different amounts");
    }

    /// Two claims in a row, and not a single wei of remainder is lost. Wiping the remainder hurts frequent
    /// claimers most, and a single claim cannot show that accumulation; this test makes it visible. Time
    /// advances again before the second claim, and the remainder must carry over into the second one.
    function test_remainders_survive_across_two_claims() public {
        stk.classifyBallots(U, 0);
        (uint256 o0,) = stk.owedOf(U);
        uint256 r0 = o0 % P;
        vm.prank(U);
        stk.claimReward(PayOut(false, false), 0);
        assertEq(_owed0(), r0, "the first claim leaves the remainder");

        // Advance again; owed for the second claim is the remainder plus what accrued in this period
        vm.warp(block.timestamp + 3 * DELTA);
        stk.classifyBallots(U, 0);
        (uint256 o0b,) = stk.owedOf(U);
        assertTrue(o0b > r0, "precondition: the second period really accrued more");
        assertEq(o0b % P, (r0 + (o0b - r0)) % P, "identity self-check: the remainder is counted in with the carry");

        uint256 paid0 = a0.balanceOf(U);
        vm.prank(U);
        stk.claimReward(PayOut(false, false), 0);

        assertEq(_owed0(), o0b % P, "the second claim also leaves exactly the remainder");
        assertEq(a0.balanceOf(U) - paid0, o0b / P, "the second claim also pays whole units only");
    }

    function _owed0() internal view returns (uint256 v) {
        (v,) = stk.owedOf(U);
    }
}
