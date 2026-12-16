// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Live} from "../base/Live.sol";
import {Vm} from "../base/Vm.sol";
import {PayIn, MarketMeta} from "../../src/interfaces/UnrigTypes.sol";
import {
    NewMarketsStopped,
    OptionCountOutOfRange,
    UnsupportedAsset,
    StartInPast,
    InvalidTimeRange,
    EmptyTitle,
    EmptyDescription,
    EmptyOptionLabel,
    ReservedOptionLabel,
    InvalidUtf8
} from "../../src/interfaces/UnrigErrors.sol";

/// Market creation entry point of `src/MarketFactory.sol` (WP Ch.3).
///
/// Approach (same as `_zwExp` in `test/unit/Settlement.t.sol`): every expected value in this file is written
/// from the whitepaper text: 150 / 50 / 100, 2 to 254, and the rule that the title and description written by the
/// creator are the market's only authoritative text. None is taken from a `src/` constant or another read path.
/// Specifically:
///   · money is measured as actual `stable.balanceOf` deltas, not as ledger fields in `marketView`;
///   · the three amounts are the `WP_*` literals in this file; there is no `import {CREATE_FEE, BOND}` and
///     no `Fixture.createFee()` / `bondAmount()` (both expose values from `src`);
///   · the preimage and hash are computed in the test with `abi.encode` and compared with the stored copy.
///
/// One assertion per test: a faulty implementation reverts at the first failing assertion and the rest never
/// run, so each of the three money movements and each success-path field has its own test.
/// Preconditions have their own tests: a precondition does not catch a defect, and mixed into a value test it
/// would make a degenerate fixture look like a wrong implementation.
///
/// Two kinds of test in this file:
///   · value / state assertions (the money tests, the success-path field tests, the three start-time tests,
///     the positive UTF-8 control): a failure prints the actual and expected values;
///   · revert-argument tests (the 17 `vm.expectRevert(...)` tests: option-count bounds, asset index, time
///     range, empty text, reserved Void labels, the four UTF-8 checks, the stop switch): a failure reads
///     `next call did not revert as expected` or
///     `Error != expected error: InvalidUtf8(1,0,0) != InvalidUtf8(2,0,0)`.
///     They check a specific custom error with its arguments, but they are not value assertions.
///
/// Four tests create through `_tryCreate`, which returns 0 instead of reverting. The two
/// `test_start_equal_to_now_*` tests and `test_valid_multibyte_text_is_accepted` use inputs that must be
/// accepted: called directly, a faulty implementation would fail as a bare revert, one step removed from the
/// wrong state it produces; `_tryCreate` moves the failure onto the `mid` / `creator` state assertions.
/// The reverse test, `test_one_second_before_now_is_rejected`, works the same way and asserts `mid == 0`.
contract MarketFactoryCreateTest is TestBase, Live {
    address constant CREATOR = address(0xC0FFEE);
    /// A `tx.origin` different from `CREATOR`.
    /// Markets are always created with `vm.prank(CREATOR, ORIGIN)`, so `msg.sender != tx.origin`: an implementation
    /// that sets `rec.creator = tx.origin` instead of `msg.sender` makes ORIGIN the creator instead of reverting,
    /// and the failure lands on the state assertion `creator == caller`.
    /// ORIGIN must be funded, because `registerMarket` collects the 150 from `r.creator`. Unfunded, that
    /// implementation would only fail with `panic: arithmetic underflow` and `assertEq` would never run.
    address constant ORIGIN = address(0x0819E1);
    uint256 constant T0 = 1_700_000_000;

    // ───── WP Ch.3, the three amounts: the creator pays 150 USDC to deploy a market; the 50 USDC creation
    //       fee goes to the Protocol Treasury at once and is non-refundable; the 100 USDC bond is locked in the market
    // Internally the protocol holds the stable asset as 18-decimal DAI (WP Ch.9: the protocol itself only ever holds
    // DAI and ETH; this fixture's STABLE is that token), hence e18.
    uint256 constant WP_TOTAL_PAY = 150e18;
    uint256 constant WP_FEE_TO_TREASURY = 50e18;
    uint256 constant WP_BOND_IN_MARKET = 100e18;

    // ───── WP Ch.3: each market has 2 to 254 options and is denominated in USDC or ETH ─────
    uint256 constant WP_MIN_OPTIONS = 2;
    uint256 constant WP_MAX_OPTIONS = 254;

    // ───── `Utf8Field` codes (the field reported in the revert) ─────
    uint8 constant F_TITLE = 0;
    uint8 constant F_DESCRIPTION = 1;
    uint8 constant F_OPTION_LABEL = 2;

    // The success path uses parameters that are all distinct and nonzero, so a mixed-up field cannot match by chance
    uint8 constant D_ASSET = 1; // the ETH-denominated leg
    uint8 constant D_N = 5;
    uint40 D_START;
    uint40 D_END;

    string constant TITLE = unicode"下个月会不会下雨";
    string constant DESC = unicode"以国家气象局公开发布的当月降水记录为唯一依据";

    // Both balances start nonzero: otherwise "the treasury gained 50" degenerates into "0 became 50" and the test
    // no longer measures a difference (asserted in `test_pre_both_purses_start_nonzero`)
    uint256 constant SEED_TREASURY = 7e18;
    uint256 constant SEED_MARKETS = 3e18;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(ORIGIN); // see ORIGIN: funded so a `creator = tx.origin` defect fails on the assertion, not an underflow
        stable.mint(TREASURY, SEED_TREASURY);
        stable.mint(address(markets), SEED_MARKETS);
        D_START = uint40(T0 + 3 days);
        D_END = uint40(T0 + 9 days);
    }

    // ═══════════════════ Preconditions (separate tests; they do not catch defects) ═══════════════════

    function test_pre_three_purses_are_distinct() public view {
        assertTrue(
            TREASURY != address(markets) && TREASURY != CREATOR && CREATOR != address(markets),
            "precondition: treasury, markets and creator are three distinct addresses"
        );
    }

    function test_pre_both_purses_start_nonzero() public view {
        assertTrue(
            stable.balanceOf(TREASURY) != 0 && stable.balanceOf(address(markets)) != 0,
            "precondition: both balances start nonzero, so the tests below measure a real difference, not 0 vs 0"
        );
    }

    function test_pre_creator_can_afford_two_markets() public view {
        assertGe(stable.balanceOf(CREATOR), 2 * WP_TOTAL_PAY, "precondition: creator can pay 150 twice");
    }

    function test_pre_gate_is_open_at_setup() public {
        uint256 mid = _createDefault();
        assertEq(mid, 1, "precondition: the gate is open after setUp and the first market can be created");
    }

    // ═══════════════════ 1. Payment and where the money goes (WP Ch.3) ═══════════════════
    // Measures actual balances: `stable.balanceOf` before and after.
    // Negative control: an implementation without the final `PayoutLib.send(STABLE, tr, FEE_CONST)` in
    // `Markets.registerMarket` must fail both `test_fee_50_goes_to_the_treasury` and
    // `test_bond_100_stays_in_the_market`, on the value assertions (not on a precondition or a panic).

    function test_fee_50_goes_to_the_treasury() public {
        uint256 b0 = stable.balanceOf(TREASURY);
        _createDefault();
        assertEq(
            stable.balanceOf(TREASURY) - b0,
            WP_FEE_TO_TREASURY,
            "WP Ch.3: the 50 creation fee goes to the Protocol Treasury at once"
        );
    }

    function test_bond_100_stays_in_the_market() public {
        uint256 b0 = stable.balanceOf(address(markets));
        _createDefault();
        assertEq(
            stable.balanceOf(address(markets)) - b0, WP_BOND_IN_MARKET, "WP Ch.3: the 100 bond is locked in the market"
        );
    }

    function test_creator_pays_150() public {
        uint256 b0 = stable.balanceOf(CREATOR);
        _createDefault();
        assertEq(b0 - stable.balanceOf(CREATOR), WP_TOTAL_PAY, "WP Ch.3: the creator pays 150");
    }

    function test_no_third_destination() public {
        uint256 c0 = stable.balanceOf(CREATOR);
        uint256 t0 = stable.balanceOf(TREASURY);
        uint256 m0 = stable.balanceOf(address(markets));
        _createDefault();
        assertEq(
            (stable.balanceOf(TREASURY) - t0) + (stable.balanceOf(address(markets)) - m0),
            c0 - stable.balanceOf(CREATOR),
            "WP Ch.3: the creator's payment goes only to the treasury and the market, nowhere else"
        );
    }

    /// The factory is stateless and holds no tokens: none of the 150 may stay in it.
    function test_factory_holds_no_stable() public {
        _createDefault();
        assertEq(stable.balanceOf(address(factory)), 0, "the factory holds no tokens");
    }

    /// WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)": the creator's 100 enters the bond pool when the
    /// market is created, as the pool's first share.
    function test_creator_bond_is_the_first_share() public {
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).bondEntries, 1, "the creator's bond is the first share of the bond pool");
    }

    // ═══════════════════ 2. Parameter checks: option count 2 to 254 (WP Ch.3) ═══════════════════

    function test_one_option_is_below_the_floor() public {
        vm.expectRevert(abi.encodeWithSelector(OptionCountOutOfRange.selector, WP_MIN_OPTIONS - 1));
        _createWithLabels(_labels(WP_MIN_OPTIONS - 1));
    }

    function test_two_options_is_the_floor_and_is_allowed() public {
        uint256 mid = _createWithLabels(_labels(WP_MIN_OPTIONS));
        assertEq(markets.marketView(mid).n, WP_MIN_OPTIONS, "WP Ch.3: 2 options is the lower bound and is allowed");
    }

    function test_options_is_the_ceiling_and_is_allowed() public {
        uint256 mid = _createWithLabels(_labels(WP_MAX_OPTIONS));
        assertEq(markets.marketView(mid).n, WP_MAX_OPTIONS, "WP Ch.3: 254 options is the upper bound and is allowed");
    }

    function test_options_is_above_the_ceiling() public {
        vm.expectRevert(abi.encodeWithSelector(OptionCountOutOfRange.selector, WP_MAX_OPTIONS + 1));
        _createWithLabels(_labels(WP_MAX_OPTIONS + 1));
    }

    // ═══════════════════ 3. Parameter checks: one of two settlement assets (WP Ch.3) ═══════════════════

    function test_asset_0_is_the_stable_leg() public {
        uint256 mid = _create(0, D_START, D_END, TITLE, DESC, _labels(D_N));
        assertEq(markets.marketView(mid).asset, address(stable), "WP Ch.3: index 0 is the USDC leg");
    }

    function test_asset_1_is_the_eth_leg() public {
        uint256 mid = _create(1, D_START, D_END, TITLE, DESC, _labels(D_N));
        assertEq(markets.marketView(mid).asset, address(weth), "WP Ch.3: index 1 is the ETH leg");
    }

    function test_asset_2_is_not_one_of_the_two() public {
        vm.expectRevert(abi.encodeWithSelector(UnsupportedAsset.selector, uint256(2)));
        _create(2, D_START, D_END, TITLE, DESC, _labels(D_N));
    }

    // ═══════════════════ 4. Parameter checks: time range ═══════════════════

    function test_start_in_the_past_reverts_with_both_timestamps() public {
        uint40 past = uint40(T0 - 1);
        vm.expectRevert(abi.encodeWithSelector(StartInPast.selector, uint256(past), uint256(T0)));
        _create(D_ASSET, past, D_END, TITLE, DESC, _labels(D_N));
    }

    function test_end_equal_to_start_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(InvalidTimeRange.selector, uint256(D_START), uint256(D_START)));
        _create(D_ASSET, D_START, D_START, TITLE, DESC, _labels(D_N));
    }

    function test_end_before_start_reverts() public {
        uint40 e = D_START - 1;
        vm.expectRevert(abi.encodeWithSelector(InvalidTimeRange.selector, uint256(D_START), uint256(e)));
        _create(D_ASSET, D_START, e, TITLE, DESC, _labels(D_N));
    }

    /// `startTime == block.timestamp` is a valid input and must be accepted.
    ///
    /// An implementation that rejects `startTime <= now` instead of `startTime < now` shows up elsewhere in the
    /// repo only as a dozen `setUp()` failures.
    ///
    /// So this test uses `_tryCreate`, and the failure lands on the value assertion "`mid` should be 1, not 0".
    function test_start_equal_to_now_is_accepted() public {
        uint40 sNow = uint40(block.timestamp);
        assertTrue(D_END > sNow, "precondition: end is after start, so this is not the time-range check");

        uint256 mid = _tryCreate(D_ASSET, sNow, D_END, TITLE, DESC, _labels(D_N));
        assertEq(mid, 1, "startTime == now must be accepted (0 = wrongly rejected by the check)");
    }

    /// Second half of the same rule: once accepted, the stored `startTime` must be exactly the current time.
    /// Separate from the test above, which only shows the input was not rejected; this one shows the stored value.
    function test_start_equal_to_now_is_stored_as_given() public {
        uint40 sNow = uint40(block.timestamp);
        uint256 mid = _tryCreate(D_ASSET, sNow, D_END, TITLE, DESC, _labels(D_N));
        assertEq(markets.marketView(mid).startTime, sNow, "a market that opens immediately stores startTime as given");
    }

    /// Reverse test: a `startTime` one second before now must be rejected.
    /// Together with the two tests above, this pins the cutoff to `now`, to the second.
    function test_one_second_before_now_is_rejected() public {
        uint40 sPast = uint40(block.timestamp - 1);
        uint256 mid = _tryCreate(D_ASSET, sPast, D_END, TITLE, DESC, _labels(D_N));
        assertEq(mid, 0, "a start before now must be rejected (nonzero = the check was loosened)");
    }

    // ══════════ 5. Empty text (WP Ch.3: title and description are the only authoritative text) ══════════

    function test_empty_title_reverts() public {
        vm.expectRevert(EmptyTitle.selector);
        _create(D_ASSET, D_START, D_END, "", DESC, _labels(D_N));
    }

    function test_empty_description_reverts() public {
        vm.expectRevert(EmptyDescription.selector);
        _create(D_ASSET, D_START, D_END, TITLE, "", _labels(D_N));
    }

    /// Checks the indexed error: the revert must say which option is empty, not merely revert
    function test_empty_option_label_reverts_with_its_index() public {
        string[] memory L = _labels(D_N);
        L[3] = "";
        vm.expectRevert(abi.encodeWithSelector(EmptyOptionLabel.selector, uint256(3)));
        _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    // ═════════ 5b. The creator may not use the protocol's reserved Void option label ═════════
    // Checks the indexed ReservedOptionLabel(index): the bare word "void" (equal after trimming leading and trailing
    // ASCII whitespace and folding A-Z to a-z) and the full protocol marker "void (protocol option)" are both
    // rejected. ASCII only; labels that look similar but are not equal are still accepted (no over-blocking).

    /// The bare word (here lowercase "void") is rejected, and the error names the option index.
    function test_reserved_void_bare_label_is_rejected() public {
        string[] memory L = _labels(D_N);
        L[1] = "void";
        vm.expectRevert(abi.encodeWithSelector(ReservedOptionLabel.selector, uint256(1)));
        _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    /// A label equal to "void" after trimming ASCII whitespace and case folding (here " VOID ") is also rejected.
    function test_reserved_void_label_case_and_trim_is_rejected() public {
        string[] memory L = _labels(D_N);
        L[2] = " VOID ";
        vm.expectRevert(abi.encodeWithSelector(ReservedOptionLabel.selector, uint256(2)));
        _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    /// The protocol's full reserved marker "Void (protocol option)" is rejected too (secondary; the bare word is
    /// the main case).
    function test_reserved_void_full_marker_is_rejected() public {
        string[] memory L = _labels(D_N);
        L[0] = "Void (protocol option)";
        vm.expectRevert(abi.encodeWithSelector(ReservedOptionLabel.selector, uint256(0)));
        _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    /// Labels that look like the reserved value but are not equal to it must be accepted (only ASCII "void" /
    /// "void (protocol option)" are blocked, not every word containing "void").
    /// Passes if createMarket does not revert.
    function test_near_void_labels_are_accepted() public {
        string[] memory L = _labels(D_N);
        L[1] = "Devoid";
        L[2] = "Avoid";
        L[3] = "Voidable";
        _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    // ═══════════════════ 6. Strict UTF-8 validation ═══════════════════
    // Checks each of the three arguments of `InvalidUtf8(field, index, offset)`: asserting only that the call
    // reverts would miss any change that gets field or offset wrong.

    function test_invalid_utf8_in_title_pins_field_and_offset() public {
        string memory bad = string(abi.encodePacked("ab", bytes1(0xFF))); // 0xF5 to 0xFF are not valid lead bytes
        vm.expectRevert(abi.encodeWithSelector(InvalidUtf8.selector, F_TITLE, uint256(0), uint256(2)));
        _create(D_ASSET, D_START, D_END, bad, DESC, _labels(D_N));
    }

    function test_invalid_utf8_in_description_pins_the_field_code() public {
        string memory bad = string(abi.encodePacked(bytes1(0xC0), bytes1(0xAF))); // overlong encoding of '/'
        vm.expectRevert(abi.encodeWithSelector(InvalidUtf8.selector, F_DESCRIPTION, uint256(0), uint256(0)));
        _create(D_ASSET, D_START, D_END, TITLE, bad, _labels(D_N));
    }

    /// The option-label branch must pin both field = 2 and index = which option
    function test_invalid_utf8_in_option_label_pins_the_index() public {
        string[] memory L = _labels(D_N);
        // 0xE0 0x80 0x80: overlong 3-byte sequence; after 0xE0 the second byte's lower bound is 0xA0, not 0x80
        L[2] = string(abi.encodePacked(bytes1(0xE0), bytes1(0x80), bytes1(0x80)));
        vm.expectRevert(abi.encodeWithSelector(InvalidUtf8.selector, F_OPTION_LABEL, uint256(2), uint256(0)));
        _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    /// Surrogate U+D800 (0xED 0xA0 0x80): after `0xED` the second byte's upper bound is 0x9F, not 0xBF
    function test_invalid_utf8_surrogate_is_rejected_in_title() public {
        string memory bad = string(abi.encodePacked(bytes1(0xED), bytes1(0xA0), bytes1(0x80)));
        vm.expectRevert(abi.encodeWithSelector(InvalidUtf8.selector, F_TITLE, uint256(0), uint256(0)));
        _create(D_ASSET, D_START, D_END, bad, DESC, _labels(D_N));
    }

    /// Positive control: valid multibyte Chinese text must pass. The four tests above only show that some bytes are
    /// rejected; without this one, an `_utf8` that reverts on any non-ASCII byte would still pass everything.
    ///
    /// Uses `_tryCreate`: an implementation that skips continuation bytes with `i += need`, or that inverts the
    /// version check's `!effective`, jams the whole path so every call reverts.
    /// Called directly, this test would fail as a bare revert, one step removed from the wrong state; with
    /// `_tryCreate` it fails on the `creator` state assertion (when rejected, mid = 0 and creator is the zero address).
    function test_valid_multibyte_text_is_accepted() public {
        uint256 mid = _tryCreateDefault();
        assertEq(
            uint256(uint160(markets.marketView(mid).creator)),
            uint256(uint160(CREATOR)),
            "valid Chinese title and description must be accepted (0 = wrongly rejected)"
        );
    }

    // ═══════════════════ 7. Stopping new markets from being created (WP Ch.9) ═══════════════════

    function test_gate_stopped_alone() public {
        vm.prank(OWNER);
        admin.setNewMarketsStopped(true);
        vm.expectRevert(NewMarketsStopped.selector);
        _createDefault();
    }

    /// The stop can be lifted; after that, new markets can be created again.
    function test_gate_stopped_can_be_lifted() public {
        vm.prank(OWNER);
        admin.setNewMarketsStopped(true);
        vm.prank(OWNER);
        admin.setNewMarketsStopped(false);
        uint256 mid = _createDefault();
        assertEq(mid, 1, "WP Ch.9: after the stop is lifted, new markets can be created again");
    }

    // ═══════════════════ 8. Success path: every field equals the input ═══════════════════

    /// `creator` is always `msg.sender`, never `tx.origin`.
    /// `_create` uses `vm.prank(CREATOR, ORIGIN)`; the two differ and both are funded, so an implementation that
    /// uses `tx.origin` here still creates the market, with ORIGIN as creator, and fails on the state assertion
    /// below (compared as `uint160` so the actual address is printed).
    function test_ok_creator_is_the_caller() public {
        uint256 mid = _createDefault();
        assertEq(
            uint256(uint160(markets.marketView(mid).creator)),
            uint256(uint160(CREATOR)),
            "creator = the calling msg.sender (not tx.origin)"
        );
    }

    function test_ok_asset_index_is_kept() public {
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).assetIdx, D_ASSET, "assetIdx stored as given");
    }

    function test_ok_start_time_is_kept() public {
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).startTime, D_START, "startTime stored as given");
    }

    function test_ok_end_time_is_kept() public {
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).endTime, D_END, "endTime stored as given");
    }

    function test_ok_option_count_is_kept() public {
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).n, D_N, "n stored as given");
    }

    function test_ok_created_at_is_the_block_timestamp() public {
        vm.warp(T0 + 111);
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).createdAt, T0 + 111, "createdAt = time of creation");
    }

    /// The preimage is built in the test: `abi.encode(title, description, optionLabels)`
    function test_ok_text_hash_is_keccak_of_the_preimage() public {
        string[] memory L = _labels(D_N);
        uint256 mid = _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
        assertEq(
            markets.marketView(mid).textHash,
            keccak256(abi.encode(TITLE, DESC, L)),
            "textHash = keccak256(abi.encode(title, description, option labels))"
        );
    }

    function test_ok_text_length_is_the_preimage_length() public {
        string[] memory L = _labels(D_N);
        uint256 mid = _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
        assertEq(
            markets.marketView(mid).textLength, abi.encode(TITLE, DESC, L).length, "textLength = preimage byte count"
        );
    }

    /// WP Ch.3, the only authoritative text: the copy stored on chain must read back byte for byte.
    /// Compared against the preimage built in the test, not against another on-chain read path.
    function test_ok_stored_text_round_trips_byte_for_byte() public {
        string[] memory L = _labels(D_N);
        uint256 mid = _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
        assertEq(
            keccak256(markets.marketText(mid)),
            keccak256(abi.encode(TITLE, DESC, L)),
            "WP Ch.3: the stored authoritative text is byte-identical to the preimage"
        );
    }

    /// Blind spot of the test above: the tail of `abi.encode` output is zero padding, so its last byte is 0
    /// anyway, and a chunking defect that drops the last byte still passes there.
    /// Here the last option label is exactly 32 bytes, so the preimage has no padding and its last byte is real data.
    function test_ok_tail_byte_of_the_text_is_stored() public {
        string[] memory L = new string[](WP_MIN_OPTIONS);
        L[0] = "A";
        L[1] = "0123456789abcdef0123456789abcde!"; // exactly 32 bytes
        uint256 mid = _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
        assertEq(
            keccak256(markets.marketText(mid)),
            keccak256(abi.encode(TITLE, DESC, L)),
            "the last byte of the preimage (not padding) is stored exactly"
        );
    }

    /// With the default parameters the text fits in one chunk; the 254-option preimage exceeds 24,575 bytes and is
    /// stored in two. Chunking errors (a cut off by one byte, a wrong last-chunk length) only show up here.
    function test_ok_multi_chunk_text_round_trips() public {
        string[] memory L = _labels(WP_MAX_OPTIONS);
        uint256 mid = _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
        assertEq(
            keccak256(markets.marketText(mid)),
            keccak256(abi.encode(TITLE, DESC, L)),
            "the 254-option preimage is byte-identical after being stored across chunks"
        );
    }

    /// 24,575 bytes per chunk. The 254-option preimage computes to 24,640 bytes and
    /// must be split into 2 chunks; the expected value is computed in the test (rounded up), not read from chain.
    function test_ok_chunk_count_follows_the_spec_split() public {
        string[] memory L = _labels(WP_MAX_OPTIONS);
        uint256 expected = (abi.encode(TITLE, DESC, L).length + 24_575 - 1) / 24_575;
        uint256 mid = _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
        assertEq(markets.marketView(mid).chunkCount, expected, unicode"chunk count = ⌈preimage bytes ÷ 24575⌉");
    }

    function test_ok_single_chunk_for_a_short_text() public {
        uint256 mid = _createDefault();
        assertEq(markets.marketView(mid).chunkCount, 1, "a short text fits in one chunk");
    }

    function test_ok_mid_starts_at_one_and_counts_up() public {
        _createDefault();
        uint256 second = _createDefault();
        assertEq(second, 2, "market ids start at 1 and go up by one");
    }

    function test_ok_market_count_tracks_the_mid() public {
        _createDefault();
        _createDefault();
        assertEq(markets.marketCount(), 2, "marketCount equals the last market id");
    }

    // ═══════════════════ Display metadata (icon, topic, region, tags, locales) ═══════════════════
    //
    // Only two things are checked: createMarket emits MarketMetadata with the inputs unchanged, and metadata touches
    // nothing the rules read (text hash, authoritative text).
    // Every expected value is a literal written in the test (the preimage is computed with abi.encode in the test,
    // and both topic0 values from the event signatures), never taken from src or another read path.
    // topicIndex / regionIndex are deliberately 200 and 237: the factory does not range-check them (out-of-range
    // values are handled by the display layer), so they must be accepted and emitted unchanged. The two values
    // differ from each other and neither is 255 (a common sentinel), so the tests can tell "emitted unchanged" from
    // "out-of-range values replaced with some fixed value", and can tell whether the two uint8 fields were swapped.

    function _meta() internal pure returns (MarketMeta memory m) {
        m.locale = "zh";
        m.topicIndex = 200;
        m.regionIndex = 237;
        m.locales = new bytes2[](2);
        m.locales[0] = "en";
        m.locales[1] = "ja";
        m.customTags = new string[](2);
        m.customTags[0] = "tag-a";
        m.customTags[1] = unicode"中文标签";
        m.iconCID = "bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi";
    }

    function test_meta_is_emitted_unchanged() public {
        MarketMeta memory m = _meta();
        vm.expectEmit(true, true, false, true, address(factory));
        emit MarketMetadata(1, CREATOR, m.locale, m.topicIndex, m.regionIndex, m.locales, m.customTags, m.iconCID);
        vm.prank(CREATOR, ORIGIN);
        factory.createMarket(D_ASSET, D_START, D_END, TITLE, DESC, _labels(D_N), PayIn.STABLE, m);
    }

    function test_meta_does_not_enter_the_authoritative_text() public {
        uint256 b = _createWithMeta();
        assertEq(
            keccak256(markets.marketText(b)),
            keccak256(abi.encode(TITLE, DESC, _labels(D_N))),
            "with metadata: the stored authoritative text is exactly the (title, description, options) preimage"
        );
    }

    // Each test below checks one more thing metadata must not change, one assertion per test:

    function test_meta_does_not_change_the_text_hash() public {
        uint256 b = _createWithMeta();
        assertEq(
            markets.marketView(b).textHash,
            keccak256(abi.encode(TITLE, DESC, _labels(D_N))),
            "with metadata: textHash is still the hash of (title, description, options) only"
        );
    }

    function test_meta_does_not_change_the_text_length() public {
        uint256 b = _createWithMeta();
        assertEq(
            uint256(markets.marketView(b).textLength),
            abi.encode(TITLE, DESC, _labels(D_N)).length,
            "with metadata: textLength is still the preimage length"
        );
    }

    function test_meta_does_not_change_the_chunk_count() public {
        uint256 b = _createWithMeta();
        assertEq(markets.marketView(b).chunkCount, 1, "with metadata: the default short text still fits in one chunk");
    }

    function test_meta_factory_writes_no_storage() public {
        vm.record();
        _createWithMeta();
        (, bytes32[] memory writes) = vm.accesses(address(factory));
        assertEq(
            writes.length,
            0,
            "creating with metadata: the factory writes none of its own storage slots (display data is not stored)"
        );
    }

    function test_meta_emitted_exactly_once() public {
        Vm.Log[] memory logs = _metaLogs();
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == META_TOPIC) ++n;
        }
        assertEq(n, 1, "exactly one MarketMetadata per createMarket call");
    }

    function test_meta_emitted_by_the_factory() public {
        Vm.Log[] memory logs = _metaLogs();
        address from;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == META_TOPIC) from = logs[i].emitter;
        }
        assertEq(from, address(factory), "MarketMetadata is emitted by the factory (MarketRegistered still by Markets)");
    }

    function test_meta_emitted_after_market_registered() public {
        Vm.Log[] memory logs = _metaLogs();
        uint256 iReg = type(uint256).max; // stays at max if not found, so the check fails
        uint256 iMeta = type(uint256).max;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == REG_TOPIC && logs[i].emitter == address(markets)) iReg = i;
            if (logs[i].topics[0] == META_TOPIC) iMeta = i;
        }
        assertTrue(
            iReg < iMeta && iMeta != type(uint256).max,
            "MarketMetadata is emitted after registerMarket succeeds: after Markets' MarketRegistered (both present)"
        );
    }

    /// Both topic0 values computed from the event signatures (not taken from src)
    bytes32 private constant META_TOPIC =
        keccak256("MarketMetadata(uint256,address,bytes2,uint8,uint8,bytes2[],string[],string)");
    bytes32 private constant REG_TOPIC =
        keccak256("MarketRegistered(uint256,address,address,uint40,uint40,uint8,bytes32,uint32)");

    function _createWithMeta() internal returns (uint256) {
        vm.prank(CREATOR, ORIGIN);
        return factory.createMarket(D_ASSET, D_START, D_END, TITLE, DESC, _labels(D_N), PayIn.STABLE, _meta());
    }

    /// Creates a market with metadata and returns all logs of that call
    function _metaLogs() internal returns (Vm.Log[] memory) {
        vm.recordLogs();
        _createWithMeta();
        return vm.getRecordedLogs();
    }

    /// Same signature as IMarketFactory.MarketMetadata, for vm.expectEmit
    event MarketMetadata(
        uint256 indexed mid,
        address indexed creator,
        bytes2 locale,
        uint8 topicIndex,
        uint8 regionIndex,
        bytes2[] locales,
        string[] customTags,
        string iconCID
    );

    // ═══════════════════ Fixture ═══════════════════

    function _noMeta() internal pure returns (MarketMeta memory m) {
        m.locales = new bytes2[](0);
        m.customTags = new string[](0);
    }

    function _createDefault() internal returns (uint256) {
        return _create(D_ASSET, D_START, D_END, TITLE, DESC, _labels(D_N));
    }

    function _createWithLabels(string[] memory L) internal returns (uint256) {
        return _create(D_ASSET, D_START, D_END, TITLE, DESC, L);
    }

    function _create(
        uint8 assetIdx,
        uint40 startTime,
        uint40 endTime,
        string memory title,
        string memory description,
        string[] memory L
    ) internal returns (uint256) {
        vm.prank(CREATOR, ORIGIN);
        return factory.createMarket(assetIdx, startTime, endTime, title, description, L, PayIn.STABLE, _noMeta());
    }

    /// Lenient variant: returns 0 when rejected, instead of failing the test on the revert.
    /// Only for tests whose input must be accepted: they should fail on a state assertion
    /// (`mid` or `creator` being zero), not on a revert selector.
    function _tryCreate(
        uint8 assetIdx,
        uint40 startTime,
        uint40 endTime,
        string memory title,
        string memory description,
        string[] memory L
    ) internal returns (uint256) {
        vm.prank(CREATOR, ORIGIN);
        try factory.createMarket(assetIdx, startTime, endTime, title, description, L, PayIn.STABLE, _noMeta()) returns (
            uint256 mid
        ) {
            return mid;
        } catch {
            return 0;
        }
    }

    function _tryCreateDefault() internal returns (uint256) {
        return _tryCreate(D_ASSET, D_START, D_END, TITLE, DESC, _labels(D_N));
    }

    function _labels(uint256 n) internal pure returns (string[] memory L) {
        L = new string[](n);
        for (uint256 i; i < n; ++i) {
            L[i] = string.concat("opt-", _dec(i));
        }
    }

    function _dec(uint256 v) private pure returns (string memory) {
        if (v == 0) return "0";
        bytes memory b = new bytes(3);
        uint256 len;
        while (v != 0) {
            b[len++] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        bytes memory out = new bytes(len);
        for (uint256 i; i < len; ++i) {
            out[i] = b[len - 1 - i];
        }
        return string(out);
    }
}
