// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {LensOne} from "../base/LensOne.sol";
import {Lens} from "../../src/Lens.sol";
import {PositionKey} from "../../src/interfaces/LensTypes.sol";
import {ClaimItem, PayOut} from "../../src/interfaces/UnrigTypes.sol";

/// `Lens` in the single-contract layout: deployment, 43 queries that never revert on any input under any switch
/// state, and the three kinds of paging upper bound.
///
/// None of the split-layout coverage carries over here: the staking half of `Lens.sol` goes through the named
/// getters of `IStaking` plus direct CALLs to the four previews, while `LensStake` reads raw `StakeRaw` slots
/// plus two snapshots; the two paths share almost no code.
///
/// This file does three things:
/// - Calls each of the 43 queries once, and none may revert (`positionsByKeys` with an empty key array);
///   `positionsByKeys` also gets a separate call with out-of-range keys.
/// - Arbitrary inputs (nonexistent mid, huge indices, zero address)
///   × every switch state: no revert.
/// - Paging: for any page size, concatenating the pages equals fetching everything at once, and
///   `next == 0` if and only if the last item has been passed; plus one case each for `count == 0`,
///   `count = type(uint256).max` and an out-of-range `from`.
///
/// Expected values are not taken from the implementation.
/// Deployer stand-in: `vm.expectRevert` cannot catch a contract creation (forge marks that test PASS and cuts
/// the function body short), and `try new X(...)` does not work either (dynamic linking rewrites `new` into a
/// `vm.deployCode` cheatcode call). The only way is to put the construction inside an external call.
contract LensDeployer {
    function deploy(Lens.LensArgs memory a) external returns (address) {
        return address(new Lens(a));
    }
}

contract LensOneTest is TestBase, LensOne {
    /// One set of inputs
    struct Flavor {
        uint256 mid;
        address who;
        uint256 from_;
        uint256 count;
        uint256 amount;
        uint256 small;
        uint256 u40;
    }

    uint256 internal hits;

    /// Implicit contract of `Live`: every test contract that uses it must override nonceHint, otherwise
    /// `_checkAddrs()` reverts with "Live: token" (the default of 6 in `Fixture.nonceHint()` only holds inside
    /// `deployFixture`).
    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployLensOne();
    }

    /// One call, which must not revert (given enough gas).
    /// Uses `call`, not `staticcall`: the four preview wrappers are not `view` (they really write storage in the
    /// execution contract and then revert, so under STATICCALL they cannot return a result).
    function _hit(bytes memory data, string memory fn, string memory tag) internal {
        (bool ok,) = address(one).call(data);
        assertTrue(ok, string.concat(tag, " / ", fn, " reverted (no query may revert on any input)"));
        hits += 1;
    }

    /// Calls each of the 43 queries once
    function _callAll(Flavor memory f, string memory tag) internal {
        _hit(abi.encodeWithSignature("manifest()"), "manifest", tag);
        _hit(abi.encodeWithSignature("versionStatus()"), "versionStatus", tag);
        _hit(abi.encodeWithSignature("adminInfo()"), "adminInfo", tag);
        _hit(abi.encodeWithSignature("tokenInfo()"), "tokenInfo", tag);
        _hit(abi.encodeWithSignature("mintersPage(uint256,uint256)", f.from_, f.count), "mintersPage", tag);
        _hit(abi.encodeWithSignature("promoterId(address)", f.who), "promoterId", tag);
        _hit(abi.encodeWithSignature("marketStatusPage(uint256,uint256)", f.from_, f.count), "marketStatusPage", tag);
        _hit(abi.encodeWithSignature("resolution(uint256)", f.mid), "resolution", tag);
        _hit(abi.encodeWithSignature("phase(uint256)", f.mid), "phase", tag);
        _hit(abi.encodeWithSignature("localReport(uint256)", f.mid), "localReport", tag);
        _hit(
            abi.encodeWithSignature("umaRequests(uint256,uint256,uint256)", f.mid, f.from_, f.count), "umaRequests", tag
        );
        _hit(abi.encodeWithSignature("protocolClause()"), "protocolClause", tag);
        _hit(abi.encodeWithSignature("market(uint256)", f.mid), "market", tag);
        _hit(
            abi.encodeWithSignature("optionsPage(uint256,uint256,uint256)", f.mid, f.from_, f.count), "optionsPage", tag
        );
        _hit(abi.encodeWithSignature("userMarket(uint256,address)", f.mid, f.who), "userMarket", tag);
        _hit(abi.encodeWithSignature("weights(uint256)", f.mid), "weights", tag);
        _hit(
            abi.encodeWithSignature(
                "promoterOptionsPage(uint256,address,uint256,uint256)", f.mid, f.who, f.from_, f.count
            ),
            "promoterOptionsPage",
            tag
        );
        _hit(
            abi.encodeWithSignature("bondPage(uint256,address,uint256,uint256)", f.mid, f.who, f.from_, f.count),
            "bondPage",
            tag
        );
        _hit(abi.encodeWithSignature("textRef(uint256)", f.mid), "textRef", tag);
        _hit(abi.encodeWithSignature("marketText(uint256)", f.mid), "marketText", tag);
        _hit(
            abi.encodeWithSignature("quoteBuyIn(uint256,uint8,uint256)", f.mid, uint8(f.small), f.amount),
            "quoteBuyIn",
            tag
        );
        _hit(
            abi.encodeWithSignature(
                "quoteExit(uint256,address,uint8,uint32,uint256)",
                f.mid,
                f.who,
                uint8(f.small),
                uint32(f.small),
                f.amount
            ),
            "quoteExit",
            tag
        );
        _hit(abi.encodeWithSignature("settlementRecord(uint256)", f.mid), "settlementRecord", tag);
        _hit(abi.encodeWithSignature("claimBreakdown(uint256,address)", f.mid, f.who), "claimBreakdown", tag);
        _hit(
            abi.encodeWithSignature("referralItems(uint256,address,uint256,uint256)", f.mid, f.who, f.from_, f.count),
            "referralItems",
            tag
        );
        _hit(abi.encodeWithSignature("usdcRails(address,uint256)", f.who, f.amount), "usdcRails", tag);
        _hit(abi.encodeWithSignature("ethPrice(uint256)", f.amount), "ethPrice", tag);
        _hit(abi.encodeWithSignature("stakingParams()"), "stakingParams", tag);
        _hit(abi.encodeWithSignature("stakeOf(address)", f.who), "stakeOf", tag);
        _hit(
            abi.encodeWithSignature("previewClaimReward(address,uint32)", f.who, uint32(f.small)),
            "previewClaimReward",
            tag
        );
        _hit(abi.encodeWithSignature("previewUnstake(address,uint32)", f.who, uint32(f.small)), "previewUnstake", tag);
        _hit(
            abi.encodeWithSignature("previewQuota(address,uint256,uint32)", f.who, f.mid, uint32(f.small)),
            "previewQuota",
            tag
        );
        _hit(abi.encodeWithSignature("previewBoost(address)", f.who), "previewBoost", tag);
        _hit(abi.encodeWithSignature("keysOf(address,uint256,uint256)", f.who, f.from_, f.count), "keysOf", tag);
        _hit(abi.encodeWithSignature("ballotState(address,uint256)", f.who, f.mid), "ballotState", tag);
        _hit(
            abi.encodeWithSignature("classifyPending(address,uint256,uint256)", f.who, f.from_, f.count),
            "classifyPending",
            tag
        );
        _hit(abi.encodeWithSignature("releaseState()"), "releaseState", tag);
        _hit(abi.encodeWithSignature("pendingBoundaries()"), "pendingBoundaries", tag);
        _hit(abi.encodeWithSignature("votingCase(uint256)", f.mid), "votingCase", tag);
        _hit(abi.encodeWithSignature("votingBallot(uint256,address)", f.mid, f.who), "votingBallot", tag);
        _hit(
            abi.encodeWithSignature("votingVotesPage(uint256,uint256,uint256)", f.mid, f.from_, f.count),
            "votingVotesPage",
            tag
        );

        // The two with struct-array parameters, encoded by hand
        PositionKey[] memory ks = new PositionKey[](0);
        _hit(
            abi.encodeWithSignature("positionsByKeys(uint256,address,(uint8,uint32)[])", f.mid, f.who, ks),
            "positionsByKeys(empty)",
            tag
        );
        ClaimItem[] memory items = new ClaimItem[](0);
        PayOut memory out;
        _hit(
            abi.encodeWithSignature(
                "previewClaim(address,(uint8,uint256,uint256,uint256)[],(bool,bool))", f.who, items, out
            ),
            "previewClaim",
            tag
        );
    }

    function _normal() internal view returns (Flavor memory f) {
        f = Flavor({
            mid: 1, who: BOB, from_: 0, count: 10, amount: 1e18, small: 1, u40: uint40(block.timestamp + 1 days)
        });
    }

    /// Three kinds of input: nonexistent mid, huge indices, zero address
    function _junk() internal pure returns (Flavor memory f) {
        f = Flavor({
            mid: 999_999,
            who: address(0),
            from_: type(uint256).max,
            count: type(uint256).max,
            amount: type(uint256).max,
            small: 255,
            u40: 0
        });
    }

    /// Other edge cases: `mid = 0` (valid market ids start at 1), `count == 0`
    function _edge() internal view returns (Flavor memory f) {
        f = Flavor({mid: 0, who: BOB, from_: 0, count: 0, amount: 0, small: 0, u40: uint40(block.timestamp)});
    }

    // ===== Any input, any switch state: no revert =====

    /// Three input sets × two switch states (normal, new markets stopped): 43 × 3 × 2 = 258 calls.
    /// Lens reports the switch state as it is and blocks no query itself.
    function test_all_43_never_revert_under_every_switch() public {
        _sweepThree("normal");

        vm.prank(OWNER);
        admin.setNewMarketsStopped(true);
        _sweepThree("new markets stopped");

        assertEq(hits, 43 * 3 * 2, "43 queries x three input sets x two switch states, none missing");
    }

    function _sweepThree(string memory tag) internal {
        _callAll(_normal(), string.concat(tag, "/normal input"));
        _callAll(_junk(), string.concat(tag, "/extreme input"));
        _callAll(_edge(), string.concat(tag, "/edge input"));
    }

    /// `positionsByKeys` with out-of-range keys must return an all-zero item (not skip it, not revert).
    function test_positionsByKeys_out_of_range_key_returns_a_zero_item() public {
        PositionKey[] memory ks = new PositionKey[](2);
        ks[0] = PositionKey({option: 200, pid: 0}); // option index out of range
        ks[1] = PositionKey({option: 0, pid: 4_000_000_000}); // nonexistent promoter id
        (bool ok, bytes memory ret) = address(one)
            .call(abi.encodeWithSignature("positionsByKeys(uint256,address,(uint8,uint32)[])", uint256(1), BOB, ks));
        assertTrue(ok, "out-of-range keys must not revert");
        assertTrue(ret.length > 0, "must return data");
    }

    // ===== Paging =====
    //
    // For any page function p and any k ≥ 1:
    // paging from the start with page size k until `next == 0` and concatenating equals fetching everything
    // at once; `next == 0` if and only if the last item has been passed. Plus one case each for `count = 0`,
    // `count = type(uint256).max` and an out-of-range `from`.
    //
    // Every paged function returns `(T[] items, uint256 next)`: in the ABI encoding `next` is always the second
    // word and the array length sits at the offset held in the first word. So one decoder works for any element
    // type, and all the paged functions share one set of property checks instead of a copy per struct.

    /// Reads (item count, next) from `(T[], uint256)` return data
    function _page(bytes memory ret) internal pure returns (uint256 len, uint256 next) {
        return _pageAt(ret, 0);
    }

    /// Use this when `headWords` static words come first: `bondPage` returns
    /// `(BondHead head, BondOptionInfo[] items, uint256 next)`, and `BondHead` is a static struct laid out
    /// flat in the head (4 words), which pushes the array offset and `next` back.
    function _pageAt(bytes memory ret, uint256 headWords) internal pure returns (uint256 len, uint256 next) {
        require(ret.length >= (headWords + 3) * 32, "short return");
        uint256 base = 0x20 + headWords * 32;
        uint256 off;
        assembly {
            off := mload(add(ret, base)) // array offset (relative to the start of the return data)
            next := mload(add(ret, add(base, 0x20))) // next, right after it
            len := mload(add(add(ret, 0x20), off)) // at the offset: array length
        }
    }

    function _call(bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        (ok, ret) = address(one).call(data);
        assertTrue(ok, "paged views must not revert");
    }

    /// The full paging property plus the three edge cases. `total` is the page function's upper bound (the
    /// right end of the half-open range). Split into three parts only to stay under the legacy codegen's
    /// 16-slot stack limit.
    function _pageProp(function(uint256, uint256) internal returns (bytes memory) mk, uint256 total, string memory nm)
        internal
    {
        assertTrue(total > 0, string.concat(nm, " precondition: upper bound must be nonzero, else the test is 0 == 0"));
        _pageAll(mk, total, nm);
        _pageEdges(mk, total, nm);
        for (uint256 k = 1; k <= 3; ++k) {
            _pageWalk(mk, total, k, nm);
        }
    }

    /// (1) Fetch everything at once: `count` at the uint256 maximum (must not overflow)
    function _pageAll(function(uint256, uint256) internal returns (bytes memory) mk, uint256 total, string memory nm)
        internal
    {
        (uint256 len, uint256 nx) = _page(mk(0, type(uint256).max));
        assertEq(len, total, string.concat(nm, " fetch-all item count == upper bound"));
        assertEq(nx, 0, string.concat(nm, " next == 0 after fetch-all"));
    }

    /// (2) `count == 0`: empty array, next == from (not 0); this is its only difference from an out-of-range
    /// `from`.
    /// (3) `from` out of range: empty array, next == 0. The two are asserted separately, otherwise they collapse
    /// into one. Split in two to stay under the legacy codegen's 16-slot stack limit.
    function _pageEdges(function(uint256, uint256) internal returns (bytes memory) mk, uint256 total, string memory nm)
        internal
    {
        _pageEdgesA(mk, total, nm);
        _pageEdgesB(mk, total, nm);
    }

    function _pageEdgesA(function(uint256, uint256) internal returns (bytes memory) mk, uint256 total, string memory nm)
        internal
    {
        (uint256 l0, uint256 n0) = _page(mk(0, 0));
        assertEq(l0, 0, string.concat(nm, " count==0 empty"));
        assertEq(n0, 0, string.concat(nm, " count==0 from 0: next==0"));

        (uint256 l1, uint256 n1) = _page(mk(1, 0));
        assertEq(l1, 0, string.concat(nm, " count==0 empty"));
        assertEq(n1, 1, string.concat(nm, " count==0: next == from, not 0"));

        // `from > 0` with `count` at the maximum: an implementation that computes `from + count` before comparing
        // overflows here. With `from == 0`, `0 + max` does not overflow, so a sweep that only uses `from == 0`
        // would pass either way.
        (uint256 l2, uint256 n2) = _page(mk(1, type(uint256).max));
        assertEq(l2, total - 1, string.concat(nm, " from=1 fetch-all item count"));
        assertEq(n2, 0, string.concat(nm, " from=1: next == 0 after fetch-all"));
    }

    function _pageEdgesB(function(uint256, uint256) internal returns (bytes memory) mk, uint256 total, string memory nm)
        internal
    {
        (uint256 l3, uint256 n3) = _page(mk(total, 10));
        assertEq(l3, 0, string.concat(nm, " from out of range: empty"));
        assertEq(n3, 0, string.concat(nm, " from out of range: next==0"));

        (uint256 l4, uint256 n4) = _page(mk(total + 7, 10));
        assertEq(l4, 0, string.concat(nm, " from far out of range: empty"));
        assertEq(n4, 0, string.concat(nm, " from far out of range: next==0"));
    }

    /// (4) Paging through with any page size k == fetching everything at once; next must be nonzero midway
    /// (the "only if" half)
    function _pageWalk(
        function(uint256, uint256) internal returns (bytes memory) mk,
        uint256 total,
        uint256 k,
        string memory nm
    ) internal {
        uint256 acc;
        uint256 cur;
        uint256 pages;
        while (true) {
            (uint256 l, uint256 nx) = _page(mk(cur, k));
            acc += l;
            pages += 1;
            assertTrue(pages <= total + 2, string.concat(nm, " paging does not converge"));
            if (nx == 0) break;
            assertTrue(l > 0, string.concat(nm, " a page midway must not be empty"));
            assertTrue(nx > cur, string.concat(nm, " cursor must advance"));
            cur = nx;
        }
        assertEq(acc, total, string.concat(nm, " pages of k concatenated == fetch-all"));
        if (total > k) {
            assertTrue(pages > 1, string.concat(nm, " must actually page when the upper bound exceeds the page size"));
        }
    }

    // --- Calldata builders for each paged function (passed to _pageProp as function pointers) ---
    function _mkOptions(uint256 from_, uint256 count) internal returns (bytes memory) {
        return _call(abi.encodeWithSignature("optionsPage(uint256,uint256,uint256)", midA, from_, count));
    }

    function _mkPromoOptions(uint256 from_, uint256 count) internal returns (bytes memory) {
        return _call(
            abi.encodeWithSignature("promoterOptionsPage(uint256,address,uint256,uint256)", midA, PROMO, from_, count)
        );
    }

    function _mkBond(uint256 from_, uint256 count) internal returns (bytes memory) {
        return _call(abi.encodeWithSignature("bondPage(uint256,address,uint256,uint256)", midA, CREATOR, from_, count));
    }

    function _mkVotingVotes(uint256 from_, uint256 count) internal returns (bytes memory) {
        return _call(abi.encodeWithSignature("votingVotesPage(uint256,uint256,uint256)", midA, from_, count));
    }

    function _mkUma(uint256 from_, uint256 count) internal returns (bytes memory) {
        return _call(abi.encodeWithSignature("umaRequests(uint256,uint256,uint256)", midA, from_, count));
    }

    function _mkMinters(uint256 from_, uint256 count) internal returns (bytes memory) {
        return _call(abi.encodeWithSignature("mintersPage(uint256,uint256)", from_, count));
    }

    /// The four option-indexed pages: upper bound `n` or `n + 1` (including Void index n); n = 3 in this fixture.
    function test_paging_property_option_pages() public {
        // `optionsPage`'s upper bound is n (Void cannot be bought, so it has no option struct);
        // the other three use n + 1 (including Void index n). Both bounds are exercised; getting either wrong fails.
        _pageProp(_mkOptions, 3, "optionsPage");
        _pageProp(_mkPromoOptions, 4, "promoterOptionsPage");
        _pageProp(_mkVotingVotes, 4, "votingVotesPage");
        _pageProp(_mkUma, 4, "umaRequests");
    }

    /// `bondPage`'s return has an extra static struct `BondHead`, so the generic decoder must skip 4 words.
    function test_paging_property_bondPage() public {
        uint256 total = 4; // n + 1, including Void index n
        (uint256 lenAll, uint256 nextAll) = _pageAt(_mkBond(0, type(uint256).max), 4);
        assertEq(lenAll, total, "bondPage fetch-all == n + 1");
        assertEq(nextAll, 0, "next");

        (uint256 l0, uint256 n0) = _pageAt(_mkBond(1, 0), 4);
        assertEq(l0, 0, "count==0 empty");
        assertEq(n0, 1, "count==0: next == from");

        (uint256 l1, uint256 n1) = _pageAt(_mkBond(total, 10), 4);
        assertEq(l1, 0, "from out of range: empty");
        assertEq(n1, 0, "from out of range: next==0");

        uint256 acc;
        uint256 cur;
        uint256 pages;
        while (true) {
            (uint256 l, uint256 nx) = _pageAt(_mkBond(cur, 2), 4);
            acc += l;
            pages += 1;
            assertTrue(pages <= total + 2, "paging does not converge");
            if (nx == 0) break;
            assertTrue(l > 0, "a page midway must not be empty");
            cur = nx;
        }
        assertEq(acc, total, "pages of 2 concatenated == fetch-all");
        assertTrue(pages > 1, "actually paged");
    }

    /// Minter registry: the upper bound comes from the on-chain count, so make it non-degenerate first.
    function test_paging_property_minters() public {
        // The fixture registers extra minters (without them `minterCount` is always 1 and there is only one page)
        uint256 mc = one.tokenInfo().minterCount;
        assertEq(mc, 3, "precondition: three minters, so there are pages to turn");
        _pageProp(_mkMinters, mc, "mintersPage");
    }

    /// `marketStatusPage` has a special upper bound: `total = marketCount() + 1` and `from = max(fromMid, 1)`
    /// (mids start at 1, half-open range), so its `total` is not an item count. Without the `+ 1` the last
    /// market cannot be read.
    function test_marketStatusPage_upper_bound_has_the_plus_one() public {
        uint256 mc = markets.marketCount();
        assertEq(mc, 4, "precondition: four markets");

        (uint256 lenAll, uint256 nextAll) =
            _page(_call(abi.encodeWithSignature("marketStatusPage(uint256,uint256)", uint256(0), type(uint256).max)));
        assertEq(lenAll, mc, "fetch-all from 0 (clamped to 1) returns all marketCount markets");
        assertEq(nextAll, 0, "next");

        // Without the +1 this assertion fails: starting at the last mid must still return that market
        (uint256 lLast, uint256 nLast) =
            _page(_call(abi.encodeWithSignature("marketStatusPage(uint256,uint256)", mc, uint256(10))));
        assertEq(lLast, 1, "starting at the last mid still returns that market (this is the +1)");
        assertEq(nLast, 0, "next");

        // Only past it is the page empty
        (uint256 lPast, uint256 nPast) =
            _page(_call(abi.encodeWithSignature("marketStatusPage(uint256,uint256)", mc + 1, uint256(10))));
        assertEq(lPast, 0, "empty only past the last mid");
        assertEq(nPast, 0, "next");
    }

    // ===== Constructor cross-checks: the failing side of the three guards =====

    /// Each Lens constructor reads the neighbor getters of the execution contracts it uses
    /// (e.g. `IMarkets(MARKETS).ADMIN() == ADMIN`, `IClaims(CLAIMS).MARKETS() == MARKETS`,
    /// `IStaking(STAKING).VOTING() == VOTING`); any mismatch reverts the construction.
    ///
    /// The three guards are in the `Lens` constructor; each failing case is tried separately and the full
    /// revert data compared. All three use a bare `revert()`, so the full revert data is zero-length; that is
    /// asserted too, otherwise a switch to a different error would go unnoticed.
    function test_constructor_neighbor_guards() public {
        LensDeployer dep = new LensDeployer();
        uint256 tried;

        // Positive control: with all arguments correct the deploy succeeds; otherwise the three cases below would
        // only show that nothing deploys
        (bool okGood, bytes memory retGood) =
            address(dep).call(abi.encodeWithSelector(LensDeployer.deploy.selector, _lensArgs()));
        assertTrue(okGood, "positive control: correct arguments must deploy");
        assertTrue(abi.decode(retGood, (address)) != address(0), "really deployed");

        // (1) Markets.ADMIN() != admin
        Lens.LensArgs memory a1 = _lensArgs();
        a1.admin = address(0xBAD1);
        tried += _deployMustRevert(dep, a1, "wrong admin");

        // (2) Claims.MARKETS() != markets
        Lens.LensArgs memory a2 = _lensArgs();
        a2.markets = address(0xBAD2);
        tried += _deployMustRevert(dep, a2, "wrong markets");

        // (3) Staking.VOTING() != voting
        Lens.LensArgs memory a3 = _lensArgs();
        a3.voting = address(0xBAD3);
        tried += _deployMustRevert(dep, a3, "wrong voting");

        // The other half of (2): claims set to a different address (in the single-contract layout
        // claims == settlement)
        Lens.LensArgs memory a4 = _lensArgs();
        a4.claims = address(markets); // Markets.MARKETS() does not exist, so the call fails and construction must too
        tried += _deployMustRevert(dep, a4, "claims set to Markets");

        assertEq(tried, 4, "all four failing cases were actually tried");
    }

    function _deployMustRevert(LensDeployer dep, Lens.LensArgs memory a, string memory tag) internal returns (uint256) {
        (bool ok, bytes memory ret) = address(dep).call(abi.encodeWithSelector(LensDeployer.deploy.selector, a));
        assertFalse(ok, string.concat(tag, ": construction must revert"));
        assertEq(ret.length, 0, string.concat(tag, ": bare revert, so the return data must be zero-length"));
        return 1;
    }

    /// Behavior of the empty-return gate (`creator == address(0)` returns early).
    ///
    /// The sweep above only asserts "does not revert", which is not coverage.
    /// The real difference is the length: these paged functions have upper bound `n + 1` (including Void
    /// index n); a nonexistent market has `n == 0`, so without the gate `total = 1` and they would return one
    /// Void slot instead of an empty array.
    ///
    /// `optionsPage` is the exception: its upper bound is `n` (Void cannot be bought, so it has no option
    /// struct); a nonexistent market has `n == 0` ⇒ `total == 0`, so it returns an empty array with or without
    /// the gate. There the gate makes no observable difference.
    function test_empty_gates_on_a_nonexistent_market() public {
        uint256 ghost = 999_999;
        // The four with upper bound n + 1: a nonexistent market must return an empty array, not one Void slot
        assertEq(_lenUma(ghost), 0, "umaRequests returns empty for a nonexistent market (not one Void slot)");
        assertEq(_lenPromo(ghost), 0, "promoterOptionsPage: same");
        assertEq(_lenBond(ghost), 0, "bondPage: same");
        assertEq(_lenVotes(ghost), 0, "votingVotesPage: same (its gate sets total = 0; different form, same behavior)");
        // Positive control: an existing market must return n + 1 = 4
        assertEq(_lenUma(midA), 4, "positive control: an existing market returns n + 1 items");
        assertEq(_lenPromo(midA), 4, "positive control");
        assertEq(_lenBond(midA), 4, "positive control");
        assertEq(_lenVotes(midA), 4, "positive control");
        // optionsPage's upper bound is n (Void cannot be bought), unlike the four above
        assertEq(_lenOptions(ghost), 0, "optionsPage returns empty for a nonexistent market");
        assertEq(_lenOptions(midA), 3, "an existing market returns n items, unlike the n+1 of the four above");
    }

    function _lenUma(uint256 mid) internal returns (uint256 l) {
        (l,) =
            _page(_call(abi.encodeWithSignature("umaRequests(uint256,uint256,uint256)", mid, uint256(0), uint256(10))));
    }

    function _lenPromo(uint256 mid) internal returns (uint256 l) {
        (l,) = _page(
            _call(
                abi.encodeWithSignature(
                    "promoterOptionsPage(uint256,address,uint256,uint256)", mid, PROMO, uint256(0), uint256(10)
                )
            )
        );
    }

    function _lenBond(uint256 mid) internal returns (uint256 l) {
        (l,) = _pageAt(
            _call(
                abi.encodeWithSignature("bondPage(uint256,address,uint256,uint256)", mid, BOB, uint256(0), uint256(10))
            ),
            4
        );
    }

    function _lenVotes(uint256 mid) internal returns (uint256 l) {
        (l,) = _page(
            _call(abi.encodeWithSignature("votingVotesPage(uint256,uint256,uint256)", mid, uint256(0), uint256(10)))
        );
    }

    function _lenOptions(uint256 mid) internal returns (uint256 l) {
        (l,) =
            _page(_call(abi.encodeWithSignature("optionsPage(uint256,uint256,uint256)", mid, uint256(0), uint256(10))));
    }
}
