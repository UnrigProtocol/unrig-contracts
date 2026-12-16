// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {LensOne} from "../base/LensOne.sol";
import {
    AdminInfo,
    TokenInfo,
    MinterInfo,
    MarketStatus,
    PhaseInfo,
    LocalInfo,
    UmaRequestInfo
} from "../../src/interfaces/LensTypes.sol";
import {Entry} from "../../src/interfaces/UnrigTypes.sol";
import {MarketInfo} from "../../src/interfaces/LensTypes.sol";
import {
    OptionInfo,
    PositionInfo,
    PositionKey,
    WeightInfo,
    PromoterOptionInfo,
    BondHead,
    BondOptionInfo,
    SettlementRecordInfo,
    Entitlement,
    ReferralItem,
    UsdcRails,
    OracleInfo
} from "../../src/interfaces/LensTypes.sol";
import {SettleRecord, ClaimItem, PayOut, ItemKind} from "../../src/interfaces/UnrigTypes.sol";
import {
    StakingParams,
    UnstakePreview,
    QuotaPreview,
    BoostPreview,
    KeyInfo,
    BallotInfo,
    ReleaseInfo,
    AssetRelease,
    VotingCaseInfo,
    VotingBallotInfo,
    OptionVotes
} from "../../src/interfaces/LensTypes.sol";
import {PersonalRaw, KeyRaw, BallotRaw, AssetRaw, GlobalRaw, BoostKey} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Lens == execution: every field equals the execution contract's own view, or a combination of them.
///
/// The no-revert, paging and constructor-guard tests (`LensOne.t.sol`) are not coverage on their own:
/// a "does not revert" sweep cannot even catch the removal of an empty-return gate.
/// These tests compare values field by field, and every expected value is the execution contract's own reading
/// (Lens forwards or combines; the contract it forwards to is the authority), never another Lens function.
///
/// Covers the 12 functions of `ILensCore`, then the 17 of `ILensMarkets` and the 14 of `ILensStake`.
/// The fixture (`test/base/LensOne.sol`) builds four markets (one settled, one ETH-denominated and never
/// reported, one with a real bond, one that went through a UMA request), one real `exit`, one registered
/// promoter, and a second and third minter. Without any one of them, the matching assertions below degrade
/// to 0 == 0.
contract LensOneValuesTest is TestBase, LensOne {
    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployLensOne();
    }

    // ===== Version, Admin, Token =====

    /// `versionStatus()`: four values assembled from three external calls.
    /// Each is checked against the authoritative reading: `effectiveAt` is item 3 of
    /// `Token.minterStatus(MARKETS)`, `nextEffectiveAt` is item 2 of `Token.minterAt(MINTER_INDEX + 1)`
    /// (all zero when out of range = no next minter), `newMarketsStopped` is `Admin.newMarketsStopped()`.
    function test_versionStatus() public view {
        (uint40 effectiveAt, bool effective, uint40 nextEffectiveAt, bool newMarketsStopped) = _versionStatus();

        (,, uint40 eAt,,) = unrig.minterStatus(address(markets));
        assertEq(uint256(effectiveAt), uint256(eAt), "effectiveAt is item 3 of Token.minterStatus");
        assertTrue(effectiveAt > 0, "precondition: this version's Markets is registered (else all of these are zero)");
        assertTrue(effective, "registration delay has passed: effective is true");

        (, uint40 nextAt) = unrig.minterAt(1);
        assertEq(uint256(nextEffectiveAt), uint256(nextAt), "nextEffectiveAt is minterAt(MINTER_INDEX+1)");
        assertTrue(nextEffectiveAt > 0, "precondition: the fixture registered a second minter, so this is not 0 == 0");

        assertTrue(newMarketsStopped == admin.newMarketsStopped(), "switch comes from Admin.newMarketsStopped");
    }

    function _versionStatus() internal view returns (uint40, bool, uint40, bool) {
        return one.versionStatus();
    }

    /// `adminInfo()`: four fields, four calls: owner / treasury / team / umaAdapter.
    function test_adminInfo() public view {
        AdminInfo memory a = one.adminInfo();
        assertEq(a.owner, admin.owner(), "owner");
        assertEq(a.treasury, admin.treasury(), "treasury");
        assertEq(a.team, admin.team(), "team");
        assertEq(a.umaAdapter, admin.umaAdapter(), "this version's adapter: immutable, never changes");
        assertTrue(a.umaAdapter != address(0), "never zero");
    }

    /// `tokenInfo()`: seven fields, seven calls. `heldByThisVersion` is `heldOf(MARKETS)`, a different
    /// quantity from `totalHeld`. The fixture has buy-ins that reserved $UNRIG and a second minter that also
    /// reserved, so the two can be told apart.
    function test_tokenInfo() public view {
        TokenInfo memory t = one.tokenInfo();
        assertEq(t.totalSupply, unrig.totalSupply(), "totalSupply");
        assertEq(t.minted, unrig.minted(), "minted");
        assertEq(t.totalHeld, unrig.totalHeld(), "totalHeld");
        assertEq(t.available, unrig.available(), "available");
        assertEq(t.minterCount, unrig.minterCount(), "minterCount");
        assertEq(t.minterCount, 3, "precondition: three minters");
        assertEq(t.heldByThisVersion, unrig.heldOf(address(markets)), "heldByThisVersion");
        assertTrue(
            t.heldByThisVersion != t.totalHeld,
            "precondition: other minters hold quota too, else totalHeld() for heldOf(MARKETS) would go unnoticed"
        );
        assertTrue(t.heldByThisVersion > 0, "this version has reserved");
        assertEq(t.regDelay, unrig.REG_DELAY(), "regDelay");
    }

    /// Two plain forwards: `protocolClause` / `promoterId`.
    function test_forwards_clause_promoter() public {
        assertEq(keccak256(one.protocolClause()), keccak256(outcome.PROTOCOL_CLAUSE()), "clause byte-identical");
        assertEq(uint256(one.promoterId(PROMO)), uint256(admin.promoterId(PROMO)), "promoterId");
        assertTrue(one.promoterId(PROMO) != 0, "precondition: promoter is registered");
        assertEq(uint256(one.promoterId(BOB)), 0, "unregistered address returns 0 (the two values differ)");
    }

    // ===== Market status, phase, result, local report, UMA =====

    /// `marketStatusPage`: 14 fields from four calls. The four fixture markets are all in different states:
    /// A settled, B never reported, C reported by a backup reporter, D went through UMA, so
    /// `status` / `result` / `source` / `lockAt` / `settledMode` all take distinct values.
    function test_marketStatusPage_fields() public view {
        (MarketStatus[] memory ms,) = one.marketStatusPage(1, 10);
        assertEq(ms.length, 4, "four markets");

        bool sawSettled;
        bool sawUnsettled;
        for (uint256 k = 0; k < ms.length; ++k) {
            MarketStatus memory m = ms[k];
            uint256 mid = m.mid;
            MarketInfo memory mv = markets.marketView(mid);
            assertEq(m.creator, mv.creator, "creator comes from Markets.marketView");
            assertEq(m.asset, mv.asset, "asset");
            assertEq(uint256(m.n), uint256(mv.n), "n");
            assertEq(uint256(m.startTime), uint256(mv.startTime), "startTime");
            assertEq(uint256(m.endTime), uint256(mv.endTime), "endTime");
            assertEq(uint256(m.createdAt), uint256(mv.createdAt), "createdAt (the snapshot reference)");

            (uint8 status, uint8 result, uint8 source, uint40 lockAt) = outcome.resolution(mid);
            assertEq(uint256(m.status), uint256(status), "status comes from Outcome.resolution");
            assertEq(uint256(m.result), uint256(result), "result");
            assertEq(uint256(m.source), uint256(source), "source");
            assertEq(uint256(m.lockAt), uint256(lockAt), "lockAt");

            (, bool settled,) = settlement.record(mid);
            if (settled) sawSettled = true;
            else sawUnsettled = true;
        }
        assertTrue(sawSettled, "precondition: at least one market settled (reaches the settledMode branch)");
        assertTrue(sawUnsettled, "precondition: at least one market unsettled (both branches reached)");
    }

    /// The `resolution` / `localReport` forwards only have content on a market that has been reported.
    function test_resolution_and_localReport() public view {
        (uint8 s1, uint8 r1, uint8 src1, uint40 l1) = one.resolution(midA);
        (uint8 s2, uint8 r2, uint8 src2, uint40 l2) = outcome.resolution(midA);
        assertTrue(s1 == s2 && r1 == r2 && src1 == src2, "all three codes match");
        assertEq(uint256(l1), uint256(l2), "lockAt");
        assertTrue(s1 != 0, "precondition: A has a result, not the all-zero state");
        assertTrue(l1 > 0, "lockAt nonzero");

        LocalInfo memory a = one.localReport(midA);
        LocalInfo memory b = outcome.localView(midA);
        assertEq(keccak256(abi.encode(a)), keccak256(abi.encode(b)), "LocalInfo byte-identical");
        assertTrue(a.reporter != address(0), "precondition: A was actually reported (else all six fields are zero)");

        // C was reported by a backup reporter: the reporter is not the creator, so creatorReported should be false
        LocalInfo memory c = one.localReport(midC);
        assertEq(c.reporter, REPORTER, "C's reporter is the backup reporter");
        assertTrue(c.reporter != CREATOR, "distinct from the creator");
    }

    /// `phase()` fields: the eight-tuple, reordered.
    function test_phase_fields_and_wall() public view {
        PhaseInfo memory p = one.phase(midB); // B was never reported, so its phase keeps advancing
        (
            uint8 ph,
            uint40 E,
            uint40 nextAt,
            uint8 option,
            bool hasReport, // return values 5 and 6 of Outcome.phase are hasReport and contested, in that order
            bool contested,
            bool creatorReported,
            uint40 deadlineAt
        ) = outcome.phase(midB);

        assertEq(uint256(p.phase), uint256(ph), "phase");
        assertEq(uint256(p.nextBoundaryAt), uint256(nextAt), "nextBoundaryAt");
        assertEq(uint256(p.reportedOption), uint256(option), "reportedOption");
        assertEq(uint256(p.E), uint256(E), "E moved to the last field of the struct");
        assertTrue(p.contested == contested && p.hasReport == hasReport, "both bools");
        assertTrue(p.creatorReported == creatorReported, "creatorReported");
        assertEq(uint256(p.deadlineAt), uint256(deadlineAt), "deadlineAt");

        assertTrue(E > 0, "precondition: E nonzero");
    }

    /// `umaRequests` payload: `adapter` / `state` / `arrivalAt` / `assertionId`.
    /// The length and the `option` index come from Lens's own loop, not from Outcome; asserting only those
    /// would pass even with the payload-copy line deleted. The fixture really did make one UMA request.
    function test_umaRequests_payload() public view {
        (UmaRequestInfo[] memory items, uint256 next) = one.umaRequests(midD, 0, 10);
        assertEq(items.length, 4, "n + 1 items (including Void index n)");
        assertEq(next, 0, "next");

        bool sawNonZero;
        for (uint256 k = 0; k < items.length; ++k) {
            (address adapter, uint8 state, uint40 arrivalAt, bytes32 id) = outcome.umaRequest(midD, uint8(k));
            assertEq(uint256(items[k].option), k, "ordered by index");
            assertEq(items[k].adapter, adapter, "adapter matches Outcome.umaRequest item by item");
            assertEq(uint256(items[k].state), uint256(state), "state");
            assertEq(uint256(items[k].arrivalAt), uint256(arrivalAt), "arrivalAt");
            assertEq(items[k].assertionId, id, "assertionId");
            if (adapter != address(0)) sawNonZero = true;
        }
        assertTrue(sawNonZero, "precondition: some adapter is nonzero, else all four columns compare empty structs");
    }

    /// `mintersPage` payload: three records; both values of `effective` must appear.
    function test_mintersPage_payload() public view {
        (MinterInfo[] memory ms, uint256 next) = one.mintersPage(0, 10);
        assertEq(ms.length, 3, "three minters");
        assertEq(next, 0, "next");
        bool sawEff;
        bool sawNotEff;
        for (uint256 k = 0; k < ms.length; ++k) {
            (address m, uint40 eAt) = unrig.minterAt(k);
            assertEq(ms[k].index, k, "index");
            assertEq(ms[k].minter, m, "minter matches Token.minterAt");
            assertEq(uint256(ms[k].effectiveAt), uint256(eAt), "effectiveAt");
            assertEq(ms[k].held, unrig.heldOf(m), "held");
            if (ms[k].effective) sawEff = true;
            else sawNotEff = true;
        }
        assertTrue(sawEff, "precondition: one minter is effective");
        assertTrue(
            sawNotEff, "precondition: one minter is not yet effective, so a hard-coded effective would be caught"
        );
    }

    /// `manifest()`: names pairwise distinct, every address has code, "lens" == address(lens);
    /// in the single-contract layout "claims" == "settlement", "stakeLedger" == "staking", and
    /// "lens.markets" == "lens.stake" == "lens" (zero constructor arguments mean all three share one address).
    function test_manifest() public view {
        (uint32 mi, Entry[] memory es) = one.manifest();
        assertEq(uint256(mi), 0, "this version's Markets is the genesis minter, index 0");
        assertTrue(es.length >= 14, "entry count");

        for (uint256 i = 0; i < es.length; ++i) {
            assertTrue(es[i].a != address(0), "every address nonzero");
            uint256 sz;
            address a = es[i].a;
            assembly {
                sz := extcodesize(a)
            }
            assertTrue(sz > 0, "every address has code");
            for (uint256 j = i + 1; j < es.length; ++j) {
                assertTrue(es[i].name != es[j].name, "names pairwise distinct");
            }
        }
        assertEq(one.CLAIMS(), one.SETTLEMENT(), "single-contract layout: claims == settlement");
        assertEq(one.STAKE_LEDGER(), one.STAKING(), "single-contract layout: stakeLedger == staking");
        assertEq(one.LENS_MARKETS(), address(one), "three names, one address");
        assertEq(one.LENS_STAKE(), address(one), "three names, one address");
    }

    // ===== ILensMarkets: 17 functions =====
    //
    // Plain forwards are compared as whole structs via `keccak256(abi.encode(...))`, which is stricter than
    // listing the fields one by one (a single dropped field fails it). Composed values (`settlementRecord` /
    // `usdcRails` / `ethPrice` / the two claimed bits) are compared field by field.

    /// `market` / `weights` / `textRef` / `marketText`: four plain forwards, compared whole, plus
    /// non-degeneracy preconditions.
    function test_market_weights_text() public view {
        assertEq(
            keccak256(abi.encode(one.market(midA))),
            keccak256(abi.encode(markets.marketView(midA))),
            "market equals Markets.marketView as a whole"
        );
        MarketInfo memory m = markets.marketView(midA);
        assertTrue(m.totalPrincipal > 0, "precondition: A has principal");
        assertTrue(
            m.penaltyPool > 0, "precondition: A has a penalty; the fixture really exited (otherwise this is always 0)"
        );
        assertTrue(m.bondEntries > 0, "precondition: bond entries nonzero");

        assertEq(
            keccak256(abi.encode(one.weights(midA))),
            keccak256(abi.encode(markets.weightView(midA))),
            "weights equals Markets.weightView as a whole"
        );
        WeightInfo memory w = markets.weightView(midA);
        assertTrue(w.promoDen > 0, "precondition: promoter denominator nonzero");
        assertTrue(w.promoNum > 0, "precondition: promoter numerator nonzero; needs a promoted buy-in and the wrap-up");
        assertTrue(w.usedCount > 0 && w.finalizedCount == w.usedCount, "precondition: wrap-up complete");
        assertTrue(w.finalizedReady, "finalizedReady is true");

        (bytes32 h1, uint32 n1, address[] memory c1) = one.textRef(midA);
        (bytes32 h2, uint32 n2, address[] memory c2) = markets.textRef(midA);
        assertEq(h1, h2, "textHash");
        assertEq(uint256(n1), uint256(n2), "textLength");
        assertEq(keccak256(abi.encode(c1)), keccak256(abi.encode(c2)), "chunk address list, item by item");
        assertTrue(h1 != bytes32(0) && n1 > 0 && c1.length > 0, "precondition: the text really exists");

        assertEq(keccak256(one.marketText(midA)), keccak256(markets.marketText(midA)), "text byte-identical");
        assertTrue(one.marketText(midA).length > 0, "precondition: text non-empty");
    }

    /// `optionsPage`: each item equals `Markets.optionView`, and the three options differ.
    function test_optionsPage_items() public view {
        (OptionInfo[] memory items, uint256 next) = one.optionsPage(midA, 0, 10);
        assertEq(items.length, 3, "n = 3");
        assertEq(next, 0, "next");
        bool sawBuyIns;
        bool sawEmpty;
        for (uint8 k = 0; k < 3; ++k) {
            assertEq(
                keccak256(abi.encode(items[k])),
                keccak256(abi.encode(markets.optionView(midA, k))),
                "each item equals Markets.optionView"
            );
            if (items[k].W > 0) sawBuyIns = true;
            else sawEmpty = true;
        }
        assertTrue(sawBuyIns, "precondition: some option has buy-ins");
        assertTrue(
            sawEmpty, "precondition: some option has no buy-ins, so the three differ; else misaligned items would pass"
        );
    }

    /// `userMarket`: the net amount owed, `um[mid][user]`. CAROL really did `exit` in the fixture, so hers is
    /// nonzero; BOB never exited and his is always 0. Both values must appear (otherwise 0 == 0).
    function test_userMarket() public view {
        assertEq(one.userMarket(midA, CAROL), markets.userMarketView(midA, CAROL), "CAROL");
        assertEq(one.userMarket(midA, BOB), markets.userMarketView(midA, BOB), "BOB");
        assertTrue(one.userMarket(midA, CAROL) > 0, "precondition: CAROL exited, net amount owed is nonzero");
    }

    /// `positionsByKeys`: items line up with the keys, and `claimed` is filled in from SETTLEMENT.
    /// BOB has two keys on option 0 of A (with and without a promoter) and has already claimed BUY,
    /// so both values of `claimed` can appear.
    function test_positionsByKeys_alignment_and_claimed() public view {
        PositionKey[] memory ks = new PositionKey[](3);
        ks[0] = PositionKey({option: 0, pid: pidP}); // the key with a promoter
        ks[1] = PositionKey({option: 0, pid: 0}); // the key without a promoter
        ks[2] = PositionKey({option: 2, pid: 0}); // a key he never used

        PositionInfo[] memory got = one.positionsByKeys(midA, BOB, ks);
        assertEq(got.length, 3, "length == keys.length, aligned by position");
        for (uint256 k = 0; k < 3; ++k) {
            PositionInfo memory ex = markets.positionView(midA, BOB, ks[k].option, ks[k].pid);
            ex.claimed = settlement.positionClaimedOf(midA, BOB, ks[k].pid); // the bit Lens fills in
            assertEq(keccak256(abi.encode(got[k])), keccak256(abi.encode(ex)), "field by field, item by item");
        }
        assertTrue(got[0].P > 0 && got[1].P > 0, "precondition: both keys hold principal");
        assertEq(got[2].P, 0, "an unused key returns an all-zero item (not skipped)");
        assertTrue(got[0].pid != got[1].pid, "the two keys have different pids");
    }

    /// `promoterOptionsPage`: the payload equals `Markets.promoterOption` item by item; the `claimed` bit is
    /// taken by option index from the `SETTLEMENT.referralClaimedOf` bitmap.
    function test_promoterOptionsPage_payload_and_bits() public view {
        (PromoterOptionInfo[] memory items, uint256 next) = one.promoterOptionsPage(midA, PROMO, 0, 10);
        assertEq(items.length, 4, "n + 1 items (including Void)");
        assertEq(next, 0, "next");
        uint256 bits = settlement.referralClaimedOf(midA, pidP);
        bool sawWeight;
        for (uint8 k = 0; k < 4; ++k) {
            PromoterOptionInfo memory ex = markets.promoterOption(midA, PROMO, k);
            ex.claimed = ((bits >> k) & 1) == 1;
            assertEq(keccak256(abi.encode(items[k])), keccak256(abi.encode(ex)), "field by field, item by item");
            assertEq(uint256(items[k].option), k, "ordered by index");
            if (items[k].weight > 0) sawWeight = true;
        }
        assertTrue(sawWeight, "precondition: some option carries promoter weight, otherwise the payload is all zero");
        assertEq(uint256(items[0].pid), uint256(pidP), "pid matches");
    }

    /// `bondPage`: the `head` and `items` payload. midC was reported by a backup reporter, so `userBondTotal`
    /// and some `userBondShares` are nonzero; without that step in the fixture they would all be 0.
    function test_bondPage_payload() public view {
        (BondHead memory head, BondOptionInfo[] memory items, uint256 next) = one.bondPage(midC, REPORTER, 0, 10);
        assertEq(items.length, 4, "n + 1 items");
        assertEq(next, 0, "next");

        BondHead memory eh = markets.bondHead(midC, REPORTER);
        assertEq(keccak256(abi.encode(head)), keccak256(abi.encode(eh)), "head equals Markets.bondHead field by field");
        assertTrue(head.bondEntries > 0, "precondition: bond entries nonzero");
        assertTrue(
            head.userBondTotal > 0, "precondition: the backup reporter really posted a bond, otherwise this is always 0"
        );

        bool sawShares;
        for (uint8 k = 0; k < 4; ++k) {
            assertEq(
                keccak256(abi.encode(items[k])),
                keccak256(abi.encode(markets.bondOption(midC, REPORTER, k))),
                "each item equals Markets.bondOption"
            );
            if (items[k].userBondShares > 0) sawShares = true;
        }
        assertTrue(sawShares, "precondition: the user holds shares on at least one option");

        // Control: someone who never posted a bond has userBondTotal 0 on the same market (the two values differ)
        BondHead memory h2 = markets.bondHead(midC, BOB);
        assertEq(h2.userBondTotal, 0, "0 for someone who never posted a bond");
    }

    /// `settlementRecord`: all 12 fields.
    function test_settlementRecord_all_twelve_fields() public view {
        SettlementRecordInfo memory v = one.settlementRecord(midA);
        (SettleRecord memory r, bool settled,) = settlement.record(midA);

        assertTrue(v.settled == settled, "settled");
        assertTrue(settled, "precondition: A is settled, otherwise all 12 fields compare zeros");
        assertEq(uint256(v.mode), uint256(r.mode), "mode");
        assertEq(uint256(v.result), uint256(r.w), "result is taken from r.w");
        assertEq(uint256(v.source), uint256(r.source), "source");
        assertEq(uint256(v.lockAt), uint256(r.lockAt), "lockAt");
        assertEq(v.Hu, r.Hu, "Hu");
        assertEq(v.uB, r.uB, "uB");
        assertEq(v.Gw, r.Gw, "Gw");
        assertEq(v.uC, r.uC, "uC");
        assertEq(v.D, r.D, "D");
        assertEq(v.Hf, r.Hf, "Hf");
        assertEq(v.cF, r.cF, "cF");

        // Non-degeneracy: in OPTION mode these must be nonzero, otherwise the comparisons above are likely on zeros
        assertTrue(v.Gw > 0, "precondition: winners' weight nonzero");
        assertTrue(v.D > 0, "precondition: distributable profit nonzero");
        assertTrue(v.cF > 0, "precondition: creator's share of the protocol fee nonzero");
        assertTrue(v.Hf > 0, "precondition: promoter's share of the protocol fee nonzero");
        assertTrue(v.lockAt > 0, "lockAt");
    }

    /// `claimBreakdown` / `referralItems` / `previewClaim`: three plain forwards, compared whole.
    function test_claim_side_forwards() public {
        assertEq(
            keccak256(abi.encode(one.claimBreakdown(midA, BOB))),
            keccak256(abi.encode(settlement.entitlementOf(midA, BOB))),
            "claimBreakdown equals Claims.entitlementOf as a whole"
        );
        Entitlement memory e = settlement.entitlementOf(midA, BOB);
        assertTrue(e.principalPart > 0 || e.profitPart > 0, "precondition: BOB really is owed something on A");

        (ReferralItem[] memory a1, uint256 n1) = one.referralItems(midA, PROMO, 0, 10);
        (ReferralItem[] memory a2, uint256 n2) = settlement.referralItems(midA, PROMO, 0, 10);
        assertEq(keccak256(abi.encode(a1)), keccak256(abi.encode(a2)), "referralItems as a whole");
        assertEq(n1, n2, "next");
        assertTrue(a1.length > 0, "precondition: the promoter has items on A");

        ClaimItem[] memory items = new ClaimItem[](1);
        items[0] = ClaimItem({kind: uint8(ItemKind.CREATOR_FEE), mid: midA, a: 0, b: 0});
        PayOut memory out;
        // `previewClaim` also returns multiple values, so compare the raw return data
        bytes memory pc = abi.encodeWithSignature(
            "previewClaim(address,(uint8,uint256,uint256,uint256)[],(bool,bool))", CREATOR, items, out
        );
        assertEq(
            keccak256(_raw(address(one), pc)),
            keccak256(_raw(address(settlement), pc)),
            "previewClaim byte-identical to Claims.previewClaim"
        );
    }

    /// `usdcRails` / `ethPrice`: two composed reads. `ethPrice` must be compared while the price feed is fresh;
    /// otherwise `ethUsdValue` returns 0 and four of the five fields are zero.
    function test_rails_and_oracle() public {
        // The two statuses must come out as different codes, otherwise a swap goes unnoticed.
        // Freeze one address on USDC: the inbound check `isBlacklisted(payer)` gives `PAYER_FROZEN`, the
        // outbound check `isBlacklisted(to)` gives `RECIPIENT_FROZEN`, two different values.
        address frozen = address(0xF202E);
        usdc.setFrozen(frozen, true);
        UsdcRails memory bad = one.usdcRails(frozen, 100e18);
        assertEq(uint256(bad.inStatus), uint256(conv.usdcInStatus(frozen, 100e18)), "frozen: inStatus");
        assertEq(uint256(bad.outStatus), uint256(conv.usdcOutStatus(frozen, 100e18)), "frozen: outStatus");
        assertTrue(
            bad.inStatus != bad.outStatus, "precondition: the two statuses have different codes, so a swap is caught"
        );
        assertTrue(bad.inStatus != 0 && bad.outStatus != 0, "neither is OK");
        usdc.setFrozen(frozen, false);

        UsdcRails memory ur = one.usdcRails(BOB, 100e18);
        assertEq(uint256(ur.inStatus), uint256(conv.usdcInStatus(BOB, 100e18)), "inStatus");
        assertEq(uint256(ur.outStatus), uint256(conv.usdcOutStatus(BOB, 100e18)), "outStatus");
        (uint256 uo, uint256 sd) = conv.quoteUsdcOut(100e18);
        assertEq(ur.usdcOut, uo, "usdcOut");
        assertEq(ur.stableDust, sd, "stableDust");
        assertTrue(ur.usdcOut > 0, "precondition: USDC can be quoted out, otherwise these two are zero");

        OracleInfo memory oi = one.ethPrice(1 ether);
        assertEq(oi.usd, oracle.ethUsdValue(1 ether), "usd");
        (uint8 us, uint8 cs, uint256 up, uint256 cp) = oracle.sourceStatus();
        assertEq(uint256(oi.uniStatus), uint256(us), "uniStatus");
        assertEq(uint256(oi.clStatus), uint256(cs), "clStatus");
        assertEq(oi.uniPrice, up, "uniPrice not swapped");
        assertEq(oi.clPrice, cp, "clPrice not swapped");
        assertTrue(oi.usd > 0, "precondition: price feed is fresh, otherwise ethUsdValue returns 0");
        assertTrue(oi.uniPrice != oi.clPrice, "precondition: the two source prices differ, so a swap is caught");
    }

    /// `quoteBuyIn` / `quoteExit`: two plain forwards. They return multi-value tuples, which `abi.encode`
    /// cannot take directly, so the raw return data is compared byte for byte, stricter than field by field.
    function test_quotes() public {
        PositionInfo memory pos = markets.positionView(midA, BOB, 0, pidP);
        assertTrue(pos.P > 0, "precondition: a position is needed to quote an exit");

        bytes memory qb = abi.encodeWithSignature("quoteBuyIn(uint256,uint8,uint256)", midB, uint8(0), uint256(1e18));
        assertEq(keccak256(_raw(address(one), qb)), keccak256(_raw(address(markets), qb)), "quoteBuyIn byte-identical");
        assertTrue(_raw(address(one), qb).length > 0, "precondition: there is return data");

        bytes memory qe = abi.encodeWithSignature(
            "quoteExit(uint256,address,uint8,uint32,uint256)", midA, BOB, uint8(0), pidP, pos.P / 2
        );
        assertEq(keccak256(_raw(address(one), qe)), keccak256(_raw(address(markets), qe)), "quoteExit byte-identical");
    }

    function _raw(address target, bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = target.call(data);
        assertTrue(ok, "neither side of the forward may revert");
    }

    // ===== ILensStake: 14 functions =====
    //
    // The fixture runs the full voting chain
    // (stake → commit in `[E+120h,E+144h)` → reveal in `[E+144h,E+168h)` → classify after `R`),
    // plus one staking dividend injection per asset. Without any link, most of the 14 tests below degrade
    // to 0 == 0.
    //
    // The four preview wrappers are not `view`: the execution contract really writes storage and then reverts;
    // Lens calls it with `CALL` and decodes by the `Preview…` selector. The authoritative reading here is the
    // Staking revert data, decoded directly.

    /// Revert-style preview: call Staking, strip the 4-byte selector, return the payload
    function _revertPayload(bytes memory data) internal returns (bytes memory body) {
        (bool ok, bytes memory ret) = address(staking).call(data);
        assertFalse(ok, "a preview must return by reverting");
        assertTrue(ret.length >= 4, "must carry a selector");
        assembly {
            body := add(ret, 4)
            mstore(body, sub(mload(ret), 4))
        }
    }

    /// `stakingParams()`: all 9 fields. Two sources deliberately differ:
    /// `staking` / `stakeLedger` / `voting` are this contract's immutables (not asked of the other side), and
    /// `minterIndex` is read live from `IStaking.MINTER_INDEX()` (not Lens's own).
    function test_stakingParams() public view {
        StakingParams memory sp = one.stakingParams();
        assertEq(sp.staking, address(staking), "staking");
        assertEq(sp.stakeLedger, address(staking), "single-contract layout: stakeLedger == staking");
        assertEq(sp.voting, address(voting), "voting");
        assertEq(sp.token, staking.TOKEN(), "token");
        assertEq(sp.asset0, staking.ASSET(0), "asset0");
        assertEq(sp.asset1, staking.ASSET(1), "asset1");
        assertTrue(sp.asset0 != sp.asset1, "the two assets differ");
        assertEq(sp.converter, staking.CONVERTER(), "converter");
        assertEq(sp.origin, staking.ORIGIN(), "origin");
        assertEq(uint256(sp.minterIndex), uint256(staking.MINTER_INDEX()), "minterIndex read live from Staking");
    }

    /// `stakeOf` / `pendingBoundaries`: two plain forwards, both non-degenerate.
    function test_stakeOf_and_pendingBoundaries() public view {
        assertEq(one.stakeOf(VOTER), staking.stakeOf(VOTER), "stakeOf");
        assertTrue(one.stakeOf(VOTER) > 0, "precondition: VOTER really staked");
        assertEq(one.stakeOf(BOB), 0, "0 for someone who never staked (the two values differ)");
        assertEq(one.pendingBoundaries(), staking.pendingBoundaries(), "pendingBoundaries");
    }

    /// `keysOf`: each key equals `IStaking.keyAt`. Lens recomputes `lockEnd` with the same Windows library, so
    /// the test recomputes it independently (`bnd(g + 1 + M)`) instead of calling the function Lens uses.
    function test_keysOf() public view {
        (KeyInfo[] memory ks, uint256 next) = one.keysOf(VOTER, 0, 10);
        assertTrue(ks.length > 0, "precondition: has voted, key list non-empty");
        assertEq(next, 0, "next");
        for (uint256 j = 0; j < ks.length; ++j) {
            KeyRaw memory r = staking.keyAt(VOTER, uint32(j));
            assertEq(uint256(ks[j].g), uint256(r.g), "g");
            assertEq(ks[j].c, uint256(r.c), "c");
            assertEq(ks[j].W, uint256(r.W), "W");
            assertEq(ks[j].X, uint256(r.X), "X");
            assertTrue(ks[j].ready == r.ready, "ready");
            assertEq(
                uint256(ks[j].lockEnd),
                Windows.bnd(uint256(r.g) + 1 + Windows.PERIODS, staking.ORIGIN()),
                "lockEnd recomputed independently: bnd(g + 1 + M)"
            );
        }
        assertTrue(ks[0].c > 0, "precondition: committed amount nonzero");
        assertTrue(ks[0].ready, "precondition: classified and ready (W is only set then)");
        assertTrue(ks[0].W > 0, "precondition: voted correctly, W nonzero; otherwise the boost path is all zero");
    }

    /// `ballotState`: three values straight from `ballotRaw`, three times recomputed by Lens with Windows.
    function test_ballotState() public view {
        BallotInfo memory b = one.ballotState(VOTER, midB);
        BallotRaw memory r = staking.ballotRaw(VOTER, midB);
        assertEq(b.amount, uint256(r.amount), "amount");
        assertEq(uint256(b.state), uint256(r.state), "state");
        assertEq(uint256(b.R), uint256(r.R), "R");
        assertTrue(b.amount > 0 && b.R > 0, "precondition: this ballot exists");

        uint256 g = Windows.per(uint256(r.R), staking.ORIGIN());
        assertEq(uint256(b.boostStart), Windows.bnd(g + 1, staking.ORIGIN()), "boostStart");
        assertEq(uint256(b.boostEnd), Windows.bnd(g + 1 + Windows.PERIODS, staking.ORIGIN()), "boostEnd");
        assertEq(uint256(b.lockEnd), uint256(b.boostEnd), "lockEnd == bnd(g+1+M)");
        assertTrue(b.boostEnd > b.boostStart, "the boost window is non-empty");

        // Someone who never voted: all three values zero (the two cases differ)
        BallotInfo memory z = one.ballotState(BOB, midB);
        assertEq(z.amount, 0, "amount 0 for someone who never voted");
    }

    /// `classifyPending`: count and cursor. The fixture has classified everything, so the pending count is 0;
    /// the key list is checked to be non-empty so that the 0 is not just "no keys at all".
    function test_classifyPending() public view {
        (uint256 cnt, uint256 nk) = one.classifyPending(VOTER, 0, 10);
        assertEq(cnt, 0, "everything classified in the fixture: pending is 0");
        assertEq(nk, 0, "scanned to the end: cursor back to 0");
        // Non-degeneracy control: the key list is non-empty (otherwise "0 pending" only means there are no keys)
        PersonalRaw memory p = staking.personalRaw(VOTER);
        assertTrue(p.keyTail > 0, "precondition: key list non-empty, so a pending count of 0 means something");
    }

    /// `releaseState`: 12 fields for each of the two assets.
    function test_releaseState_all_fields() public view {
        ReleaseInfo memory ri = one.releaseState();
        _assertAsset(ri.a0, 0, "a0");
        _assertAsset(ri.a1, 1, "a1");
        assertTrue(ri.a0.injected > 0, "precondition: asset 0 really received an injection");
        assertTrue(ri.a1.injected > 0, "precondition: asset 1 too, so the two assets differ");
        assertTrue(ri.a0.injected != ri.a1.injected, "the two amounts differ, so a swap is caught");
    }

    function _assertAsset(AssetRelease memory v, uint256 i, string memory tag) internal view {
        AssetRaw memory r = staking.assetRaw(i);
        assertEq(v.asset, staking.ASSET(i), string.concat(tag, " asset"));
        assertEq(v.aCut, r.aCut, string.concat(tag, " aCut"));
        assertEq(v.carry, r.carry, string.concat(tag, " carry"));
        assertEq(v.relCut, r.relCut, string.concat(tag, " relCut"));
        assertEq(v.injected, r.injected, string.concat(tag, " injected"));
        assertEq(v.paidOut, r.paidOut, string.concat(tag, " paidOut"));
        assertEq(uint256(v.nInj), uint256(r.nInj), string.concat(tag, " nInj"));
        assertEq(uint256(v.nRec), uint256(r.nRec), string.concat(tag, " nRec"));
        assertEq(uint256(v.injIAct), uint256(r.injIAct), string.concat(tag, " injIAct"));
        assertEq(uint256(v.injIFull), uint256(r.injIFull), string.concat(tag, " injIFull"));
        assertEq(uint256(v.recIAct), uint256(r.recIAct), string.concat(tag, " recIAct"));
        assertEq(uint256(v.recIFull), uint256(r.recIFull), string.concat(tag, " recIFull"));
    }

    /// `votingCase`: all 12 fields.
    function test_votingCase() public view {
        VotingCaseInfo memory c = one.votingCase(midB);
        _votingCaseHead(c);
        _votingCaseTally(c);
    }

    function _votingCaseHead(VotingCaseInfo memory c) internal view {
        (uint40 E, uint8 n, uint40 st, bool opened, uint32 g) = voting.caseOf(midB);
        assertEq(uint256(c.E), uint256(E), "E");
        assertEq(uint256(c.n), uint256(n), "n");
        assertEq(uint256(c.startTime), uint256(st), "startTime");
        assertTrue(c.opened == opened, "opened");
        assertEq(uint256(c.g), uint256(g), "g");
        assertTrue(c.opened && c.g > 0, "precondition: the case really opened");
    }

    function _votingCaseTally(VotingCaseInfo memory c) internal view {
        (uint256 tv, bool tie, uint8 leader, uint96 committed, uint96 revealed) = voting.tallyOf(midB);
        assertEq(c.topVotes, tv, "topVotes");
        assertTrue(c.tie == tie, "tie");
        assertEq(uint256(c.leader), uint256(leader), "leader");
        assertEq(c.committed, uint256(committed), "committed");
        assertEq(c.revealed, uint256(revealed), "revealed");
        assertTrue(c.topVotes > 0 && c.revealed > 0, "precondition: read after reveal, so these are nonzero");

        (bool failed, uint8 winner) = voting.verdictOf(midB);
        assertTrue(c.failed == failed, "failed");
        assertEq(uint256(c.winner), uint256(winner), "winner");
    }

    /// `votingBallot`: four fields. `commitHash` comes from an independent source (SovereignVoting's own getter).
    function test_votingBallot() public view {
        VotingBallotInfo memory cb = one.votingBallot(midB, VOTER);
        (uint96 amt, bool rev, uint8 opt) = voting.ballotOf(midB, VOTER);
        assertEq(cb.amount, uint256(amt), "amount");
        assertTrue(cb.revealed == rev, "revealed");
        assertEq(uint256(cb.option), uint256(opt), "option");
        assertEq(cb.commitHash, voting.commitHashOf(midB, VOTER), "commitHash");
        assertTrue(cb.revealed && cb.amount > 0, "precondition: this ballot is revealed");
        assertTrue(cb.commitHash != bytes32(0), "commit hash nonzero");
    }

    /// `votingVotesPage`: each item equals `SovereignVoting.votesOf`, including Void index n.
    function test_votingVotesPage() public view {
        (, uint8 n,,,) = voting.caseOf(midB);
        (OptionVotes[] memory vp,) = one.votingVotesPage(midB, 0, 10);
        assertEq(vp.length, uint256(n) + 1, "n + 1 items (including Void)");
        bool sawVotes;
        for (uint8 k = 0; k < vp.length; ++k) {
            assertEq(uint256(vp[k].option), uint256(k), "ordered by index");
            assertEq(vp[k].votes, uint256(voting.votesOf(midB, k)), "each item equals SovereignVoting.votesOf");
            if (vp[k].votes > 0) sawVotes = true;
        }
        assertTrue(sawVotes, "precondition: at least one option has votes");
    }

    /// The four preview wrappers: field-for-field identical to the Staking revert data, decoded directly.
    function test_previews_match_staking_revert_payloads() public {
        // previewClaimReward
        {
            UnstakePreview memory dummy;
            dummy;
            bytes memory body =
                _revertPayload(abi.encodeWithSignature("previewClaim(address,uint32)", VOTER, type(uint32).max));
            (uint256 a0, uint256 a1, bool more, bool held) = abi.decode(body, (uint256, uint256, bool, bool));
            (uint256 b0, uint256 b1, bool m2, bool h2) = one.previewClaimReward(VOTER, type(uint32).max);
            assertEq(b0, a0, "amount0");
            assertEq(b1, a1, "amount1");
            assertTrue(m2 == more && h2 == held, "more / held");
            assertTrue(b0 > 0, "precondition: something to claim (otherwise both amounts are 0)");
        }
        // previewUnstake
        {
            bytes memory body =
                _revertPayload(abi.encodeWithSignature("previewUnstake(address,uint32)", VOTER, type(uint32).max));
            (uint256 stk_, uint256 free, uint256 lu, uint256 occ, uint256 lk, bool more, bool held) =
                abi.decode(body, (uint256, uint256, uint256, uint256, uint256, bool, bool));
            UnstakePreview memory u = one.previewUnstake(VOTER, type(uint32).max);
            assertEq(u.stake, stk_, "stake");
            assertEq(u.free, free, "free");
            assertEq(u.lockedUpper, lu, "lockedUpper");
            assertEq(u.occupied, occ, "occupied");
            assertEq(u.locked, lk, "locked");
            assertTrue(u.more == more && u.held == held, "more / held");
            assertEq(u.stake, u.free + u.lockedUpper, "stake == free + lockedUpper");
        }
        // previewBoost
        {
            bytes memory body = _revertPayload(abi.encodeWithSignature("previewBoost(address)", VOTER));
            (BoostKey[] memory keys, bool held, uint40 stopAt, uint256 tw, uint256 p0, uint256 p1) =
                abi.decode(body, (BoostKey[], bool, uint40, uint256, uint256, uint256));
            BoostPreview memory b = one.previewBoost(VOTER);
            assertEq(b.keys.length, keys.length, "key count");
            for (uint256 k = 0; k < keys.length; ++k) {
                assertEq(keccak256(abi.encode(b.keys[k])), keccak256(abi.encode(keys[k])), "per key, field by field");
            }
            assertTrue(b.held == held, "held");
            assertEq(uint256(b.stopAt), uint256(stopAt), "stopAt");
            assertEq(b.totalWeight, tw, "totalWeight");
            assertEq(b.poolOwed0, p0, "poolOwed0");
            assertEq(b.poolOwed1, p1, "poolOwed1");
            assertTrue(b.totalWeight > 0, "precondition: weight nonzero");
        }
    }

    /// `previewQuota`: Lens first reads `startTime` from `Markets.brief` and passes it down as `floorW`, so the
    /// authoritative reading must call Staking's four-argument version with the same startTime.
    function test_previewQuota() public {
        (,,, uint40 startTime) = markets.brief(midC);
        bytes memory body = _revertPayload(
            abi.encodeWithSignature(
                "previewQuota(address,uint256,uint40,uint32)", VOTER, midC, startTime, type(uint32).max
            )
        );
        (uint256 q, uint256 hist, uint256 stk_, uint256 used, uint256 prev, bool more, bool held) =
            abi.decode(body, (uint256, uint256, uint256, uint256, uint256, bool, bool));
        QuotaPreview memory v = one.previewQuota(VOTER, midC, type(uint32).max);
        assertEq(v.q, q, "q");
        assertEq(v.hist, hist, "hist");
        assertEq(v.stake, stk_, "stake");
        assertEq(v.used, used, "used");
        assertEq(v.prev, prev, "prev");
        assertTrue(v.more == more && v.held == held, "more / held");
        assertTrue(v.stake > 0, "precondition: has stake");
        assertTrue(v.hist > 0, "precondition: the balance 3 days earlier is nonzero, otherwise q is always 0");
        assertTrue(v.q > 0, "precondition: allowance remaining");
        assertEq(v.prev, 0, "no vote on midC");
        // `used == 0` is not a fixture gap: that ballot voted correctly and has been classified.
        // `_lockedQ` adds `c − X − W`, which is exactly 0 once ready with every vote correct (classification
        // releases the allowance).
        assertEq(v.used, 0, "voted correctly and classified: used allowance released");

        // The same voter on midB, where they did vote: `prev` should be that ballot's amount. Comparing two
        // markets gives the `prev` column two values (otherwise it is always 0 and a mis-copy goes unnoticed).
        (,,, uint40 st2) = markets.brief(midB);
        bytes memory body2 = _revertPayload(
            abi.encodeWithSignature("previewQuota(address,uint256,uint40,uint32)", VOTER, midB, st2, type(uint32).max)
        );
        (uint256 q2, uint256 h2, uint256 s2, uint256 u2, uint256 p2,,) =
            abi.decode(body2, (uint256, uint256, uint256, uint256, uint256, bool, bool));
        QuotaPreview memory v2 = one.previewQuota(VOTER, midB, type(uint32).max);
        assertEq(v2.q, q2, "q(midB)");
        assertEq(v2.hist, h2, "hist(midB)");
        assertEq(v2.stake, s2, "stake(midB)");
        assertEq(v2.used, u2, "used(midB)");
        assertEq(v2.prev, p2, "prev(midB)");
        assertEq(v2.prev, uint256(VOTE_AMT), "on midB, prev == that ballot's amount (nonzero)");
        assertTrue(v2.prev != v.prev, "prev differs between the two markets");
    }
}
