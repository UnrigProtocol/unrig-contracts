// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {LensLive} from "../base/LensLive.sol";
import {LensMarkets} from "../../src/split/LensMarkets.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemKind,
    ItemResult,
    Receipt,
    PreviewBlock,
    Status,
    Mode
} from "../../src/interfaces/UnrigTypes.sol";
import {
    MarketInfo,
    OptionInfo,
    PositionInfo,
    PositionKey,
    PromoterOptionInfo,
    BondHead,
    BondOptionInfo,
    SettlementRecordInfo,
    OracleInfo,
    UsdcRails,
    Entitlement,
    ReferralItem
} from "../../src/interfaces/LensTypes.sol";

/// Deployer stand-in for testing the constructor guards: `vm.expectRevert` cannot catch a failing CREATE,
/// and neither can `try new X(...)` (Foundry's dynamic linking rewrites `new` in tests into a `vm.deployCode`
/// cheatcode call).
contract MktLensDeployer {
    function deploy(address a, address m, address s, address c, address o, address cv, address or_)
        external
        returns (LensMarkets)
    {
        return new LensMarkets(a, m, s, c, o, cv, or_);
    }
}

/// CLAIMS stand-in that knows only MARKETS and reports every claimed bit as set.
/// It passes the constructor's cross-reference check, while its claimed bits are the opposite of the real
/// Settlement's, so the test can tell which side Lens actually reads.
contract ClaimsSideStub {
    address public immutable MARKETS;

    constructor(address m) {
        MARKETS = m;
    }

    function positionClaimedOf(uint256, address, uint32) external pure returns (bool) {
        return true;
    }

    function referralClaimedOf(uint256, uint32) external pure returns (uint256) {
        return type(uint256).max;
    }
}

/// `LensMarkets`: eighteen queries.
///
/// Why this is more than "just queries":
///   (1) This layer is the frontend's only data source. If it is wrong, no funds are lost on-chain, but every
///       number users see is wrong, including "how much can this position claim" and "has this promoter share
///       been claimed". Users act on those numbers, so the losses are real.
///   (2) `claimed` returned by `Markets.positionView` / `promoterOption` is always false (the `rsv0` bits are
///       reserved); the claimed bits live on the Settlement side. Lens must therefore staticcall Settlement
///       after forwarding to fill in that bit. If it does not, a claimed position always shows as unclaimed,
///       and the frontend keeps prompting the user to claim again, wasting gas each time.
///   (3) The three paged queries do not share one total: `optionsPage` uses `n`, while `promoterOptionsPage`
///       and `bondPage` use `n + 1`. The extra index n is Void, the system-level final option the protocol
///       adds on top of all preset options (WP Ch.8); Void also has its own side in the bond pool
///       (WP Ch.8, "Economic Consequences of Void"). Get one wrong and the query either drops the Void entry
///       or reads out of range.
///
/// Where expected values come from: this layer forwards the execution contract's numbers verbatim (its
/// function set is identical to the unsplit Lens), so the return values of `Markets.*View` serve as expected
/// values. They are the other end of a differential check, not output copied from the implementation under
/// test. What needs an independent source is the `claimed` bit and the three totals: the former comes from
/// Settlement's claimed bits, the latter are `n` / `n + 1`; both are obtained separately below.
contract LensMarketsTest is TestBase, LensLive {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant PROMO = address(0x9201);

    uint256 constant T0 = 1_700_000_000;
    uint256 constant BUY = 1_000e18;

    uint40 START;
    uint40 END;
    uint256 midA; // 3 options, STABLE-denominated; option 0 has a promoter, option 1 does not
    uint256 midB; // 3 options, ETH-denominated
    uint32 pidP;

    MktLensDeployer internal dep = new MktLensDeployer();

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
        pidP = admin.promoterId(PROMO);

        START = uint40(T0);
        END = uint40(T0 + 30 days);
        midA = createMarket(CREATOR, 0, START, END, 3);
        midB = createMarket(CREATOR, 1, START, END, 3);

        vm.warp(T0 + 1 hours);
        vm.prank(BOB);
        markets.buyIn(midA, 0, BUY, PROMO, PayIn.STABLE); // with promoter
        vm.prank(CAROL);
        markets.buyIn(midA, 1, BUY, address(0), PayIn.STABLE); // no promoter
        vm.warp(T0 + 2 hours);
        vm.prank(BOB);
        markets.buyIn(midA, 0, BUY / 2, address(0), PayIn.STABLE); // same user, same option, different key

        vm.deal(BOB, 50 ether);
        vm.prank(BOB);
        markets.buyIn{value: 2 ether}(midB, 0, 2 ether, address(0), PayIn.ETH);

        // The feed round must keep up with time: `MAX_STALENESS` is 1 hour and we have warped 2 hours. Without
        // a fresh round the Chainlink side reads STALE and `ethUsdValue` returns 0; the "lower of two sources"
        // check would then compare zeros and pass without testing anything.
        feed.setRound(2, 3000e8, block.timestamp, block.timestamp, 2);
    }

    // ══════════════ Constructor: two cross-reference checks ══════════════

    /// The constructor checks that its addresses point at each other: a miswired address must revert at
    /// deployment, not surface later as wrong query data. `LensMarkets` has two checks:
    /// `IMarkets(markets_).ADMIN() == admin_` and `IClaims(claims_).MARKETS() == markets_`.
    ///
    /// Both are a bare `revert()` (no custom error), so the test checks for empty revert data. With no error
    /// name to match, it must at least require zero-length revert data; otherwise any other revert would pass.
    function test_lensMkt_constructor_checks_wiring() public {
        uint256 checks;
        address A = address(admin);
        address M = address(markets);
        address S = address(settlement);
        address O = address(outcome);
        address C = address(conv);
        address R = address(oracle);

        // (1) Wrong admin: `markets.ADMIN()` does not match
        try dep.deploy(address(0xBAD), M, S, S, O, C, R) returns (LensMarkets) {
            revert("wrong admin should have been rejected");
        } catch (bytes memory err) {
            assertEq(err.length, 0, "bare revert(), empty revert data");
            ++checks;
        }
        // (2) Wrong claims: `claims.MARKETS()` does not match
        try dep.deploy(A, M, S, address(0xBAD), O, C, R) returns (LensMarkets) {
            revert("wrong claims should have been rejected");
        } catch (bytes memory err) {
            assertEq(err.length, 0, "bare revert(), empty revert data");
            ++checks;
        }
        // (3) Wrong markets: both checks fail at once; still rejected
        try dep.deploy(A, address(0xBAD), S, S, O, C, R) returns (LensMarkets) {
            revert("wrong markets should have been rejected");
        } catch (bytes memory err) {
            assertEq(err.length, 0, "bare revert(), empty revert data");
            ++checks;
        }

        // Positive control: every branch above must actually have run
        assertEq(checks, 3, "all three constructor checks actually ran");

        // Correct wiring deploys, and all seven wired addresses read back as given
        LensMarkets ok = dep.deploy(A, M, S, S, O, C, R);
        assertEq(ok.ADMIN(), A, "ADMIN");
        assertEq(ok.MARKETS(), M, "MARKETS");
        assertEq(ok.SETTLEMENT(), S, "SETTLEMENT");
        assertEq(ok.CLAIMS(), S, "single-contract layout: claims == settlement");
        assertEq(ok.OUTCOME(), O, "OUTCOME");
        assertEq(ok.CONVERTER(), C, "CONVERTER");
        assertEq(ok.ORACLE(), R, "ORACLE");
    }

    // ══════════════ Forwards must be byte-identical ══════════════

    /// Compare the hash of the whole struct: `MarketInfo` has about thirty fields, and listing them one by one
    /// is verbose and easy to get incomplete, with the missed field being the likeliest to be wrong. One
    /// `keccak256(abi.encode(...))` comparison pins all thirty.
    function test_lensMkt_forwards_are_byte_identical() public view {
        assertEq(
            keccak256(abi.encode(lensMkt.market(midA))),
            keccak256(abi.encode(markets.marketView(midA))),
            "market forwarded byte-identical"
        );
        assertEq(
            keccak256(abi.encode(lensMkt.weights(midA))),
            keccak256(abi.encode(markets.weightView(midA))),
            "weights forwarded byte-identical"
        );
        assertEq(lensMkt.userMarket(midA, BOB), markets.userMarketView(midA, BOB), "userMarket forwarded");

        (bytes32 h1, uint32 l1, address[] memory c1) = lensMkt.textRef(midA);
        (bytes32 h2, uint32 l2, address[] memory c2) = markets.textRef(midA);
        assertEq(h1, h2, "textHash");
        assertEq(uint256(l1), uint256(l2), "length");
        assertEq(keccak256(abi.encode(c1)), keccak256(abi.encode(c2)), "chunks");
        assertEq(keccak256(lensMkt.marketText(midA)), keccak256(markets.marketText(midA)), "text byte-identical");

        // Non-degeneracy preconditions: the comparisons above are not between two empty structs
        MarketInfo memory v = lensMkt.market(midA);
        assertEq(v.mid, midA, "precondition: this is the right market");
        assertTrue(v.totalPrincipal > 0, "precondition: principal is nonzero");
        assertTrue(v.reserved > 0, "precondition: reservation is nonzero");
        assertTrue(lensMkt.marketText(midA).length > 0, "precondition: market text is non-empty");
    }

    // ══════════════ Three totals: n or n + 1 ══════════════

    /// `optionsPage` has n entries; `promoterOptionsPage` and `bondPage` have n + 1. The extra index n is Void,
    /// the system-level final option added on top of all preset options (WP Ch.8).
    /// The expected values are `n` and `n + 1`, not lengths read back from Lens's own return values.
    function test_lensMkt_page_totals_are_n_and_n_plus_one() public view {
        uint8 n = markets.marketView(midA).n;
        assertEq(uint256(n), 3, "precondition: this market has 3 options");

        (OptionInfo[] memory opts, uint256 nx1) = lensMkt.optionsPage(midA, 0, type(uint256).max);
        assertEq(opts.length, uint256(n), "optionsPage stops at n, with no Void entry");
        assertEq(nx1, 0, "everything in one page, next == 0");

        (PromoterOptionInfo[] memory pr, uint256 nx2) = lensMkt.promoterOptionsPage(midA, PROMO, 0, type(uint256).max);
        assertEq(pr.length, uint256(n) + 1, "promoter page includes the Void entry (n + 1)");
        assertEq(nx2, 0, "promo next");

        (, BondOptionInfo[] memory bd, uint256 nx3) = lensMkt.bondPage(midA, CREATOR, 0, type(uint256).max);
        assertEq(bd.length, uint256(n) + 1, "bond page also includes the Void entry (n + 1)");
        assertEq(nx3, 0, "bond next");

        // Entries must be in index order (`items[i - from].option == i`)
        for (uint256 i = 0; i < opts.length; ++i) {
            assertEq(uint256(opts[i].option), i, "options in index order");
        }
        for (uint256 i = 0; i < pr.length; ++i) {
            assertEq(uint256(pr[i].option), i, "promoter entries in index order");
        }
        for (uint256 i = 0; i < bd.length; ++i) {
            assertEq(uint256(bd[i].option), i, "bond entries in index order");
        }
    }

    /// Item-by-item differential check against `Markets`'s single-option view: paging may only carry values
    /// across, never change them.
    function test_lensMkt_optionsPage_items_match_one_by_one() public view {
        (OptionInfo[] memory opts,) = lensMkt.optionsPage(midA, 0, type(uint256).max);
        for (uint256 i = 0; i < opts.length; ++i) {
            assertEq(
                keccak256(abi.encode(opts[i])),
                keccak256(abi.encode(markets.optionView(midA, uint8(i)))),
                "each item byte-identical"
            );
        }
        // Non-degeneracy: options 0 and 1 have positions and option 2 does not, so the three items differ
        assertTrue(opts[0].used && opts[1].used, "precondition: options 0 and 1 used");
        assertFalse(opts[2].used, "precondition: option 2 unused (the three items are not all alike)");
        assertTrue(opts[0].W > 0 && opts[0].Wp > 0, "precondition: option 0 carries promoter weight");
        assertEq(opts[1].Wp, 0, "precondition: option 1 has no promoter (distinguishable from option 0)");
    }

    // ══════════════ Paging bounds ══════════════

    function test_lensMkt_paging_three_bounds_and_page_by_one() public view {
        // count == 0 → empty array, next == from
        (OptionInfo[] memory a, uint256 na) = lensMkt.optionsPage(midA, 1, 0);
        assertEq(a.length, 0, "count==0");
        assertEq(na, 1, "count == 0 gives next == from");

        // from out of range → empty array, next == 0
        (OptionInfo[] memory b, uint256 nb) = lensMkt.optionsPage(midA, 99, 10);
        assertEq(b.length, 0, "from oob");
        assertEq(nb, 0, "out of range gives next == 0");

        // Paging one at a time reassembles the full list, and next == 0 exactly after the last item
        (OptionInfo[] memory all,) = lensMkt.optionsPage(midA, 0, type(uint256).max);
        uint256 from;
        uint256 seen;
        for (uint256 guard = 0; guard < 16; ++guard) {
            (OptionInfo[] memory pg, uint256 nx) = lensMkt.optionsPage(midA, from, 1);
            if (pg.length == 0) break;
            assertEq(
                keccak256(abi.encode(pg[0])),
                keccak256(abi.encode(all[seen])),
                "paged item matches the same item from the full list"
            );
            ++seen;
            if (nx == 0) {
                assertEq(seen, all.length, "next == 0 right after the last item");
                break;
            }
            assertEq(nx, from + 1, "page size 1, next advances by one");
            from = nx;
        }
        assertEq(seen, all.length, "paging covers exactly the full list");
    }

    // ══════════════ Missing market: three empty returns ══════════════

    function test_lensMkt_empty_returns_for_missing_market() public view {
        uint256 ghost = 999_999;
        assertEq(markets.marketView(ghost).creator, address(0), "precondition: this market does not exist");

        (OptionInfo[] memory a, uint256 na) = lensMkt.optionsPage(ghost, 0, 10);
        assertEq(a.length, 0, "optionsPage returns an empty array");
        assertEq(na, 0, "next 0");

        (PromoterOptionInfo[] memory b, uint256 nb) = lensMkt.promoterOptionsPage(ghost, PROMO, 0, 10);
        assertEq(b.length, 0, "promoterOptionsPage returns an empty array");
        assertEq(nb, 0, "next 0");

        (BondHead memory h, BondOptionInfo[] memory c, uint256 nc) = lensMkt.bondPage(ghost, CREATOR, 0, 10);
        assertEq(c.length, 0, "bondPage returns an empty array");
        assertEq(nc, 0, "next 0");
        assertEq(h.bondEntries, 0, "head is all zero too, not another market's numbers");
        assertEq(h.userBondTotal, 0, "head 0");
    }

    // ══════════════ Positions by key ══════════════

    /// One item per key, returned in input order, each checked against `Markets.positionView`.
    /// Non-degeneracy precondition: the three keys really differ. Two keys of the same user on the same option
    /// (with and without promoter) plus a key with no position give three items with different `P` and `pid`.
    function test_lensMkt_positionsByKeys_carries_each_key_in_order() public view {
        PositionKey[] memory ks = new PositionKey[](3);
        ks[0] = PositionKey(0, pidP); // BOB's position with promoter
        ks[1] = PositionKey(0, 0); // BOB's position without promoter
        ks[2] = PositionKey(1, 0); // BOB has no position under this key

        PositionInfo[] memory got = lensMkt.positionsByKeys(midA, BOB, ks);
        assertEq(got.length, 3, "one item per key");

        assertEq(uint256(got[0].pid), uint256(pidP), "order preserved: first item is the first key");
        assertEq(uint256(got[1].pid), 0, "key1 pid");
        assertEq(uint256(got[2].option), 1, "key2 option");

        assertEq(got[0].P, BUY, "principal of the position with promoter");
        assertEq(got[1].P, BUY / 2, "principal of the position without promoter: the two keys are distinct");
        assertEq(got[2].P, 0, "key with no position gives zero, no revert");
        assertEq(got[0].promoter, PROMO, "address resolved from pid");
        assertEq(got[1].promoter, address(0), "pid == 0 gives the zero address");

        for (uint256 j = 0; j < ks.length; ++j) {
            PositionInfo memory ref = markets.positionView(midA, BOB, ks[j].option, ks[j].pid);
            // Lens fills in `claimed` separately; everything else must match
            ref.claimed = got[j].claimed;
            assertEq(keccak256(abi.encode(got[j])), keccak256(abi.encode(ref)), "other fields byte-identical");
        }
    }

    // ══════════════ `claimed` must come from Settlement ══════════════

    /// `claimed` on the `Markets` side is always false (its reserved `rsv0` bit is always 0 and unused);
    /// all claimed bits are recorded on the Settlement side. Lens must therefore staticcall Settlement after
    /// forwarding to fill in that bit.
    ///
    /// If it does not, a claimed position always shows as unclaimed, and the frontend keeps prompting the user
    /// to claim again, wasting gas each time. A test on the `Markets` side cannot catch this: that bit is
    /// always false, so any change there still passes.
    function test_lensMkt_claimed_comes_from_settlement_not_markets() public {
        PositionKey[] memory ks = new PositionKey[](2);
        ks[0] = PositionKey(0, pidP);
        ks[1] = PositionKey(0, 0);

        // (1) Before claiming: both keys unclaimed
        PositionInfo[] memory before = lensMkt.positionsByKeys(midA, BOB, ks);
        assertFalse(before[0].claimed, "precondition: key with promoter not yet claimed");
        assertFalse(before[1].claimed, "precondition: key without promoter not yet claimed");

        // (2) Settle, then claim only one of the keys
        _resolveTo(midA, 0);
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.POSITION), midA, 0, pidP); // only the key with promoter
        uint256 b0 = stable.balanceOf(BOB);
        vm.prank(BOB);
        settlement.claim(items, PayOut(false, false));
        assertTrue(stable.balanceOf(BOB) > b0, "precondition: this claim actually paid out (else the bit is not set)");

        // (3) After claiming: only that one key flips
        PositionInfo[] memory after_ = lensMkt.positionsByKeys(midA, BOB, ks);
        assertTrue(after_[0].claimed, "claimed key flips to claimed");
        assertFalse(after_[1].claimed, "unclaimed key must not flip with it: tracked per pid, not per market");

        // (4) Against the source of truth: Settlement's bit is authoritative; Markets' bit is always false
        assertTrue(settlement.positionClaimedOf(midA, BOB, pidP), "Settlement records it as claimed");
        assertFalse(settlement.positionClaimedOf(midA, BOB, 0), "the other key is unclaimed in Settlement too");
        assertFalse(
            markets.positionView(midA, BOB, 0, pidP).claimed,
            "Markets' bit is always false (`rsv0` is reserved), so without Lens's own lookup it always shows unclaimed"
        );
    }

    // ══════════════ Promoter bitmap is indexed by option ══════════════

    /// `referralClaimedOf(mid, pid)` is a bitmap: bit i corresponds to option i.
    /// Lens reads `(bits >> i) & 1`, where `i` is the option index, not the index within the page.
    /// With `>> (i - fromOption)` or `>> fromOption`, every entry after the first page is misaligned.
    function test_lensMkt_promoter_claimed_bitmap_is_indexed_by_option() public {
        _resolveTo(midA, 0);
        // In a market with a promoter, every used option must be wrapped up before promoter shares can be claimed
        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);
        assertTrue(markets.marketView(midA).finalizedReady, "precondition: wrap-up complete");

        (PromoterOptionInfo[] memory b4,) = lensMkt.promoterOptionsPage(midA, PROMO, 0, type(uint256).max);
        assertTrue(
            b4[0].weight > 0,
            "precondition: this promoter has weight on option 0 (else nothing to claim and no bit to set)"
        );
        for (uint256 i = 0; i < b4.length; ++i) {
            assertFalse(b4[i].claimed, "precondition: all unclaimed at the start");
        }

        // Claim the promoter share for option 0 only
        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem(uint8(ItemKind.REFERRAL), midA, 0, 0); // a = option index
        uint256 p0 = stable.balanceOf(PROMO);
        vm.prank(PROMO);
        settlement.claim(items, PayOut(false, false));
        assertTrue(stable.balanceOf(PROMO) > p0, "precondition: promoter share actually paid out");

        // Bitmap: only bit 0 flips
        (PromoterOptionInfo[] memory af,) = lensMkt.promoterOptionsPage(midA, PROMO, 0, type(uint256).max);
        assertTrue(af[0].claimed, "option 0 flips to claimed");
        assertFalse(af[1].claimed, "option 1 must not flip");
        assertFalse(af[2].claimed, "option 2 must not flip");
        assertFalse(af[3].claimed, "the Void entry must not flip either");

        // Still aligned after paging: starting from option 1, the first entry is option 1 and unclaimed.
        // If the shift used the in-page index, option 0's bit would land on option 1 here.
        (PromoterOptionInfo[] memory pg,) = lensMkt.promoterOptionsPage(midA, PROMO, 1, 2);
        assertEq(uint256(pg[0].option), 1, "first entry after paging is option 1");
        assertFalse(pg[0].claimed, "paging must not move option 0's claimed bit onto option 1");
        assertEq(uint256(pg[1].option), 2, "second");
        assertFalse(pg[1].claimed, "2 unclaimed");

        // Against the source of truth
        assertEq(settlement.referralClaimedOf(midA, pidP), uint256(1), "bitmap is 0b1: only bit 0");
    }

    // ══════════════ Which side `claimed` is read from ══════════════

    /// This test pins which side `LensMarkets` reads `positionClaimedOf` / `referralClaimedOf` from: the
    /// implementation reads `SETTLEMENT` (in `LensMarkets.positionsByKeys` and `LensMarkets.promoterOptionsPage`).
    ///
    /// In the single-contract layout `claims == settlement`, so both paths hit the same address and either read
    /// gives the same answer; the side only matters once the two addresses differ.
    ///
    /// This test pins the current behavior: switching the read to `CLAIMS` makes it fail immediately.
    function test_lensMkt_claimed_is_read_from_SETTLEMENT() public {
        // A CLAIMS stand-in that knows only MARKETS and reports every claimed bit as set: it passes the
        // constructor check `IClaims(claims_).MARKETS() == markets_`, while its claimed bits are the opposite of
        // the real Settlement's.
        ClaimsSideStub stub = new ClaimsSideStub(address(markets));
        LensMarkets probe = dep.deploy(
            address(admin),
            address(markets),
            address(settlement),
            address(stub),
            address(outcome),
            address(conv),
            address(oracle)
        );

        // Precondition: the real Settlement says unclaimed and the stand-in says claimed. Only with opposite
        // answers can the test tell the two sides apart.
        assertFalse(settlement.positionClaimedOf(midA, BOB, pidP), "precondition: real Settlement says unclaimed");
        assertTrue(stub.positionClaimedOf(midA, BOB, pidP), "precondition: CLAIMS stand-in says claimed");

        PositionKey[] memory ks = new PositionKey[](1);
        ks[0] = PositionKey(0, pidP);
        PositionInfo[] memory got = probe.positionsByKeys(midA, BOB, ks);

        assertFalse(got[0].claimed, "the implementation reads SETTLEMENT (reading CLAIMS would give true here)");

        // Same for the promoter bitmap
        assertEq(settlement.referralClaimedOf(midA, pidP), uint256(0), "precondition: real Settlement bitmap is empty");
        assertEq(stub.referralClaimedOf(midA, pidP), type(uint256).max, "precondition: stand-in bitmap is all ones");
        (PromoterOptionInfo[] memory pr,) = probe.promoterOptionsPage(midA, PROMO, 0, type(uint256).max);
        assertFalse(pr[0].claimed, "promoter bitmap is also read from SETTLEMENT");
        assertFalse(pr[1].claimed, "same as above");
    }

    // ══════════════ Quotes and previews: same computation as the execution side ══════════════

    function test_lensMkt_quotes_match_markets() public view {
        (uint8 c1, uint256 s1, uint256 r1) = lensMkt.quoteBuyIn(midA, 0, BUY);
        (uint8 c2, uint256 s2, uint256 r2) = markets.quoteBuyIn(midA, 0, BUY);
        assertEq(uint256(c1), uint256(c2), "quoteBet code");
        assertEq(s1, s2, "quoteBet snap");
        assertEq(r1, r2, "quoteBet reserve");
        assertEq(uint256(c1), 0, "precondition: this buy-in is allowed (not the degenerate all-zero case)");
        assertTrue(r1 > 0, "precondition: reservation is nonzero");

        (uint8 e1, uint256 pn1, uint256 nt1, uint256 rl1) = lensMkt.quoteExit(midA, BOB, 0, pidP, BUY / 4);
        (uint8 e2, uint256 pn2, uint256 nt2, uint256 rl2) = markets.quoteExit(midA, BOB, 0, pidP, BUY / 4);
        assertEq(uint256(e1), uint256(e2), "quoteExit code");
        assertEq(pn1, pn2, "quoteExit penalty");
        assertEq(nt1, nt2, "quoteExit net");
        assertEq(rl1, rl2, "quoteExit released");
        assertEq(uint256(e1), 0, "precondition: this exit is allowed");
        assertTrue(nt1 > 0, "precondition: net proceeds nonzero (else all four are zero and nothing is compared)");
        // `ethPrice` returns a whole `OracleInfo`: the USD value plus each source's status code and price.
        // Asserting only `usd` would leave both status codes and both prices unchecked, and the frontend relies on
        // them to decide whether to warn about a faulty price source.
        OracleInfo memory o = lensMkt.ethPrice(1 ether);
        assertEq(o.usd, oracle.ethUsdValue(1 ether), "USD value forwarded");
        (uint8 su, uint8 sc, uint256 pu, uint256 pc) = oracle.sourceStatus();
        assertEq(uint256(o.uniStatus), uint256(su), "uniStatus");
        assertEq(uint256(o.clStatus), uint256(sc), "clStatus");
        assertEq(o.uniPrice, pu, "uniPrice");
        assertEq(o.clPrice, pc, "clPrice");
        assertTrue(o.usd > 0 && pu > 0 && pc > 0, "precondition: both sources quote a price (else zeros are compared)");
        assertTrue(pu != pc, "precondition: the two prices differ; if equal, a reversed min/max would go unnoticed");
        // ETH-to-USD conversion for $UNRIG minting: WP Ch.6, "Total Supply and Issuance"
        assertEq(o.usd, pu < pc ? pu : pc, "takes the lower of the two prices");

        // The four `usdcRails` fields, one by one
        UsdcRails memory r = lensMkt.usdcRails(BOB, 1_000e18);
        assertEq(uint256(r.inStatus), uint256(conv.usdcInStatus(BOB, 1_000e18)), "inStatus");
        assertEq(uint256(r.outStatus), uint256(conv.usdcOutStatus(BOB, 1_000e18)), "outStatus");
        (uint256 uo, uint256 du) = conv.quoteUsdcOut(1_000e18);
        assertEq(r.usdcOut, uo, "usdcOut");
        assertEq(r.stableDust, du, "stableDust");
        assertTrue(r.usdcOut > 0, "precondition: converts to a nonzero USDC amount");
    }

    // ══════════════ Settlement record ══════════════

    function test_lensMkt_settlementRecord_matches_settlement() public {
        SettlementRecordInfo memory before = lensMkt.settlementRecord(midA);
        assertFalse(before.settled, "precondition: not settled yet");

        _resolveTo(midA, 0);
        settlement.settle(midA);

        SettlementRecordInfo memory r = lensMkt.settlementRecord(midA);
        assertTrue(r.settled, "settled flips after settlement");
        assertEq(uint256(r.mode), uint256(uint8(Mode.OPTION)), "mode is settlement by option");
        assertEq(uint256(r.result), 0, "winning option is option 0");
        assertTrue(r.Gw > 0, "total winner allocation weight nonzero (the profit distribution denominator, WP Ch.2)");
        assertTrue(r.lockAt > 0, "lock time nonzero");
    }

    // ══════════════ Three forwards: `claimBreakdown` / `referralItems` / `previewClaim` ══════════════

    /// The `staticcall` + `assertTrue(ok)` sweep (`_probeAll`) does not constrain the forwarding layer: with its
    /// function bodies emptied (named return values, so an empty body returns zero values) it still does not
    /// revert and returns zeros.
    ///
    /// These three tests therefore compare byte for byte against the source of truth (Settlement / Claims), with
    /// contents set up to be nonzero and pairwise distinct; otherwise two equal empty structs would still pass.
    function test_lensMkt_claimBreakdown_forwards_entitlement() public {
        // Settle and wrap up, so that the creator fee and promoter fee can be computed
        _resolveTo(midA, 0);
        settlement.settle(midA);
        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);

        // (1) Trader BOB: principal and profit should both be nonzero
        Entitlement memory b = lensMkt.claimBreakdown(midA, BOB);
        assertEq(
            keccak256(abi.encode(b)),
            keccak256(abi.encode(settlement.entitlementOf(midA, BOB))),
            "Settlement's authoritative reading forwarded byte-identical"
        );
        assertTrue(b.principalPart > 0, "precondition: principal repayment nonzero");
        assertTrue(b.profitPart > 0, "precondition: profit distribution nonzero");
        assertTrue(b.unrigPart > 0, "precondition: $UNRIG part nonzero");
        assertTrue(b.principalPart != b.profitPart, "the two differ, so swapped fields would be caught");

        // (2) Creator: the creator fee part is nonzero and the principal part is zero (unlike BOB's)
        Entitlement memory c = lensMkt.claimBreakdown(midA, CREATOR);
        assertEq(
            keccak256(abi.encode(c)),
            keccak256(abi.encode(settlement.entitlementOf(midA, CREATOR))),
            "creator's entitlement also forwarded byte-identical"
        );
        assertTrue(c.creatorFee > 0, "precondition: creator fee nonzero");
        assertTrue(
            keccak256(abi.encode(b)) != keccak256(abi.encode(c)),
            "the two users' results differ, so always returning the same struct would be caught"
        );

        // (3) `claimedBits` flips after a claim: it is the only displayed bit in Lens that changes
        assertEq(uint256(b.claimedBits), 0, "0 before claiming");
        ClaimItem[] memory it = new ClaimItem[](1);
        it[0] = ClaimItem(uint8(ItemKind.POSITION), midA, 0, pidP);
        vm.prank(BOB);
        settlement.claim(it, PayOut(false, false));
        assertEq(
            keccak256(abi.encode(lensMkt.claimBreakdown(midA, BOB))),
            keccak256(abi.encode(settlement.entitlementOf(midA, BOB))),
            "still byte-identical after the claim"
        );
    }

    /// Paged forwarding of `referralItems`: each item matches the authoritative reading, and the contents are
    /// nonzero.
    function test_lensMkt_referralItems_forwards_and_pages() public {
        _resolveTo(midA, 0);
        settlement.settle(midA);
        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);

        (ReferralItem[] memory a, uint256 na) = lensMkt.referralItems(midA, PROMO, 0, type(uint256).max);
        (ReferralItem[] memory b, uint256 nb) = settlement.referralItems(midA, PROMO, 0, type(uint256).max);
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), "whole batch forwarded byte-identical");
        assertEq(na, nb, "next");
        assertTrue(a.length > 0, "precondition: there are promoter items (else two empty arrays are compared)");

        bool sawFee;
        for (uint256 i = 0; i < a.length; ++i) {
            if (a[i].fee > 0) {
                sawFee = true;
                assertTrue(a[i].unrig > 0, "a protocol fee share comes with a $UNRIG share");
                assertEq(
                    uint256(a[i].option), 0, "the nonzero item is on option 0, where BOB's position with promoter is"
                );
            }
        }
        assertTrue(sawFee, "at least one item has a nonzero share (if all are zero this test checks nothing)");

        // Paging: starting from 1 matches the corresponding item of the full list
        (ReferralItem[] memory p1,) = lensMkt.referralItems(midA, PROMO, 1, 1);
        if (a.length > 1) {
            assertEq(keccak256(abi.encode(p1[0])), keccak256(abi.encode(a[1])), "paged read returns the same item");
        }
        // Missing market: empty array, no revert
        (ReferralItem[] memory z, uint256 nz) = lensMkt.referralItems(999_999, PROMO, 0, 10);
        assertEq(z.length, 0, "missing market gives an empty array");
        assertEq(nz, 0, "next 0");
    }

    /// All three return values of `previewClaim` must be forwarded byte for byte, especially `blocks`, the
    /// frontend's only way to tell why something cannot be claimed.
    function test_lensMkt_previewClaim_forwards_all_three() public {
        _resolveTo(midA, 0);
        settlement.settle(midA);

        ClaimItem[] memory it = new ClaimItem[](1);
        it[0] = ClaimItem(uint8(ItemKind.POSITION), midA, 0, pidP);

        (ItemResult[] memory r1, Receipt memory c1, PreviewBlock[] memory b1) =
            lensMkt.previewClaim(BOB, it, PayOut(false, false));
        (ItemResult[] memory r2, Receipt memory c2, PreviewBlock[] memory b2) =
            settlement.previewClaim(BOB, it, PayOut(false, false));
        assertEq(keccak256(abi.encode(r1)), keccak256(abi.encode(r2)), "per-item results byte-identical");
        assertEq(keccak256(abi.encode(c1)), keccak256(abi.encode(c2)), "receipt byte-identical");
        assertEq(keccak256(abi.encode(b1)), keccak256(abi.encode(b2)), "block list byte-identical");

        // Non-degeneracy: in the normal state this item is claimable, the receipt is nonzero and nothing blocks
        assertEq(r1.length, 1, "one item in, one item out");
        assertTrue(c1.stableTotal > 0 || c1.ethTotal > 0 || c1.unrigTotal > 0, "precondition: receipt nonzero");
        assertEq(b1.length, 0, "precondition: no blocks in the normal state");

        // Non-empty `blocks`: take the path where the item is not claimable at all (`ITEM_NOT_CLAIMABLE`).
        ClaimItem[] memory bad = new ClaimItem[](1);
        bad[0] = ClaimItem(uint8(ItemKind.POSITION), 999_999, 0, pidP);
        (,, PreviewBlock[] memory b3) = lensMkt.previewClaim(BOB, bad, PayOut(false, false));
        (,, PreviewBlock[] memory b4) = settlement.previewClaim(BOB, bad, PayOut(false, false));
        assertEq(keccak256(abi.encode(b3)), keccak256(abi.encode(b4)), "block list byte-identical when blocked");
        assertTrue(b3.length > 0, "a block is actually reported (else blocks is always an empty array)");
    }

    // ══════════════ No revert in any switch state ══════════════

    /// Queries must not revert in any state: after new markets are stopped, for a missing market, an
    /// out-of-range option or the zero address, they return zero values or empty arrays. A reverting query
    /// leaves the frontend blind exactly when users most need the numbers.
    function test_lensMkt_never_reverts_in_any_switch_state() public {
        _probeAll("normal state");

        vm.prank(OWNER);
        admin.setNewMarketsStopped(true);
        _probeAll("new markets stopped");
    }

    /// Calls all eighteen queries, including three bad inputs: a missing market, an out-of-range option and the
    /// zero address
    function _probeAll(string memory state) internal view {
        uint256[3] memory mids = [midA, midB, uint256(999_999)];
        for (uint256 k = 0; k < mids.length; ++k) {
            uint256 m = mids[k];
            _ok(abi.encodeWithSignature("market(uint256)", m), state, "market");
            _ok(abi.encodeWithSignature("weights(uint256)", m), state, "weights");
            _ok(abi.encodeWithSignature("userMarket(uint256,address)", m, BOB), state, "userMarket");
            _ok(abi.encodeWithSignature("userMarket(uint256,address)", m, address(0)), state, "userMarket0");
            _ok(abi.encodeWithSignature("optionsPage(uint256,uint256,uint256)", m, 0, 99), state, "optionsPage");
            _ok(abi.encodeWithSignature("textRef(uint256)", m), state, "textRef");
            _ok(abi.encodeWithSignature("marketText(uint256)", m), state, "marketText");
            _ok(abi.encodeWithSignature("settlementRecord(uint256)", m), state, "settlementRecord");
            _ok(abi.encodeWithSignature("claimBreakdown(uint256,address)", m, BOB), state, "claimBreakdown");
            _ok(
                abi.encodeWithSignature("promoterOptionsPage(uint256,address,uint256,uint256)", m, PROMO, 0, 99),
                state,
                "promoterOptionsPage"
            );
            _ok(
                abi.encodeWithSignature("promoterOptionsPage(uint256,address,uint256,uint256)", m, address(0), 0, 99),
                state,
                "promoterOptionsPage0"
            );
            _ok(
                abi.encodeWithSignature("bondPage(uint256,address,uint256,uint256)", m, CREATOR, 0, 99),
                state,
                "bondPage"
            );
            _ok(
                abi.encodeWithSignature("referralItems(uint256,address,uint256,uint256)", m, PROMO, 0, 99),
                state,
                "referralItems"
            );
            // Out-of-range option 255: pricing queries must not revert either; they return an error code
            _ok(abi.encodeWithSignature("quoteBuyIn(uint256,uint8,uint256)", m, uint8(255), BUY), state, "quoteBuyIn");
            _ok(
                abi.encodeWithSignature(
                    "quoteExit(uint256,address,uint8,uint32,uint256)", m, BOB, uint8(255), uint32(0), BUY
                ),
                state,
                "quoteExit"
            );
        }
        _ok(abi.encodeWithSignature("usdcRails(address,uint256)", BOB, uint256(1_000e18)), state, "usdcRails");
        _ok(abi.encodeWithSignature("ethPrice(uint256)", uint256(1 ether)), state, "ethPrice");
    }

    function _ok(bytes memory data, string memory state, string memory what) internal view {
        (bool ok,) = address(lensMkt).staticcall(data);
        assertTrue(ok, string.concat(state, ": ", what, " reverted"));
    }

    // ───── Helpers ─────

    /// Report → locked (same sequence as `Finalized.t.sol`)
    function _resolveTo(uint256 mid, uint8 option) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, option, PayIn.STABLE);
        vm.warp(uint256(END) + 1 hours + 12 hours + 1);
        (uint8 st, uint8 res,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: market is locked");
        assertEq(uint256(res), uint256(option), "precondition: locked on the reported option");
    }

    // ═══════════════════════════════════════════════════════════════════
    // The contents of the `bondHead` / `bondOption` / `promoterOption` views must be checked item by item,
    // not just the page length and indices.
    //
    // The split-layout Lens decodes raw storage slots according to the storage layout. These three views read
    // slot 5 (promo), slots 7/8/9 (bondShares / userBondShares / userBondTotal), and bit fields in slots 2
    // and 9. Without an item-by-item check, nothing verifies the decoding of these four top-level slots.
    // ═══════════════════════════════════════════════════════════════════

    /// Builds a non-degenerate bond pool. Three things are deliberate; drop any one and part of the decoding
    /// goes unchecked:
    ///   (1) The three options have different `bondShares` (1 / 3 / 2); otherwise a wrong option step in the
    ///       slot computation would go unnoticed.
    ///   (2) The two users' `userBondShares` are distributed differently; otherwise dropping the `user` step
    ///       would still pass.
    ///   (3) The creator bond is bound to option 2, not option 0. If bound to option 0, moving the
    ///       `creatorBondOption` bit offset from 25 to 26 (reading the next byte) would still pass: the
    ///       misread gives zero and the expected value is zero too. Only a nonzero option catches the defect.
    function _stageBonds() internal {
        vm.startPrank(address(outcome));
        markets.depositBond(midA, CAROL, 2, PayIn.STABLE); // option 2: 1 share (+ the creator's bound share = 2)
        markets.depositBond(midA, BOB, 1, PayIn.STABLE);
        markets.depositBond(midA, BOB, 1, PayIn.STABLE);
        markets.depositBond(midA, BOB, 1, PayIn.STABLE); // option 1: 3 shares
        markets.depositBond(midA, CAROL, 0, PayIn.STABLE); // option 0: 1 share
        vm.stopPrank();
    }

    /// Binding is split out on its own: in the normal flow `outcome.report` binds the creator bond itself
    /// (the path `_resolveTo` takes), and binding beforehand then resolving hits `CreatorBondAlreadyBound`.
    /// Tests that need a manual bind call this.
    function _bindCreator(uint256 mid, uint8 option) internal {
        vm.prank(address(outcome));
        markets.bindCreatorBond(mid, option);
    }

    function test_lensMkt_bondPage_items_match_one_by_one() public {
        _stageBonds();
        // Both markets are needed: midA bound to option 2 pins the `creatorBondOption` bit offset, and midB bound
        // to option 0 pins the `creatorBondBound` bit offset. With midA alone, moving the bound bit from offset 24
        // to 25 reads 2, which is still true, and the test would pass either way.
        _bindCreator(midA, 2);
        _bindCreator(midB, 0);

        (BondHead memory head, BondOptionInfo[] memory bd,) = lensMkt.bondPage(midA, BOB, 0, type(uint256).max);
        assertEq(keccak256(abi.encode(head)), keccak256(abi.encode(markets.bondHead(midA, BOB))), "head byte-identical");
        for (uint256 o = 0; o < bd.length; ++o) {
            assertEq(
                keccak256(abi.encode(bd[o])),
                keccak256(abi.encode(markets.bondOption(midA, BOB, uint8(o)))),
                "bond items byte-identical"
            );
        }

        // Non-degeneracy: none of the four head fields is zero, and the three options hold different numbers.
        // 6 = 1 entry for the creator bond posted at market creation (WP Ch.4, "Bond Pool Settlement Rules")
        // + the 5 `depositBond` calls in `_stageBonds`. `bindCreatorBond` adds shares, not entries; the two
        // counters are separate.
        assertEq(head.bondEntries, 6, "precondition: 6 bond entries in the pool");
        assertEq(head.userBondTotal, 3, "precondition: BOB holds 3 shares in total");
        assertTrue(head.creatorBondBound, "precondition: creator bond is bound");
        assertEq(uint256(head.creatorBondOption), 2, "precondition: bound to option 2, nonzero; see _stageBonds (3)");
        assertEq(bd[0].bondShares, 1, "precondition: option 0 has 1 share");
        assertEq(bd[1].bondShares, 3, "precondition: option 1 has 3 shares");
        assertEq(bd[2].bondShares, 2, "precondition: option 2 has 2 shares (1/3/2, all different)");
        assertEq(bd[0].userBondShares, 0, "precondition: BOB has no share on option 0, unlike bondShares");
        assertEq(bd[1].userBondShares, 3, "precondition: all three of BOB's shares are on option 1");

        // Repeat with another user: if the `userBondShares` decoding is wrong (say the user step is dropped),
        // the BOB checks above still pass, because BOB happens to be the only holder on option 1. CAROL's
        // numbers tell the two apart.
        (BondHead memory h2, BondOptionInfo[] memory c2,) = lensMkt.bondPage(midA, CAROL, 0, type(uint256).max);
        assertEq(keccak256(abi.encode(h2)), keccak256(abi.encode(markets.bondHead(midA, CAROL))), "CAROL head");
        assertEq(h2.userBondTotal, 2, "precondition: CAROL holds 2 shares");
        assertEq(c2[0].userBondShares, 1, "precondition: CAROL has 1 share on option 0");
        assertEq(c2[2].userBondShares, 1, "precondition: CAROL has 1 share on option 2 (vs bondShares 2)");
        assertEq(c2[1].userBondShares, 0, "precondition: CAROL has no share on option 1");
        for (uint256 o = 0; o < c2.length; ++o) {
            assertEq(
                keccak256(abi.encode(c2[o])),
                keccak256(abi.encode(markets.bondOption(midA, CAROL, uint8(o)))),
                "CAROL's bond items byte-identical"
            );
        }

        // midB: the bound bit is set and the option is 0; see the comment at the top of this test
        (BondHead memory h3,,) = lensMkt.bondPage(midB, CREATOR, 0, type(uint256).max);
        assertEq(keccak256(abi.encode(h3)), keccak256(abi.encode(markets.bondHead(midB, CREATOR))), "midB head");
        assertTrue(h3.creatorBondBound, "precondition: midB is bound too");
        assertEq(uint256(h3.creatorBondOption), 0, "precondition: midB is bound to option 0 (complements midA's 2)");
    }

    function test_lensMkt_promoterPage_items_match_one_by_one() public view {
        (PromoterOptionInfo[] memory pr,) = lensMkt.promoterOptionsPage(midA, PROMO, 0, type(uint256).max);
        uint32 pid = admin.promoterId(PROMO);
        uint256 bits = settlement.referralClaimedOf(midA, pid);

        for (uint256 i = 0; i < pr.length; ++i) {
            PromoterOptionInfo memory ref = markets.promoterOption(midA, PROMO, uint8(i));
            // The `claimed` bit belongs to Settlement: `Markets` always returns false and Lens fills it in.
            // Take it out and compare it on its own before comparing the whole struct; otherwise the comparison
            // includes a field known to differ.
            // `TestBase.sol` has no three-argument assertEq for bool, so compare as 0/1 (the uint256 overload)
            assertEq(pr[i].claimed ? 1 : 0, (bits >> i) & 1, "claimed comes from Settlement");
            assertFalse(ref.claimed, "precondition: always false on the Markets side");
            PromoterOptionInfo memory got = pr[i];
            got.claimed = false;
            assertEq(keccak256(abi.encode(got)), keccak256(abi.encode(ref)), "other fields byte-identical");
        }

        // Non-degeneracy: option 0 has a promoter and option 1 does not, so the two items differ; and pid /
        // promoter are actually filled in
        assertEq(uint256(pr[0].pid), uint256(pid), "pid");
        assertEq(pr[0].promoter, PROMO, "promoter");
        assertTrue(pr[0].Wr > 0, "precondition: option 0 has promoter weight");
        assertEq(pr[1].Wr, 0, "precondition: option 1 has no promoter (distinguishable from option 0)");
        assertTrue(pr[0].weight > 0, "precondition: weight computed at query time is nonzero");
    }

    // ═══════════════════════════════════════════════════════════════════
    // Run to the end state and compare again.
    //
    // `test_lensMkt_forwards_are_byte_identical` compares whole-struct hashes, which looks strict, but it runs
    // right after the buy-ins, when about half of the thirty-odd `MarketInfo` fields are zero:
    // `penaltyPool` / `penaltyReserved` / `efroz` / `efrozP` / `promoDen` / `promoNum` /
    // `optionPoolPaid` / `bondPaid` / `unrigIn` / `unrigPaid` / `finalizedCount` /
    // `creatorBondBound` / `creatorBondOption`, plus `D` / `Dp` on the option side and `Sr` / `Er` on the
    // promoter side. Zero on both sides gives equal hashes.
    //
    // If a field is zero in the fixture, a decode that is off by one byte still reads zero. This test drives
    // the market through buy-in → exit → resolution → settlement → wrap-up so that all of them are nonzero
    // at the same time, then compares again.
    // ═══════════════════════════════════════════════════════════════════
    function test_lensMkt_byte_identical_at_end_state_too() public {
        _stageBonds();
        // midA's creator bond is left for `report` to bind (to option 0). midB, which is never resolved, is
        // bound to option 2 to pin the `creatorBondOption` bit offset in `marketView`; that is a different
        // decode from the one in `bondPage`, which the previous test cannot reach.
        _bindCreator(midB, 2);

        // (0) First add a later buy-in with a promoter. The option's `Dp` accumulates amount × T at entry
        //     (`o.Dp += aT` in `Markets._buyInWrite`), and the only buy-in with a promoter in setUp is the
        //     first one, when the option's T is still 0, so it adds zero. Without this buy-in `Dp` stays zero
        //     throughout, and changing its slot number would still pass.
        vm.warp(T0 + 3 hours);
        vm.prank(CAROL);
        markets.buyIn(midA, 0, BUY / 2, PROMO, PayIn.STABLE);

        // (1) Two exits: these make penaltyPool / penaltyReserved / efroz / efrozP / D / Dp nonzero.
        //     One with a promoter and one without: exiting only the promoter position gives `efroz == efrozP`
        //     (all frozen weight carries a promoter), and swapping their slots would still pass.
        vm.prank(BOB);
        markets.exit(midA, 0, pidP, BUY / 4, 0, PayOut(false, false)); // with promoter
        vm.prank(CAROL);
        markets.exit(midA, 1, 0, BUY / 8, 0, PayOut(false, false)); // without promoter (pid 0)

        // ───── Compare once mid-way ─────
        // `reserved` and `penaltyReserved` are nonzero only after the exits and before settlement:
        // `Markets.applySettlement` zeroes both. The end-state comparison cannot see them, so they are pinned
        // here.
        {
            MarketInfo memory mm = markets.marketView(midA);
            assertTrue(mm.penaltyReserved > 0, "precondition: reserved penalty nonzero");
            assertTrue(mm.reserved > 0, "precondition: reservation nonzero");
            assertTrue(mm.reserved != mm.penaltyReserved, "the two halves of the slot are distinguishable");
            assertTrue(mm.penaltyPool > 0, "precondition: penalty pool nonzero");
            assertTrue(mm.efroz > 0 && mm.efrozP > 0, "precondition: both frozen weights nonzero");
            assertTrue(mm.efroz != mm.efrozP, "the two frozen weights differ");
            assertTrue(mm.totalPrincipal != mm.penaltyPool, "the two halves of the slot are distinguishable");
            assertEq(
                keccak256(abi.encode(lensMkt.market(midA))), keccak256(abi.encode(mm)), "market byte-identical mid-way"
            );
        }

        // (2) Resolve → settle → wrap up both used options
        _resolveTo(midA, 0);
        settlement.settle(midA);
        // ───── Compare again while settled but not yet wrapped up ─────
        // `weightView.winnerWeight` goes through `_tNow`, and `tAt` only computes when `t > tI`.
        // `finalizeOption` pins `tI` to `endTime`, so after wrap-up that branch no longer runs.
        // Without a comparison at this point, the slot offsets of the `GI` and `W` inputs to `_tNow` could be
        // changed freely and nothing would fail.
        {
            assertTrue(markets.weightView(midA).settled, "precondition: settled");
            assertFalse(markets.marketView(midA).finalizedReady, "precondition: not wrapped up yet (else tI is pinned)");
            assertTrue(markets.weightView(midA).winnerWeight > 0, "precondition: winner weight nonzero");
            assertEq(
                keccak256(abi.encode(lensMkt.weights(midA))),
                keccak256(abi.encode(markets.weightView(midA))),
                "weights byte-identical before wrap-up (T computed at query time)"
            );
        }

        markets.finalizeOption(midA, 0);
        markets.finalizeOption(midA, 1);

        // (3) Two more claims. `bondPaid` and `unrigPaid` only move when someone actually claims (the three-way
        //     accounting in `Markets.payClaims`); settlement alone is not enough.
        {
            ClaimItem[] memory c1 = new ClaimItem[](1);
            c1[0] = ClaimItem(uint8(ItemKind.POSITION), midA, 0, pidP);
            vm.prank(BOB);
            settlement.claim(c1, PayOut(false, false)); // → unrigPaid
            ClaimItem[] memory c2 = new ClaimItem[](1);
            c2[0] = ClaimItem(uint8(ItemKind.BOND), midA, 0, 0); // CAROL's bond is on the winning option 0
            vm.prank(CAROL);
            settlement.claim(c2, PayOut(false, false)); // → bondPaid
        }

        // ───── Establish non-degeneracy first, then compare hashes ─────
        MarketInfo memory mv = markets.marketView(midA);
        assertTrue(mv.penaltyPool > 0, "precondition: penalty pool nonzero");
        assertEq(
            mv.penaltyReserved,
            0,
            "precondition: settlement zeroed the reserved penalty; it is pinned in the mid-way check above"
        );
        assertEq(mv.reserved, 0, "precondition: settlement zeroed the reservation too");
        assertTrue(mv.efroz > 0, "precondition: frozen weight nonzero");
        assertTrue(mv.efrozP > 0, "precondition: frozen weight with promoter nonzero");
        assertTrue(mv.promoDen > 0 && mv.promoNum > 0, "precondition: promoter denominator and numerator nonzero");
        assertTrue(mv.promoDen != mv.promoNum, "denominator and numerator differ, so swapped fields would be caught");
        assertTrue(mv.optionPoolPaid > 0, "precondition: option pool has paid out");
        assertTrue(mv.bondPaid > 0, "precondition: bond pool has paid out");
        assertTrue(mv.unrigIn > 0 && mv.unrigPaid > 0, "precondition: both $UNRIG fields nonzero");
        assertTrue(mv.optionPoolPaid != mv.bondPaid, "the two differ: halves of the slot are distinguishable");
        assertTrue(mv.unrigIn != mv.unrigPaid, "the two differ: halves of the slot are distinguishable");
        assertEq(uint256(mv.finalizedCount), 2, "precondition: wrap-up count nonzero");
        assertTrue(mv.applied, "precondition: settled");
        assertTrue(mv.creatorBondBound, "precondition: creator bond bound (by report, option 0)");
        assertTrue(mv.totalPrincipal != mv.penaltyPool, "the two halves of the slot are distinguishable");

        // ───── Market level: whole struct, byte for byte ─────
        assertEq(
            keccak256(abi.encode(lensMkt.market(midA))),
            keccak256(abi.encode(mv)),
            "market still byte-identical in the end state"
        );
        // midB supplies a nonzero `creatorBondOption`. Without it, moving that field's bit offset in marketView
        // from 25 to 26 would still pass (the misread gives zero and the expected value is zero too).
        assertEq(
            keccak256(abi.encode(lensMkt.market(midB))),
            keccak256(abi.encode(markets.marketView(midB))),
            "midB market byte-identical too"
        );
        assertEq(uint256(markets.marketView(midB).creatorBondOption), 2, "precondition: midB bound to option 2");
        assertTrue(markets.marketView(midB).creatorBondBound, "precondition: midB is bound");
        assertEq(
            keccak256(abi.encode(lensMkt.weights(midA))),
            keccak256(abi.encode(markets.weightView(midA))),
            "weights still byte-identical in the end state"
        );
        // `WeightInfo` is not imported in this file, so read the fields directly
        assertTrue(
            markets.weightView(midA).winnerWeight > 0,
            "precondition: winner weight nonzero (else the weights fields are all zero)"
        );
        assertTrue(markets.weightView(midA).settled, "precondition: settled");

        // ───── Option level: D / Dp are nonzero only after wrap-up ─────
        (OptionInfo[] memory opts,) = lensMkt.optionsPage(midA, 0, type(uint256).max);
        for (uint256 i = 0; i < opts.length; ++i) {
            assertEq(
                keccak256(abi.encode(opts[i])),
                keccak256(abi.encode(markets.optionView(midA, uint8(i)))),
                "options byte-identical in the end state"
            );
        }
        assertTrue(opts[0].D > 0, "precondition: option 0 has frozen exit weight (D nonzero)");
        assertTrue(opts[0].Dp > 0, "precondition: option 0's promoter part is nonzero too");
        assertTrue(opts[0].D != opts[0].Dp, "D and Dp differ: the two slots are distinguishable");
        assertTrue(opts[0].finalized && opts[1].finalized, "precondition: both options wrapped up");
        assertTrue(opts[0].profitWeightTotal > 0, "precondition: winning option's denominator nonzero");

        // ───── Promoter level: Sr / Er are nonzero only after exits and settlement ─────
        (PromoterOptionInfo[] memory pr,) = lensMkt.promoterOptionsPage(midA, PROMO, 0, type(uint256).max);
        uint256 bits = settlement.referralClaimedOf(midA, admin.promoterId(PROMO));
        for (uint256 i = 0; i < pr.length; ++i) {
            PromoterOptionInfo memory got = pr[i];
            assertEq(got.claimed ? 1 : 0, (bits >> i) & 1, "claimed comes from Settlement");
            got.claimed = false; // this bit belongs to Settlement; see the previous test
            assertEq(
                keccak256(abi.encode(got)),
                keccak256(abi.encode(markets.promoterOption(midA, PROMO, uint8(i)))),
                "promoter items byte-identical in the end state"
            );
        }
        assertTrue(pr[0].Wr > 0 && pr[0].Sr > 0 && pr[0].Er > 0, "precondition: all three promoter fields nonzero");
        assertTrue(pr[0].Sr != pr[0].Er, "Sr and Er differ: the two slots are distinguishable");

        // ───── Bond level: compare again in the end state ─────
        (BondHead memory head, BondOptionInfo[] memory bd,) = lensMkt.bondPage(midA, BOB, 0, type(uint256).max);
        assertEq(
            keccak256(abi.encode(head)),
            keccak256(abi.encode(markets.bondHead(midA, BOB))),
            "bond head identical in the end state"
        );
        for (uint256 o = 0; o < bd.length; ++o) {
            assertEq(
                keccak256(abi.encode(bd[o])),
                keccak256(abi.encode(markets.bondOption(midA, BOB, uint8(o)))),
                "bond items identical in the end state"
            );
        }
    }

    /// Both accumulators are computed at query time, not read back from the last stored value.
    ///
    /// `G` and `T` are updated lazily: storage holds the value from the last write plus a timestamp, and the
    /// reader advances it to `min(now, endTime)` (`MarketAcc.gAt` / `tAt`).
    ///
    /// Why this test is needed: when `t <= tG` (or `t <= tI`) those two functions skip the computation
    /// entirely, so the `p`, `gi` and `w` passed in have no effect on the result. In this fixture every query
    /// comes right after a transaction, with no time elapsed, so the compute-at-query-time branch never runs.
    ///
    /// So: warp first, then query, and assert that the values really advanced (otherwise it is just another
    /// comparison of static values).
    function test_lensMkt_accumulators_advance_at_query_time() public {
        // The market is still open (END = T0 + 30 days); tG / tI are at the time of the last buy-in
        uint256 g0 = lensMkt.market(midA).G;
        (OptionInfo[] memory o0,) = lensMkt.optionsPage(midA, 0, type(uint256).max);

        vm.warp(T0 + 3 days); // no transactions at all, only time passes

        uint256 g1 = lensMkt.market(midA).G;
        (OptionInfo[] memory o1,) = lensMkt.optionsPage(midA, 0, type(uint256).max);

        // Non-degeneracy: if nothing advanced, the byte-for-byte comparisons below would only compare static
        // values and prove nothing
        assertTrue(g1 > g0, "precondition: G advanced on its own with no transactions");
        assertTrue(o1[0].T > o0[0].T, "precondition: option 0's T advanced too");
        assertTrue(o1[1].T > o0[1].T, "precondition: option 1's T advanced too");
        assertTrue(o1[0].T != o1[1].T, "the two options' T differ (different weights), so they are distinguishable");

        // Differential check: what Lens computes must equal what `Markets` computes
        assertEq(
            keccak256(abi.encode(lensMkt.market(midA))),
            keccak256(abi.encode(markets.marketView(midA))),
            "market still byte-identical after warp"
        );
        assertEq(
            keccak256(abi.encode(lensMkt.weights(midA))),
            keccak256(abi.encode(markets.weightView(midA))),
            "weights still byte-identical after warp"
        );
        for (uint256 i = 0; i < o1.length; ++i) {
            assertEq(
                keccak256(abi.encode(o1[i])),
                keccak256(abi.encode(markets.optionView(midA, uint8(i)))),
                "options byte-identical after warp"
            );
        }

        // Then warp past expiry: both sides should be clamped at endTime and stop advancing (`MarketAcc.clamp`)
        vm.warp(uint256(END) + 10 days);
        uint256 gEnd = lensMkt.market(midA).G;
        vm.warp(uint256(END) + 90 days);
        assertEq(lensMkt.market(midA).G, gEnd, "G stops moving after expiry (clamped at endTime)");
        assertTrue(gEnd > g1, "precondition: it was still advancing between day 3 and expiry");
        assertEq(
            keccak256(abi.encode(lensMkt.market(midA))),
            keccak256(abi.encode(markets.marketView(midA))),
            "both sides still byte-identical after clamping"
        );
    }
}
