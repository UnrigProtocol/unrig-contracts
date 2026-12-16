// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Live} from "./Live.sol";
import {Lens} from "../../src/Lens.sol";
import {PayIn, ClaimItem, ItemKind} from "../../src/interfaces/UnrigTypes.sol";
import {PositionInfo} from "../../src/interfaces/LensTypes.sol";

/// Attaches the single-contract layout `src/Lens.sol` to the real 13-contract chain (`test/base/Live.sol`).
///
/// Why a separate base instead of adding to `LensLive`:
/// `LensLive` attaches the three split-layout Lens contracts, and `LensStake` cannot run on the single-contract
/// layout at all. It goes through `StakeRaw → IExtsload(fund).extsloadMany`, and `extsloadMany` / `settleAndRevert` /
/// `boostSnapshot` exist only in `src/split/StakeFund.sol`. Adding `extsloadMany` would not help either: `StakeRaw`'s
/// slot table is `StakeFund`'s layout, while slot 0 of the single-contract `Staking` is `StakingGlobal`'s `cut`, so
/// everything decodes to garbage. The single-contract `Lens.sol` uses `IStaking`'s named getters and four previews
/// that return through custom errors, all present in the single-contract layout; so the 14 staking queries can only
/// be tested through this Lens.
///
/// Constructor arguments follow the single-contract layout:
/// `claims == settlement`, `stakeLedger == staking`; `lensMarkets` / `lensStake` are passed as 0, which takes the
/// branch in the `Lens` constructor that puts all three names at one address, so in the manifest `lens`,
/// `lens.markets` and `lens.stake` all point to this Lens itself.
abstract contract LensOne is Live {
    Lens public one;

    address internal constant CREATOR = address(0xC0);
    address internal constant BOB = address(0xB0B);
    address internal constant CAROL = address(0xCA401);
    address internal constant PROMO = address(0x9201);

    address internal constant REPORTER = address(0x5EE0);

    uint256 internal constant T0 = 1_700_000_000;
    uint256 internal constant BUY = 1_000e18;
    uint40 internal START;
    uint40 internal END;
    /// A: settled (OPTION mode); B: ETH-denominated, never reported (RESOLVING);
    /// C: reported by a backup reporter, so it holds a real bond; D: has been through one UMA request
    uint256 internal midA;
    uint256 internal midB;
    uint256 internal midC;
    uint256 internal midD;
    uint32 internal pidP;

    function _lensArgs() internal view returns (Lens.LensArgs memory) {
        return Lens.LensArgs({
            token: address(unrig),
            admin: address(admin),
            markets: address(markets),
            factory: address(factory),
            settlement: address(settlement),
            claims: address(settlement), // single-contract layout: claims == settlement
            outcome: address(outcome),
            voting: address(voting),
            staking: address(staking),
            stakeLedger: address(staking), // single-contract layout: stakeLedger == staking
            oracle: address(oracle),
            converter: address(conv),
            umaAdapter0: address(uma),
            lensMarkets: address(0), // all three names at one address
            lensStake: address(0),
            minterIndex: 0
        });
    }

    /// 13 real contracts → single-contract Lens → some non-degenerate market state.
    ///
    /// Variety the fixture creates on purpose (without any one of them, some assertion degenerates to 0 == 0):
    /// a market in each settlement asset; one user with two keys on the same option (with and without a promoter);
    /// another user on another option; a registered promoter.
    function deployLensOne() internal {
        vmL.warp(T0); // Live computes U0 200 days back; without this warp it underflows
        deployLive();
        one = new Lens(_lensArgs());

        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(REPORTER);

        vmL.prank(PROMO);
        admin.registerPromoter();
        pidP = admin.promoterId(PROMO);

        // Stake early: the allowance is based on the staked balance 3 days before the commit (WP Ch.5, "Voting
        // Eligibility and Allowance"), and `stake` must be ≥ 10 × the intended vote. The fixture stakes before any
        // market is created.
        _fundUnrig(VOTER, 2_000_000e18);
        vmL.prank(VOTER);
        staking.stake(STAKE_AMT, 0);

        // Register a second minter early (REG_DELAY = 168 hours and 30 days pass below, so it takes effect), then
        // have it actually `reserve` some. Otherwise `heldOf(MARKETS) == totalHeld()` and a
        // `tokenInfo.heldByThisVersion` that reads the wrong source would go unnoticed
        vmL.prank(OWNER);
        unrig.registerMinter(SECOND_MINTER);

        START = uint40(block.timestamp);
        END = uint40(block.timestamp + 30 days);
        midA = createMarket(CREATOR, 0, START, END, 3);
        midB = createMarket(CREATOR, 1, START, END, 3);
        midC = createMarket(CREATOR, 0, START, END, 3);
        midD = createMarket(CREATOR, 0, START, END, 3);

        _placeBuyIns();
        _exitOnce();
        _settleA();
        _bondOnC();
        _umaOnD();
        _voteOnB();
        _injectDividends();

        // The second minter reserves some, so `totalHeld` and `heldOf(MARKETS)` differ
        vmL.prank(SECOND_MINTER);
        unrig.reserve(1_000e18);

        // Register one late: it does not take effect before the tests end, so `mintersPage`'s `effective` also
        // takes the value false (the early one is already in effect)
        vmL.prank(OWNER);
        unrig.registerMinter(THIRD_MINTER);

        _refreshFeed();
    }

    address internal constant SECOND_MINTER = address(0x111117);
    address internal constant VOTER = address(0x7E51);
    bytes32 internal constant SALT = keccak256("lensone");
    uint96 internal constant STAKE_AMT = 1_000_000e18;
    uint96 internal constant VOTE_AMT = 50_000e18;
    address internal constant THIRD_MINTER = address(0x111118);

    function _placeBuyIns() internal {
        vmL.warp(block.timestamp + 1 hours);
        _refreshFeed();
        vmL.prank(BOB);
        markets.buyIn(midA, 0, BUY, PROMO, PayIn.STABLE); // with a promoter
        vmL.prank(CAROL);
        markets.buyIn(midA, 1, BUY, address(0), PayIn.STABLE); // without
        vmL.prank(BOB);
        markets.buyIn(midA, 0, BUY / 2, address(0), PayIn.STABLE); // same user, same option, another key

        vmL.deal(BOB, 50 ether);
        vmL.prank(BOB);
        markets.buyIn{value: 2 ether}(midB, 0, 2 ether, address(0), PayIn.ETH);

        vmL.prank(BOB);
        markets.buyIn(midC, 0, BUY, PROMO, PayIn.STABLE);
        vmL.prank(CAROL);
        markets.buyIn(midC, 1, BUY, address(0), PayIn.STABLE);
        vmL.prank(BOB);
        markets.buyIn(midD, 0, BUY, address(0), PayIn.STABLE);
    }

    /// One exit: without it, `PositionInfo.D`, `weightView`'s `efroz` / `efrozP`, `promoterOption`'s `Er` / `Sr` and
    /// `penaltyPool` are all 0, and the assertions on them reduce to 0 == 0.
    function _exitOnce() internal {
        vmL.warp(block.timestamp + 2 hours);
        _refreshFeed();
        PositionInfo memory pos = markets.positionView(midA, CAROL, 1, 0);
        assertPos(pos.P > 0);
        vmL.prank(CAROL);
        markets.exit(midA, 1, 0, pos.P / 2, 0, outDirect());
    }

    /// A: the creator reports an option that has buy-ins during the exclusive period → LOCKED after 12 hours →
    /// one claim triggers settlement
    function _settleA() internal {
        vmL.warp(uint256(END) + 1 hours);
        _refreshFeed();

        // Wrap-up (permissionless, anyone may call it after endTime). Without it `m.dTotal` and `m.pprom` are both
        // 0, `weightView.promoNum` is always zero and `promoDen` holds only the exit's `efroz`, so every assertion
        // on the promoter numerator and denominator degenerates.
        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);

        vmL.prank(CREATOR);
        outcome.report(midA, 0, PayIn.STABLE);
        vmL.warp(uint256(END) + 14 hours);
        _refreshFeed();
        ClaimItem[] memory it = new ClaimItem[](1);
        it[0] = ClaimItem({kind: uint8(ItemKind.POSITION), mid: midA, a: 0, b: 0});
        vmL.prank(BOB);
        settlement.claim(it, outDirect());

        // The promoter claims once too (REFERRAL: a = option, b = 0). Without it the `referralClaimedOf` bitmap is
        // always 0, and a `promoterOptionsPage` that reads the wrong claimed bit would go unnoticed.
        ClaimItem[] memory ri = new ClaimItem[](1);
        ri[0] = ClaimItem({kind: uint8(ItemKind.REFERRAL), mid: midA, a: 0, b: 0});
        vmL.prank(PROMO);
        settlement.claim(ri, outDirect());
    }

    /// C: a backup reporter (not the creator, after the 12-hour exclusive period) reports. Only this posts a real
    /// bond, so `bondPage`'s `head.userBondTotal` and each entry's `userBondShares` are non-zero.
    function _bondOnC() internal {
        vmL.warp(uint256(END) + 20 hours);
        _refreshFeed();
        vmL.prank(REPORTER);
        outcome.report(midC, 1, PayIn.STABLE);
    }

    /// D: one UMA request (off ∈ [48h, 120h), the caller pays the 0.1 WETH bond). Without it every `umaRequests`
    /// entry has adapter / state / arrivalAt / assertionId all 0
    function _umaOnD() internal {
        vmL.warp(uint256(END) + 60 hours);
        _refreshFeed();
        vmL.deal(REPORTER, 10 ether);
        vmL.prank(REPORTER);
        outcome.initiateUma{value: MIN_BOND}(midD, 0);
    }

    /// `fund()` gives only stable / usdc / native ETH and no $UNRIG at all. Without this step all 14 staking
    /// queries degenerate.
    /// The only premint at deploy is the ecosystem fund's; test funds are transferred out as the fund address
    /// (bypassing the fund contract's release rules, only to provision tokens).
    function _fundUnrig(address who, uint256 amt) internal {
        vmL.prank(address(ecoFund));
        unrig.transfer(who, amt);
        vmL.prank(who);
        unrig.approve(address(staking), type(uint256).max);
    }

    /// Full voting flow: nobody ever reports on `midB`, so neither a local lock nor a UMA lock blocks it and the
    /// commit phase `[E+120h, E+144h)` opens on its own (`Windows.commitOpen`).
    /// Commit → reveal `[E+144h, E+168h)` → classify after `R = E+168h`.
    /// Without the whole flow, `keysOf` is empty, `ballotState` is all zero, `previewBoost` has no keys, and
    /// `previewUnstake`'s `lockedUpper` / `occupied` / `locked` are all 0 (the check becomes 0+0==0).
    function _voteOnB() internal {
        vmL.warp(uint256(END) + 121 hours);
        _refreshFeed();
        bytes32 h = keccak256(abi.encode(block.chainid, address(voting), midB, VOTER, uint8(0), SALT));
        vmL.prank(VOTER);
        voting.commit(midB, h, VOTE_AMT, 0);

        vmL.warp(uint256(END) + 145 hours);
        _refreshFeed();
        vmL.prank(VOTER);
        voting.reveal(midB, 0, SALT);

        vmL.warp(uint256(END) + 170 hours);
        _refreshFeed();
        staking.advance(type(uint32).max);
        staking.classifyBallots(VOTER, type(uint32).max);
    }

    /// One injection per asset. Without them all twelve `releaseState` fields are zero and both
    /// `previewClaimReward` amounts are always 0; one injection in each denomination keeps `a0` and `a1` distinct.
    function _injectDividends() internal {
        stable.mint(address(staking), 5_000e18);
        staking.inject(address(stable));

        vmL.deal(address(this), 3 ether);
        weth.deposit{value: 3 ether}();
        weth.transfer(address(staking), 3 ether);
        staking.inject(address(weth));

        // Let time pass so the accumulator actually moves (otherwise the pending amount stays 0)
        vmL.warp(block.timestamp + 3 days);
        _refreshFeed();
        staking.advance(type(uint32).max);
    }

    function assertPos(bool c) internal pure {
        if (!c) revert("LensOne: CAROL must hold a position in midA");
    }

    /// Needed after every warp: with a stale feed `ethUsdValue` returns 0 and everything on the ETH side degenerates
    function _refreshFeed() internal {
        feed.setRound(uint80(block.timestamp), 3000e8, block.timestamp, block.timestamp, uint80(block.timestamp));
    }
}
