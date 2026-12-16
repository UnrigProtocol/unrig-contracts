// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {Lens} from "../../src/Lens.sol";
import {IMarkets} from "../../src/interfaces/IMarkets.sol";
import {IClaims} from "../../src/interfaces/ISettlement.sol";
import {IStaking} from "../../src/interfaces/IStaking.sol";
import {Windows} from "../../src/lib/Windows.sol";
import {PayIn} from "../../src/interfaces/UnrigTypes.sol";

/// Deployment-time wiring cross-checks in `src/Lens.sol`, and the left boundary of a period in `classifyPending`.
///
/// This file tests `src/Lens.sol` itself, in the single-contract layout.
///
/// ----- Expected values (all computed in the test, never taken from the implementation) -----
///
/// (1) Deployment-time wiring cross-checks: the constructor verifies the cross-references.
/// "A mismatch must fail" and "correct wiring must succeed" are a pair; with only one half, both the `!=` and the `==`
/// version pass.
///
/// (2) Period left boundary: periods are half-open, closed on the left. `bnd(g) = u0 + g·delta` is the start of period
/// g, and the period counts as entered the moment it is reached. The check is "`bnd(r.g) > nowTs` ⇒ skip", so the
/// instant `bnd(g) == nowTs` must be scanned.
///
/// How to produce `bnd(g) == nowTs` (the whole difficulty of this file):
///   a ballot's key is `g = per(R)` with `R = E + 168h` (`revealEndAt`), and `bnd(g) ≤ R < bnd(g+1)`. For a ballot in
///   that key with R ≤ nowTs to exist at the instant `bnd(g) == nowTs`, R must sit exactly on a period boundary and
///   nowTs must equal R, to the second.
///   `Live` has `DELTA = 1 days` and `U0 = ⌊T0/1d⌋·1d − 200·1d`, a multiple of 86400, and `168h = 7 × 86400`, so taking
///   endTime as a multiple of 86400 puts `R = E + 604800` exactly on some `bnd(g)`. The existing fixtures (`LensOne`
///   uses `T0 + 30 days`, and `T0 = 1_700_000_000` is not a multiple of 86400) can never reach this instant.

/// Exists only to turn a failing constructor into an external call that can be caught; makes no checks itself.
contract LensWiringDeployer {
    function deploy(Lens.LensArgs memory a) external returns (address) {
        return address(new Lens(a));
    }
}

/// Stand-in Markets for the backlink test: `ADMIN()` matches the real Admin, but it is not the Markets that Claims
/// recognizes.
contract MarketsAdminStub {
    address public immutable ADMIN;

    constructor(address admin_) {
        ADMIN = admin_;
    }
}

/// ===== 1. Deployment-time wiring cross-checks =====
///
/// This half is a separate contract, and its `setUp` deploys no Lens, for a concrete reason: with the check inverted,
/// construction fails for the correct wiring too, so a Lens built in `setUp` would make every test in the suite fail
/// in setUp. Here every construction happens inside the test body, through a low-level `call` via
/// `LensWiringDeployer`, with success or failure mapped to a sentinel address, so a failure always shows up in an
/// address-equality or state assertion.
contract LensWiringCheckTest is TestBase, Live {
    /// An address that is never any real contract, used to build a wiring mismatch
    address internal constant WRONG = address(0xBADBAD);
    uint256 internal constant T0 = 1_700_000_000;

    LensWiringDeployer internal deployer;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        deployer = new LensWiringDeployer();
    }

    function _goodArgs() internal view returns (Lens.LensArgs memory) {
        return Lens.LensArgs({
            token: address(unrig),
            admin: address(admin),
            markets: address(markets),
            factory: address(factory),
            settlement: address(settlement),
            claims: address(settlement), // unsplit: claims == settlement
            outcome: address(outcome),
            voting: address(voting),
            staking: address(staking),
            stakeLedger: address(staking), // unsplit: stakeLedger == staking
            oracle: address(oracle),
            converter: address(conv),
            umaAdapter0: address(uma),
            lensMarkets: address(0),
            lensStake: address(0),
            minterIndex: 0
        });
    }

    /// Every construction is caught through this: success gives the real address, failure the sentinel `address(0)`.
    ///
    /// Not `try new Lens(...)`: a bare `revert()` goes straight through try/catch and fails the whole test with
    /// `EvmError: Revert`. Only an external contract plus a low-level `call` can catch it.
    function _tryNew(Lens.LensArgs memory a) internal returns (address) {
        (bool ok, bytes memory ret) = address(deployer).call(abi.encodeCall(LensWiringDeployer.deploy, (a)));
        if (!ok || ret.length != 32) return address(0);
        return abi.decode(ret, (address));
    }

    /// Precondition: the address used for the mismatch really is not the one Markets recognizes (otherwise the test
    /// below is always true).
    function test_premise_the_wrong_admin_really_differs() public view {
        assertTrue(WRONG != address(admin), "precondition: WRONG is not the real Admin");
    }

    /// Precondition: Markets really recognizes this Admin (puts the left-hand side of the tested check on record).
    function test_premise_markets_points_back_at_the_real_admin() public view {
        assertEq(markets.ADMIN(), address(admin), "precondition: Markets.ADMIN() is the real Admin");
    }

    /// First half: a deployment with a mismatched admin must not produce a Lens.
    /// With the first check in the `Lens` constructor (`IMarkets(a.markets).ADMIN() != a.admin`) inverted to `==`, this
    /// construction succeeds and returns a nonzero address → the address-equality assertion fails.
    function test_a_mismatched_admin_cannot_be_deployed() public {
        Lens.LensArgs memory a = _goodArgs();
        a.admin = WRONG;
        assertEq(_tryNew(a), address(0), "a deployment whose admin does not match Markets.ADMIN() must fail");
    }

    /// Second half: a correctly wired deployment must succeed.
    /// With only the test above, both the `!=` and the `==` version pass: a one-sided assertion cannot tell "blocks
    /// mismatches" from "lets only mismatches through". With the check inverted this construction reverts and the
    /// sentinel comes back as `address(0)` → fails.
    function test_the_correctly_wired_deployment_succeeds() public {
        assertTrue(_tryNew(_goodArgs()) != address(0), "construction must succeed when all cross-references match");
    }

    /// The third check in the same constructor (`IStaking(a.staking).VOTING() != a.voting`): the SovereignVoting that
    /// Staking recognizes must equal the one this Lens records.
    function test_a_mismatched_voting_cannot_be_deployed() public {
        Lens.LensArgs memory a = _goodArgs();
        a.voting = WRONG;
        assertEq(_tryNew(a), address(0), "a deployment whose voting does not match Staking.VOTING() must fail");
    }

    /// The second check in the same constructor (`IClaims(a.claims).MARKETS() != a.markets`): the Markets that Claims
    /// recognizes must equal the one this Lens records. `markets` is a stub whose `ADMIN()` matches, so the first
    /// check passes and the revert can only come from this one: `Claims.MARKETS()` is read, `Staking.VOTING()` (the
    /// third check) never is, and the revert carries no data, as every wiring mismatch in the constructor does.
    function test_the_claims_to_markets_backlink_is_checked_too() public {
        Lens.LensArgs memory a = _goodArgs();
        a.markets = address(new MarketsAdminStub(address(admin)));
        assertTrue(IClaims(a.claims).MARKETS() != a.markets, "precondition: Claims recognizes a different Markets");
        vm.expectCall(a.markets, abi.encodeWithSelector(IMarkets.ADMIN.selector));
        vm.expectCall(a.claims, abi.encodeWithSelector(IClaims.MARKETS.selector));
        vm.expectCall(a.staking, abi.encodeWithSelector(IStaking.VOTING.selector), 0);
        (bool ok, bytes memory ret) = address(deployer).call(abi.encodeCall(LensWiringDeployer.deploy, (a)));
        assertFalse(ok, "a deployment whose markets does not match Claims.MARKETS() must fail");
        assertEq(ret.length, 0, "reverts without error data at the Claims.MARKETS() check");
    }
}

/// ===== 2. Period left boundary in `classifyPending` =====
contract LensPendingBoundaryTest is TestBase, Live {
    address internal constant CREATOR = address(0xC0);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA401);
    address internal constant VOTER = address(0x7E51);

    uint256 internal constant T0 = 1_700_000_000;
    uint256 internal constant BUY = 1_000e18;
    uint96 internal constant STAKE_AMT = 1_000_000e18;
    uint96 internal constant VOTE_AMT = 50_000e18;
    bytes32 internal constant SALT = keccak256("lenspendingboundary");

    /// `endTime` must be a multiple of `DELTA = 86400` for `R = endTime + 168h` to sit on a period boundary.
    /// Taken as 19706 × 86400 = 1_702_598_400 (about 30 days after `T0`).
    uint40 internal constant END_ALIGNED = 1_702_598_400;

    /// This fixture has a single ballot, so the number classifiable at the boundary (`count`) is 1.
    uint256 internal constant EXP_PENDING_AT_BOUNDARY = 1;
    /// One second before the boundary the same ballot has not matured, so `count` must be 0 (guards against the
    /// degenerate "returns 1 at every instant").
    uint256 internal constant EXP_PENDING_ONE_SECOND_EARLY = 0;

    Lens internal one;
    uint40 internal START;
    uint256 internal midV;
    /// `R = E + 168h`, the instant to warp to
    uint256 internal R_AT;
    /// The ballot's period key, computed in the test as `per(t) = (t − u0)/delta`, not read from the contract.
    /// Deliberately not `voting.caseOf(mid).g`: that is `_keyOf(c.E)` itself, so using it as the expected value would
    /// only check the implementation against itself.
    uint256 internal G_KEY;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        one = new Lens(_lensArgs());

        fund(CREATOR);
        fund(BOB);
        fund(CAROL);

        // Stake early: the voting allowance uses the stake from 3 days before the commit
        // (WP Ch.5, "Voting Eligibility and Allowance")
        vm.prank(address(ecoFund)); // test funding: the Ecosystem Fund holds the only premint
        unrig.transfer(VOTER, 2_000_000e18);
        vm.prank(VOTER);
        unrig.approve(address(staking), type(uint256).max);
        vm.prank(VOTER);
        staking.stake(STAKE_AMT, 0);

        START = uint40(T0);
        midV = createMarket(CREATOR, 0, START, END_ALIGNED, 3);

        vm.warp(T0 + 1 hours);
        _feed();
        vm.prank(BOB);
        markets.buyIn(midV, 0, BUY, address(0), PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midV, 1, BUY, address(0), PayIn.STABLE);

        // Nobody reports ⇒ the market stays in RESOLVING and the commit window [E+120h, E+144h) opens on its own
        vm.warp(uint256(END_ALIGNED) + 121 hours);
        _feed();
        bytes32 h = keccak256(abi.encode(block.chainid, address(voting), midV, VOTER, uint8(0), SALT));
        vm.prank(VOTER);
        voting.commit(midV, h, VOTE_AMT, 0);

        vm.warp(uint256(END_ALIGNED) + 150 hours);
        _feed();
        vm.prank(VOTER);
        voting.reveal(midV, 0, SALT);

        // Computed in the test from `revealEndAt = E + 168h` and `per(t) = (t − u0)/delta`
        R_AT = uint256(END_ALIGNED) + 168 hours;
        G_KEY = (R_AT - U0) / DELTA;
        // `staking.classifyBallots` has not been called yet; the ballot is still unclassified
    }

    function _feed() internal {
        feed.setRound(uint80(block.timestamp), 3000e8, block.timestamp, block.timestamp, uint80(block.timestamp));
    }

    function _lensArgs() internal view returns (Lens.LensArgs memory) {
        return Lens.LensArgs({
            token: address(unrig),
            admin: address(admin),
            markets: address(markets),
            factory: address(factory),
            settlement: address(settlement),
            claims: address(settlement),
            outcome: address(outcome),
            voting: address(voting),
            staking: address(staking),
            stakeLedger: address(staking),
            oracle: address(oracle),
            converter: address(conv),
            umaAdapter0: address(uma),
            lensMarkets: address(0),
            lensStake: address(0),
            minterIndex: 0
        });
    }

    /// Precondition: R sits exactly on a period boundary (`bnd(g) == R`).
    /// Otherwise the tests below measure an ordinary mid-period instant, where `>` and `>=` behave the same.
    function test_premise_the_reveal_end_lands_exactly_on_a_period_boundary() public view {
        assertEq(Windows.bnd(G_KEY, U0), R_AT, "precondition: R = E + 168h equals bnd(g) exactly");
    }

    /// Precondition: VOTER has exactly one key (otherwise it is unclear what contributes to the count below).
    function test_premise_the_voter_has_exactly_one_key() public view {
        assertEq(staking.personalRaw(VOTER).keyTail, 1, "precondition: VOTER has exactly one key");
    }

    /// Precondition: that key is the g computed in the test.
    function test_premise_the_key_is_the_one_the_spec_computes() public view {
        assertEq(staking.keyAt(VOTER, 0).g, G_KEY, "precondition: key == per(E + 168h)");
    }

    /// Precondition: the key holds exactly one unclassified ballot.
    function test_premise_the_key_holds_one_unclassified_ballot() public view {
        assertEq(
            uint256(staking.keyAt(VOTER, 0).nBallots) - uint256(staking.keyAt(VOTER, 0).nDone),
            1,
            "precondition: the key holds exactly one unclassified ballot"
        );
    }

    /// Precondition: the key's earliest pending R is R_AT (the check's second branch, `minPendingR > nowTs`, is false
    /// at the boundary, so the first branch is the one tested).
    function test_premise_the_min_pending_R_is_the_boundary_itself() public view {
        assertEq(staking.keyAt(VOTER, 0).minPendingR, R_AT, "precondition: minPendingR == R_AT");
    }

    /// Precondition: nothing is classifiable one second before the boundary (so the 1 below is not "1 at every
    /// instant").
    function test_premise_nothing_is_classifiable_one_second_before_the_boundary() public {
        vm.warp(R_AT - 1);
        (uint256 count,) = one.classifyPending(VOTER, 0, type(uint256).max);
        assertEq(count, EXP_PENDING_ONE_SECOND_EARLY, "precondition: nothing classifiable one second early");
    }

    /// At the instant `bnd(g) == nowTs`, the ballot must be counted.
    /// Periods are closed on the left and the check is "`bnd(r.g) > nowTs` ⇒ skip"; with `>=` the whole key is skipped
    /// at the boundary and `count` drops to 0 → the value assertion fails.
    function test_the_key_is_scanned_at_its_own_period_boundary() public {
        vm.warp(R_AT);
        (uint256 count,) = one.classifyPending(VOTER, 0, type(uint256).max);
        assertEq(count, EXP_PENDING_AT_BOUNDARY, "the key must be scanned at bnd(g) == nowTs (closed on the left)");
    }

    /// The execution side flips at the same instant (one read, one write; not the same code compared with itself): the
    /// skip condition in `StakingPersonal._classifyMatured` is the same as the one in Lens, so after a real
    /// `classifyBallots`, `nDone` must advance by 1.
    function test_the_execution_side_classifies_the_same_ballot_at_that_instant() public {
        vm.warp(R_AT);
        staking.advance(type(uint32).max);
        staking.classifyBallots(VOTER, type(uint32).max);
        assertEq(
            staking.keyAt(VOTER, 0).nDone,
            EXP_PENDING_AT_BOUNDARY,
            "the execution side must classify this ballot at the same instant"
        );
    }

    /// Positive control: the preview drops to zero after classification (the 1 above is not a constant).
    function test_the_preview_drops_to_zero_once_it_is_classified() public {
        vm.warp(R_AT);
        staking.advance(type(uint32).max);
        staking.classifyBallots(VOTER, type(uint32).max);
        (uint256 count,) = one.classifyPending(VOTER, 0, type(uint256).max);
        assertEq(count, 0, "after classification the preview's pending count must be zero");
    }
}
