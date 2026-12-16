// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {LensLive} from "../base/LensLive.sol";
import {LensCore} from "../../src/split/LensCore.sol";
import {PayIn, Entry, SettleRecord} from "../../src/interfaces/UnrigTypes.sol";
import {
    NAME_TOKEN,
    NAME_ADMIN,
    NAME_MARKETS,
    NAME_FACTORY,
    NAME_SETTLEMENT,
    NAME_CLAIMS,
    NAME_OUTCOME,
    NAME_VOTING,
    NAME_STAKING,
    NAME_STAKE_LEDGER,
    NAME_ORACLE,
    NAME_CONVERTER,
    NAME_UMA_ADAPTER0,
    NAME_LENS,
    NAME_LENS_MARKETS,
    NAME_LENS_STAKE,
    NAME_EARLY_REWARDS,
    NAME_ECOSYSTEM_FUND
} from "../../src/interfaces/UnrigTypes.sol";
import {
    AdminInfo,
    TokenInfo,
    MinterInfo,
    MarketStatus,
    PhaseInfo,
    LocalInfo,
    UmaRequestInfo
} from "../../src/interfaces/LensTypes.sol";

/// Deployment proxy for `new LensCore(...)`.
/// `vm.expectRevert` cannot catch a contract creation (the cheatcode only applies to the next CALL, and CREATE does not
/// go through that boundary), and `try new X(...)` does not work either (Foundry's dynamic linking rewrites `new` in
/// tests into a `vm.deployCode` cheatcode call).
/// The only reliable approach: put `new` in an external function of a proxy and have the test call
/// `try dep.deploy(...) catch (bytes memory err)`.
contract CoreDeployer {
    function deploy(LensCore.CoreArgs memory a) external returns (LensCore) {
        return new LensCore(a);
    }
}

/// The 12 queries of `LensCore` (manifest name `lens`).
///
/// Why these are high-risk and not "just views": Lens readings are tied to Markets / Outcome / Settlement, and
/// wherever Lens does not call a combined view it rearranges the fields itself. A field copied to the wrong place, a
/// dropped `+1`, a paging upper bound written another way: each shows up as a whole batch of queries silently returning
/// wrong data. Not a wei is lost on chain, but the frontend is entirely wrong.
///
/// This file pins three things:
///   (1) Constructor cross-checks: wrong wiring must revert at deployment;
///   (2) Field-by-field copying: expected values always come from the tested contract's own authoritative reading
///       (`Token.minterStatus` / `Admin.newMarketsStopped` / `Outcome.phase` / `Settlement.record`),
///       never from Lens's own output;
///   (3) No revert for any input in any switch state, and the three paging bounds.
contract LensCoreTest is TestBase, LensLive {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant PROMO = address(0x9201);
    address constant M2 = address(0x111112); // second minter, only so that minterAt(1) is nonzero

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;

    uint40 START;
    uint40 END;
    uint256 midA; // 3 options, two of them bought into
    uint256 midB; // 3 options, only option 0 bought into

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLensOnLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);

        vm.prank(PROMO);
        admin.registerPromoter();

        // Fixture non-degeneracy: with a single minter, `minterAt(MINTER_INDEX + 1)` is always all zeros, so assertions
        // on `nextEffectiveAt` reduce to `0 == 0` and would still pass with the "+1" removed.
        vm.prank(OWNER);
        unrig.registerMinter(M2);

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        midA = createMarket(CREATOR, 0, START, END, 3);
        midB = createMarket(CREATOR, 1, START, END, 3);

        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(midA, 0, BUY, PROMO, PayIn.STABLE);
        vm.prank(CAROL);
        markets.buyIn(midA, 1, BUY, address(0), PayIn.STABLE);
        vm.prank(BOB);
        markets.buyIn{value: 1 ether}(midB, 0, 1 ether, address(0), PayIn.ETH);
    }

    // ===== (1) Constructor cross-checks =====

    /// Each of the three Lens constructors reads its neighbors' getters once; any mismatch must revert at deployment.
    /// Goes through the deployment proxy, and a counter at the end asserts that every check actually ran: a check that
    /// does not run is a missing gate, and when it is skipped the `try` branch stays silent.
    function test_lensCore_constructor_checks_markets_admin() public {
        CoreDeployer dep = new CoreDeployer();
        uint256 hits;

        // Positive control: correct wiring deploys (otherwise a revert below could have another cause)
        LensCore good = dep.deploy(_args(address(admin)));
        assertEq(good.ADMIN(), address(admin), "positive control: correct wiring deploys");
        assertEq(good.MARKETS(), address(markets), "positive control: MARKETS is set too");

        // ADMIN set to another address: `IMarkets(markets).ADMIN() != admin` → constructor reverts
        try dep.deploy(_args(address(0xBAD))) returns (LensCore) {
            revert("deployed despite wrong ADMIN");
        } catch (bytes memory err) {
            assertEq(err.length, 0, "the constructor guard is a bare revert(), so revert data is empty");
            ++hits;
        }
        // Same for the zero address
        try dep.deploy(_args(address(0))) returns (LensCore) {
            revert("deployed despite zero-address ADMIN");
        } catch (bytes memory err) {
            assertEq(err.length, 0, "empty revert data here too");
            ++hits;
        }
        assertEq(hits, 2, "both checks actually ran (counted, not assumed)");
    }

    function _args(address adminAddr) internal view returns (LensCore.CoreArgs memory a) {
        a.token = address(unrig);
        a.admin = adminAddr;
        a.markets = address(markets);
        a.factory = address(factory);
        a.settlement = address(settlement);
        a.claims = address(settlement);
        a.outcome = address(outcome);
        a.voting = address(voting);
        a.staking = address(staking);
        a.stakeLedger = address(staking);
        a.oracle = address(oracle);
        a.converter = address(conv);
        a.umaAdapter0 = address(uma);
        a.lensMarkets = address(lensMkt);
        a.lensStake = address(lensStk);
        a.minterIndex = 0;
    }

    // ===== (2) manifest =====

    /// `manifest()` is all the wiring the frontend can get from the one address it registers per version.
    /// One wrong entry in the name table and the frontend sends its calls to a different contract.
    /// Pinned entry by entry: name == the `UnrigTypes.sol` constant, address == that contract, names pairwise distinct,
    /// every address has code, `lens == address(this)`; unsplit, `claims == settlement` and `stakeLedger == staking`.
    function test_lensCore_manifest_is_the_name_table() public view {
        (uint32 mi, Entry[] memory es) = lensCore.manifest();
        assertEq(
            uint256(es.length),
            18,
            "18 entries: the first 16 unchanged, earlyRewards and ecosystemFund appended at the end"
        );
        assertEq(uint256(mi), 0, "minterIndex passed through (in Live, this version's Markets is the genesis minter)");

        // Names entry by entry: swapping any two (even of the same type) fails
        assertEq(es[0].name, NAME_TOKEN, "name0");
        assertEq(es[1].name, NAME_ADMIN, "name1");
        assertEq(es[2].name, NAME_MARKETS, "name2");
        assertEq(es[3].name, NAME_FACTORY, "name3");
        assertEq(es[4].name, NAME_SETTLEMENT, "name4");
        assertEq(es[5].name, NAME_CLAIMS, "name5");
        assertEq(es[6].name, NAME_OUTCOME, "name6");
        assertEq(es[7].name, NAME_VOTING, "name7");
        assertEq(es[8].name, NAME_STAKING, "name8");
        assertEq(es[9].name, NAME_STAKE_LEDGER, "name9");
        assertEq(es[10].name, NAME_ORACLE, "name10");
        assertEq(es[11].name, NAME_CONVERTER, "name11");
        assertEq(es[12].name, NAME_UMA_ADAPTER0, "name12");
        assertEq(es[13].name, NAME_LENS, "name13");
        assertEq(es[14].name, NAME_LENS_MARKETS, "name14");
        assertEq(es[15].name, NAME_LENS_STAKE, "name15");
        assertEq(es[16].name, NAME_EARLY_REWARDS, "name16");
        assertEq(es[17].name, NAME_ECOSYSTEM_FUND, "name17");
        assertEq(es[16].name, bytes32("earlyRewards"), "literal anchor");
        assertEq(es[17].name, bytes32("ecosystemFund"), "literal anchor");
        assertEq(es[7].name, bytes32("voting"), "literal anchor: voting");

        // Addresses entry by entry
        assertEq(es[0].a, address(unrig), "addr token");
        assertEq(es[1].a, address(admin), "addr admin");
        assertEq(es[2].a, address(markets), "addr markets");
        assertEq(es[3].a, address(factory), "addr factory");
        assertEq(es[4].a, address(settlement), "addr settlement");
        assertEq(es[5].a, address(settlement), "unsplit: claims == settlement");
        assertEq(es[6].a, address(outcome), "addr outcome");
        assertEq(es[7].a, address(voting), "addr voting");
        assertEq(es[8].a, address(staking), "addr staking");
        assertEq(es[9].a, address(staking), "unsplit: stakeLedger == staking");
        assertEq(es[10].a, address(oracle), "addr oracle");
        assertEq(es[11].a, address(conv), "addr converter");
        assertEq(es[12].a, address(uma), "addr umaAdapter0");
        assertEq(es[13].a, address(lensCore), "@lens is this contract (not a constructor argument)");
        assertEq(es[14].a, address(lensMkt), "addr lens.markets");
        assertEq(es[15].a, address(lensStk), "addr lens.stake");
        assertEq(es[16].a, address(earlyR), "addr earlyRewards");
        assertEq(es[17].a, address(ecoFund), "addr ecosystemFund");

        // Names pairwise distinct, and every address has code
        for (uint256 i = 0; i < es.length; ++i) {
            assertTrue(es[i].a.code.length > 0, "every address really has code");
            for (uint256 j = i + 1; j < es.length; ++j) {
                assertTrue(es[i].name != es[j].name, "the 18 names are pairwise distinct");
            }
        }
    }

    // ===== (3) versionStatus =====

    /// Each of the four return values is compared with the authoritative reading: the first three from Token, the last
    /// from Admin. Pins the +1 in `minterAt(MINTER_INDEX + 1)` in particular: it feeds the "when can the next version
    /// mint" banner.
    function test_lensCore_versionStatus_fields_match_token_and_admin() public view {
        (,, uint40 wantEff, bool wantEffective,) = unrig.minterStatus(address(markets));
        (address m0, uint40 e0) = unrig.minterAt(0);
        (address m1, uint40 e1) = unrig.minterAt(1);

        // Precondition: the two minter records really differ, otherwise a missing `+1` would not show
        assertEq(m0, address(markets), "precondition: index 0 is this version's Markets");
        assertEq(m1, M2, "precondition: index 1 is the second minter just registered");
        assertTrue(e1 != 0, "precondition: effectiveAt of index 1 is nonzero (otherwise the check is 0 == 0)");
        assertTrue(e1 != e0, "precondition: the two effectiveAt values differ (so dropping the +1 fails)");

        VS memory v = _vs();
        assertEq(uint256(v.effectiveAt), uint256(wantEff), "effectiveAt = minterStatus(@markets)");
        assertTrue(v.effective == wantEffective, "effective = minterEffective(effectiveAt)");
        assertEq(uint256(v.nextEffectiveAt), uint256(e1), "nextEffectiveAt = minterAt(MINTER_INDEX + 1)");
        assertTrue(v.effective, "this version is effective (the genesis minter is effective immediately)");

        _assertClockHalf(v);
    }

    /// The last field must follow `Admin.newMarketsStopped()` in every switch state.
    /// Lens blocks no query and does not change how anything is reported.
    function test_lensCore_versionStatus_tracks_every_switch_state() public {
        _assertClockHalf(_vs()); // normal

        vm.prank(OWNER);
        admin.setNewMarketsStopped(true);
        VS memory p = _vs();
        assertTrue(p.newMarketsStopped, "new markets stopped");
        _assertClockHalf(p);
    }

    struct VS {
        uint40 effectiveAt;
        bool effective;
        uint40 nextEffectiveAt;
        bool newMarketsStopped;
    }

    /// Reads the 4-tuple back word by word.
    /// Pins the return data at exactly 128 bytes first: reading by word only looks at the first four words, so without
    /// the length check an implementation that returns extra words would still read fine.
    function _vs() internal view returns (VS memory v) {
        (bool okc, bytes memory ret) = address(lensCore).staticcall(abi.encodeWithSignature("versionStatus()"));
        assertTrue(okc, "versionStatus reverted");
        assertEq(ret.length, 4 * 32, "versionStatus returns exactly four words (128 bytes)");
        uint256[4] memory w;
        for (uint256 t = 0; t < 4; ++t) {
            assembly {
                mstore(add(w, mul(t, 0x20)), mload(add(add(ret, 0x20), mul(t, 0x20))))
            }
        }
        v.effectiveAt = uint40(w[0]);
        v.effective = w[1] != 0;
        v.nextEffectiveAt = uint40(w[2]);
        v.newMarketsStopped = w[3] != 0;
    }

    /// Compares the last field with `Admin.newMarketsStopped()`: reading the wrong word fails here.
    function _assertClockHalf(VS memory v) internal view {
        assertTrue(v.newMarketsStopped == admin.newMarketsStopped(), "newMarketsStopped");
    }

    // ===== (4) marketStatusPage: the +1 in the upper bound =====

    /// `total = marketCount() + 1`, `from = max(fromMid, 1)`.
    /// `mid` starts at 1 and `marketCount()` is the last valid id, while `end` is exclusive, so the upper bound needs
    /// the `+1`. Without it the last market never makes the list: the frontend's market list misses its last entry, the
    /// one just created, which is easily mistaken for a failed market creation.
    function test_lensCore_marketStatusPage_includes_the_last_market() public view {
        assertEq(markets.marketCount(), 2, "precondition: two markets in total (otherwise a missing +1 is invisible)");

        (MarketStatus[] memory items, uint256 next) = lensCore.marketStatusPage(0, 100);
        assertEq(items.length, 2, "both markets listed (only 1 without the +1)");
        assertEq(items[0].mid, 1, "fromMid = 0 is clamped to 1 (mid starts at 1)");
        assertEq(items[1].mid, 2, "the last market is listed too");
        assertEq(next, 0, "reached the end");
    }

    /// All 14 fields compared one by one with the authoritative readings: `Markets.marketView` /
    /// `Outcome.resolution` / `Outcome.phase` / `Settlement.record`.
    function test_lensCore_marketStatusPage_fields_are_carried_one_by_one() public {
        // Move to locked and settled, so status / result / settledMode are all nonzero and a misplaced field shows up
        _resolveTo(midA, 1);
        _settleA();

        (MarketStatus[] memory items,) = lensCore.marketStatusPage(1, 1);
        MarketStatus memory s = items[0];

        assertEq(s.mid, 1, "mid");
        assertEq(s.creator, markets.marketView(1).creator, "creator");
        assertEq(s.asset, markets.marketView(1).asset, "asset");
        assertEq(uint256(s.n), uint256(markets.marketView(1).n), "n");
        assertEq(uint256(s.startTime), uint256(markets.marketView(1).startTime), "startTime");
        assertEq(uint256(s.endTime), uint256(markets.marketView(1).endTime), "endTime");
        assertEq(uint256(s.createdAt), uint256(markets.marketView(1).createdAt), "createdAt");

        (uint8 st, uint8 res, uint8 src, uint40 lockAt) = outcome.resolution(1);
        assertEq(uint256(s.status), uint256(st), "status");
        assertEq(uint256(s.result), uint256(res), "result");
        assertEq(uint256(s.source), uint256(src), "source");
        assertEq(uint256(s.lockAt), uint256(lockAt), "lockAt");
        assertTrue(st != 0 && res != 0, "precondition: status / result both nonzero, so a misplaced field shows up");

        (uint8 ph,, uint40 nextAt,,,,,) = outcome.phase(1);
        assertEq(uint256(s.phase), uint256(ph), "phase");
        assertEq(uint256(s.nextBoundaryAt), uint256(nextAt), "nextBoundaryAt");

        (SettleRecord memory r, bool settled,) = settlement.record(1);
        assertTrue(settled, "precondition: really settled");
        assertEq(uint256(s.settledMode), uint256(r.mode), "settledMode = settled ? r.mode : 0");
        assertTrue(r.mode != 0, "precondition: mode nonzero (otherwise the `settled ? r.mode : 0` check is vacuous)");
    }

    /// An unsettled market must have `settledMode` 0 (the other half of the ternary)
    function test_lensCore_marketStatusPage_settledMode_is_zero_before_settlement() public view {
        (MarketStatus[] memory items,) = lensCore.marketStatusPage(2, 1);
        assertEq(uint256(items[0].settledMode), 0, "0 when not settled");
        (, bool settled,) = settlement.record(2);
        assertFalse(settled, "precondition: really not settled yet");
    }

    // ===== (5) Paging: three bounds =====

    /// `count == 0` → empty array, `next == from` (not 0, and no silent truncation);
    /// `count == type(uint256).max` → everything in one call, `next == 0`, and no overflow;
    /// `from` out of range → empty array, `next == 0`.
    ///
    /// The second case catches a defect in `_bounds`: an implementation written as `min(from + count, total)` overflows
    /// on `from + count` and panics, so the whole query reverts, while queries must never revert.
    function test_lensCore_paging_three_bounds() public view {
        // -- marketStatusPage (from starts at 1)
        (MarketStatus[] memory a, uint256 na) = lensCore.marketStatusPage(1, 0);
        assertEq(a.length, 0, "count == 0 gives an empty array");
        assertEq(na, 1, "count == 0: next == from");

        (MarketStatus[] memory b, uint256 nb) = lensCore.marketStatusPage(1, type(uint256).max);
        assertEq(b.length, 2, "count at max returns everything in one call");
        assertEq(nb, 0, "at the end, next == 0");

        (MarketStatus[] memory c, uint256 nc) = lensCore.marketStatusPage(99, 10);
        assertEq(c.length, 0, "from out of range gives an empty array");
        assertEq(nc, 0, "from out of range: next == 0");

        // -- mintersPage
        (MinterInfo[] memory d, uint256 nd) = lensCore.mintersPage(0, 0);
        assertEq(d.length, 0, "minters count==0");
        assertEq(nd, 0, "count == 0: next == from == 0");
        (MinterInfo[] memory e, uint256 ne) = lensCore.mintersPage(0, type(uint256).max);
        assertEq(e.length, unrig.minterCount(), "everything in one call");
        assertEq(ne, 0, "minters next");
        (MinterInfo[] memory f, uint256 nf) = lensCore.mintersPage(99, 5);
        assertEq(f.length, 0, "minters oob");
        assertEq(nf, 0, "minters oob next");

        // -- umaRequests (total = n + 1, including the Void index n)
        (UmaRequestInfo[] memory g, uint256 ng) = lensCore.umaRequests(midA, 0, type(uint256).max);
        assertEq(g.length, uint256(markets.marketView(midA).n) + 1, unicode"options 0..n−1 plus Void");
        assertEq(ng, 0, "uma next");
        (UmaRequestInfo[] memory h, uint256 nh) = lensCore.umaRequests(midA, 2, 0);
        assertEq(h.length, 0, "uma count==0");
        assertEq(nh, 2, "count == 0: next == from == 2");
    }

    /// Paging one item at a time and concatenating == fetching everything at once, and `next == 0` exactly when past
    /// the last item.
    function test_lensCore_paging_page_by_one_equals_one_shot() public view {
        (MarketStatus[] memory all,) = lensCore.marketStatusPage(1, type(uint256).max);
        uint256 cursor = 1;
        uint256 seen;
        while (true) {
            (MarketStatus[] memory pg, uint256 nx) = lensCore.marketStatusPage(cursor, 1);
            assertEq(pg.length, 1, "every page really has one item");
            assertEq(pg[0].mid, all[seen].mid, "pages concatenated match the one-shot result in order and value");
            ++seen;
            if (nx == 0) break;
            cursor = nx;
        }
        assertEq(seen, all.length, "not one more, not one less");
        assertTrue(all.length > 1, "precondition: more than one page, otherwise paging proves nothing");
    }

    // ===== (6) umaRequests: empty return when creator == 0 =====

    /// Nonexistent market: `brief` gives `creator == 0` → empty array, `next == 0`.
    /// Removing this gate fails the test: without it `total = n + 1 = 1`, so one all-zero UMA request comes back and
    /// the frontend shows "this market does not exist" as "option 0 has a UMA request that was never made".
    function test_lensCore_umaRequests_empty_for_missing_market() public view {
        (address creator,,,) = markets.brief(999);
        assertEq(creator, address(0), "precondition: market 999 really does not exist");

        (UmaRequestInfo[] memory items, uint256 next) = lensCore.umaRequests(999, 0, 10);
        assertEq(items.length, 0, "nonexistent market gives an empty array (length 1 without the gate)");
        assertEq(next, 0, "next");

        // Positive control: an existing market still gets the full list
        (UmaRequestInfo[] memory ok,) = lensCore.umaRequests(midA, 0, 10);
        assertEq(ok.length, uint256(markets.marketView(midA).n) + 1, "positive control: existing market gives n + 1");
        assertEq(uint256(ok[0].option), 0, "indices line up one by one");
        assertEq(uint256(ok[3].option), 3, "the last item is the Void index n");
    }

    // ===== (7) phase: field-by-field copy =====

    /// Every `PhaseInfo` field comes from the 8-tuple of `Outcome.phase`.
    /// The tuple order is (ph, E, nextAt, option, hasReport, contested, creatorReported, deadlineAt),
    /// while the struct order is (phase, nextBoundaryAt, contested, hasReport, creatorReported,
    /// reportedOption, deadlineAt, E): reordered, so a field copied to the wrong place fails here.
    function test_lensCore_phase_fields_are_carried_one_by_one() public {
        // Build the state "local report filed, for option 1, still inside the verification window": then the two
        // uint8s ph / reportedOption differ, and the three uint40s E / nextBoundaryAt / deadlineAt are distinct
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(midA, 1, PayIn.STABLE);

        (uint8 ph, uint40 e, uint40 nextAt, uint8 option, bool hasReport, bool contested, bool cr, uint40 dl) =
            outcome.phase(midA);
        PhaseInfo memory p = lensCore.phase(midA);

        assertEq(uint256(p.phase), uint256(ph), "phase");
        assertEq(uint256(p.nextBoundaryAt), uint256(nextAt), "nextBoundaryAt");
        assertTrue(p.contested == contested, "contested");
        assertTrue(p.hasReport == hasReport, "hasReport");
        assertTrue(p.creatorReported == cr, "creatorReported");
        assertEq(uint256(p.reportedOption), uint256(option), "reportedOption");
        assertEq(uint256(p.deadlineAt), uint256(dl), "deadlineAt");
        assertEq(uint256(p.E), uint256(e), "E");

        // Precondition: these values are distinct, so a swap shows up
        assertTrue(hasReport, "precondition: a report really exists");
        assertTrue(option == 1 && ph != 1, "precondition: ph and reportedOption differ");
        assertTrue(e != 0 && dl != 0 && e != dl, "precondition: E and deadlineAt are both nonzero and differ");
    }

    /// When `nextAt == 0`, `nextBoundaryAt` stays 0
    function test_lensCore_phase_next_boundary_is_zero_when_none() public view {
        (,, uint40 nextAt,,,,,) = outcome.phase(midA);
        assertEq(uint256(nextAt), 0, "precondition: the market has not expired, so there is no next fixed boundary");
        assertEq(uint256(lensCore.phase(midA).nextBoundaryAt), 0, "no boundary");
    }

    // ===== (8) Forwarding: adminInfo / tokenInfo / the rest =====

    function test_lensCore_adminInfo_matches_admin() public view {
        AdminInfo memory i = lensCore.adminInfo();
        assertEq(i.owner, admin.owner(), "owner");
        assertEq(i.treasury, admin.treasury(), "treasury");
        assertEq(i.team, admin.team(), "team");
        assertEq(i.umaAdapter, admin.umaAdapter(), "this version's adapter, immutable");

        // Precondition: the four address fields are pairwise distinct, so a swapped field shows up.
        address[4] memory addrs = [i.owner, i.treasury, i.team, i.umaAdapter];
        for (uint256 x = 0; x < addrs.length; ++x) {
            assertTrue(addrs[x] != address(0), "precondition: all four addresses nonzero");
            for (uint256 y = x + 1; y < addrs.length; ++y) {
                assertTrue(addrs[x] != addrs[y], "precondition: the four addresses are pairwise distinct");
            }
        }
        assertTrue(i.umaAdapter == address(uma), "the current adapter is the real UmaAdapter");
    }

    /// `heldByThisVersion` must be `heldOf(MARKETS)`, not `totalHeld()`. The two are equal while only one minter holds
    /// tokens, so the second minter first reserves an amount too, to separate them.
    function test_lensCore_tokenInfo_matches_token() public {
        vm.warp(block.timestamp + unrig.REG_DELAY() + 1);
        vm.prank(M2);
        unrig.reserve(5_000e18);
        assertTrue(unrig.heldOf(M2) > 0, "precondition: the second minter holds tokens too");
        assertTrue(unrig.totalHeld() != unrig.heldOf(address(markets)), "precondition: total held != this version's");

        TokenInfo memory t = lensCore.tokenInfo();
        assertEq(t.totalSupply, unrig.totalSupply(), "totalSupply");
        assertEq(t.minted, unrig.minted(), "minted");
        assertEq(t.totalHeld, unrig.totalHeld(), "totalHeld");
        assertEq(t.available, unrig.available(), "available");
        assertEq(t.minterCount, unrig.minterCount(), "minterCount");
        assertEq(t.heldByThisVersion, unrig.heldOf(address(markets)), "heldByThisVersion = heldOf(@markets)");
        assertEq(t.regDelay, unrig.REG_DELAY(), "regDelay");
        assertTrue(t.heldByThisVersion > 0, "precondition: this version really holds (else the check above is 0 == 0)");
    }

    function test_lensCore_mintersPage_fields() public view {
        (MinterInfo[] memory items,) = lensCore.mintersPage(0, 10);
        assertEq(items.length, 2, "two minters");
        for (uint256 i = 0; i < items.length; ++i) {
            (address m, uint40 e) = unrig.minterAt(i);
            assertEq(items[i].index, i, "index");
            assertEq(items[i].minter, m, "minter");
            assertEq(uint256(items[i].effectiveAt), uint256(e), "effectiveAt");
            assertEq(items[i].held, unrig.heldOf(m), "held");
        }
        assertTrue(items[0].effective, "index 0 (genesis) is effective");
        assertFalse(
            items[1].effective, "index 1 still within the 168-hour registration delay: the two effective values differ"
        );
        assertTrue(items[0].held > 0, "precondition: index 0 really holds tokens (otherwise the held check is 0 == 0)");
    }

    /// The `fallbackStatus` / `clockLog` views do not exist in the `LensCore` build.
    /// The check is "reverts with empty returndata": `LensCore` has no fallback, so an unknown selector reverts empty.
    /// `assertFalse(ok)` alone would not catch an implementation that still has the function and reverts inside it.
    function test_lensCore_pause_views_are_gone() public {
        string[2] memory sigs = ["fallbackStatus()", "clockLog(uint256,uint256)"];
        for (uint256 i = 0; i < sigs.length; ++i) {
            (bool ok, bytes memory ret) =
                address(lensCore).call(abi.encodeWithSelector(bytes4(keccak256(bytes(sigs[i])))));
            assertFalse(ok, string.concat(sigs[i], " unexpectedly succeeded"));
            assertEq(ret.length, 0, string.concat(sigs[i], " reverted with data: the function still exists"));
        }
        // Positive control: a view that still exists is callable (otherwise the two checks above only show that every
        // call reverts empty)
        (bool ok2,) = address(lensCore).staticcall(abi.encodeWithSignature("versionStatus()"));
        assertTrue(ok2, "positive control: versionStatus is still callable");
    }

    function test_lensCore_simple_forwards() public view {
        assertEq(uint256(lensCore.promoterId(PROMO)), uint256(admin.promoterId(PROMO)), "promoterId");
        assertTrue(lensCore.promoterId(PROMO) != 0, "precondition: the promoter is registered (otherwise 0 == 0)");

        (uint8 s1, uint8 r3, uint8 sr1, uint40 l1) = lensCore.resolution(midA);
        (uint8 s2, uint8 r4, uint8 sr2, uint40 l2) = outcome.resolution(midA);
        assertEq(uint256(s1), uint256(s2), "res status");
        assertEq(uint256(r3), uint256(r4), "res result");
        assertEq(uint256(sr1), uint256(sr2), "res source");
        assertEq(uint256(l1), uint256(l2), "res lockAt");

        assertEq(
            keccak256(lensCore.protocolClause()), keccak256(outcome.PROTOCOL_CLAUSE()), "protocol clause byte-identical"
        );
        assertTrue(lensCore.protocolClause().length > 0, "precondition: the clause is not empty");

        LocalInfo memory a = lensCore.localReport(midA);
        LocalInfo memory b = outcome.localView(midA);
        assertEq(a.reporter, b.reporter, "localReport.reporter");
        assertEq(uint256(a.option), uint256(b.option), "localReport.option");
        assertEq(uint256(a.deadlineAt), uint256(b.deadlineAt), "localReport.deadlineAt");
    }

    // ===== (9) No revert for any input in any switch state =====

    /// The 12 LensCore queries × every switch state × a set of awkward arguments (nonexistent mid, out-of-range index,
    /// zero address, `count = type(uint256).max`) never revert.
    ///
    /// Not a filler "assert no revert": the tests above already check values field by field; this one covers the
    /// separate property "callable in any state", and rewriting the paging bound as `min(from + count, total)` breaks
    /// the whole batch at once.
    function test_lensCore_never_reverts_in_any_switch_state() public {
        uint256 hits;
        hits += _sweepCore(); // (1) normal

        vm.prank(OWNER);
        admin.setNewMarketsStopped(true);
        hits += _sweepCore(); // (2) new markets stopped

        assertEq(hits, 2 * 12 * 3, unicode"every call actually ran: 12 queries × 3 argument sets × 2 switch states");
    }

    /// Runs the 12 queries with each argument set; returns how many ran
    function _sweepCore() internal returns (uint256 n) {
        n += _sweepCoreWith(midA, 0, 10, PROMO); // normal
        n += _sweepCoreWith(999, 0, type(uint256).max, address(0)); // nonexistent mid + max count + zero address
        n += _sweepCoreWith(type(uint256).max, type(uint256).max, 7, address(0xDEAD)); // max mid + max from
    }

    function _sweepCoreWith(uint256 mid, uint256 from, uint256 count, address who) internal returns (uint256) {
        address t = address(lensCore);
        _ok(t, abi.encodeWithSignature("manifest()"), "manifest");
        _ok(t, abi.encodeWithSignature("versionStatus()"), "versionStatus");
        _ok(t, abi.encodeWithSignature("adminInfo()"), "adminInfo");
        _ok(t, abi.encodeWithSignature("tokenInfo()"), "tokenInfo");
        _ok(t, abi.encodeWithSignature("mintersPage(uint256,uint256)", from, count), "mintersPage");
        _ok(t, abi.encodeWithSignature("promoterId(address)", who), "promoterId");
        _ok(t, abi.encodeWithSignature("marketStatusPage(uint256,uint256)", from, count), "marketStatusPage");
        _ok(t, abi.encodeWithSignature("resolution(uint256)", mid), "resolution");
        _ok(t, abi.encodeWithSignature("phase(uint256)", mid), "phase");
        _ok(t, abi.encodeWithSignature("localReport(uint256)", mid), "localReport");
        _ok(t, abi.encodeWithSignature("umaRequests(uint256,uint256,uint256)", mid, from, count), "umaRequests");
        _ok(t, abi.encodeWithSignature("protocolClause()"), "protocolClause");
        return 12;
    }

    function _ok(address t, bytes memory data, string memory why) internal {
        (bool okc,) = t.call(data);
        if (!okc) revert(string.concat("Lens query reverted: ", why));
    }

    // ----- Fixture helpers -----

    /// Moves to LOCKED: expiry → creator's local report within the 12-hour exclusive period → no challenge, and the
    /// verification window has passed
    function _resolveTo(uint256 mid, uint8 option) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, option, PayIn.STABLE);
        vm.warp(uint256(END) + 1 hours + 12 hours + 1);
    }

    function _settleA() internal {
        settlement.settle(midA);
    }
}
