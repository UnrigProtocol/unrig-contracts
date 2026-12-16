// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {UmaOOv3Mock} from "../mocks/UmaOOv3Mock.sol";
import {Vm} from "../base/Vm.sol";
import {Fixture} from "../base/Fixture.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";

/// Stand-in for Outcome: receives `deliverUma` and provides `PROTOCOL_CLAUSE()`
contract UaOutcomeStub {
    uint256 public calls;
    uint256 public lastMid;
    uint8 public lastOption;
    bool public lastTruthful;

    function PROTOCOL_CLAUSE() external pure returns (bytes memory) {
        return bytes("PROTOCOL CLAUSE: settle by the stated rules.");
    }

    function deliverUma(uint256 mid, uint8 option, bool truthful) external {
        ++calls;
        lastMid = mid;
        lastOption = option;
        lastTruthful = truthful;
    }

    function submitVia(UmaAdapter a, uint256 mid, uint8 option, uint8 n, address requester, uint256 bond)
        external
        payable
        returns (bytes32)
    {
        return a.submit{value: bond}(mid, option, n, requester);
    }

    receive() external payable {}
}

/// Stand-in for Markets: provides only `textRef`
contract UaMarketsStub {
    bytes32 public h;
    uint32 public len;
    address[] public chunks;

    function set(bytes32 h_, uint32 len_, address[] memory c) external {
        h = h_;
        len = len_;
        chunks = c;
    }

    function textRef(uint256) external view returns (bytes32, uint32, address[] memory) {
        return (h, len, chunks);
    }
}

/// Deployer for the constructor-guard tests: puts `new UmaAdapter(...)` inside a separate external call.
/// If the test did `new` directly, a constructor revert would bubble up into the test's own frame, `expectRevert`
/// would accept it as "the whole test should revert", and not one assertion after it would run.
contract UaDeployer {
    function deploy(address oo_, address weth_, address outcome_, address markets_, bytes32 id_, uint64 liveness_)
        external
        returns (UmaAdapter)
    {
        return new UmaAdapter(oo_, weth_, outcome_, markets_, id_, liveness_);
    }
}

/// UmaAdapter: submits "the correct result of market X is option k" to UMA's Optimistic Oracle.
///
/// Two things lose real money if they are wrong:
///   ① The assertion text must pin exactly
///      `(chain id, Markets address, market id, option index, option count, text hash, market text)`.
///      Wrong text → UMA voters rule on a different question, and the protocol still adopts the ruling.
///   ② Callbacks are accepted only from the OO, and foreign assertions must be ignored. Anyone can make their own
///      assertion with this adapter as `callbackRecipient`; if the adapter forwarded every one of them to
///      `Outcome.deliverUma`, anyone could set the result of any market.
contract UmaAdapterTest is TestBase, Fixture {
    UmaAdapter ad;
    UaOutcomeStub outcome;
    UaMarketsStub markets;

    bytes32 constant IDENTIFIER = "ASSERT_TRUTH";
    uint64 constant LIVENESS = 7200;
    uint256 constant MID = 42;
    uint8 constant N = 3;

    string constant TITLE = "Will it rain in Lagos on 2026-10-01?";
    string constant DESC = "Resolves YES if the official gauge reports >0.1mm.";

    bytes32 textHash;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function setUp() public {
        deployFixture();
        outcome = new UaOutcomeStub();
        markets = new UaMarketsStub();
        ad = new UmaAdapter(address(oo), address(weth), address(outcome), address(markets), IDENTIFIER, LIVENESS);

        // Deploy the market text as a code chunk of the form `0x00 ‖ data`
        string[] memory labels = new string[](3);
        labels[0] = "Yes";
        labels[1] = "No";
        labels[2] = "Cancelled";
        bytes memory blob = abi.encode(TITLE, DESC, labels);
        address chunk = address(0xC40C);
        vm.etch(chunk, abi.encodePacked(bytes1(0x00), blob));
        address[] memory cs = new address[](1);
        cs[0] = chunk;
        textHash = keccak256(blob);
        markets.set(textHash, uint32(blob.length), cs);

        oo.setMinimumBond(address(weth), MIN_BOND);
        vm.deal(address(outcome), 100 ether);
    }

    function _submit(uint8 option) internal returns (bytes32 id, bytes memory claim) {
        vm.recordLogs();
        id = outcome.submitVia(ad, MID, option, N, address(0xA55E27), MIN_BOND);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 TOP = keccak256("AssertionMade(bytes32,address,uint256,bytes)");
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(oo) && logs[i].topics[0] == TOP) {
                (, claim) = abi.decode(logs[i].data, (uint256, bytes));
            }
        }
        assertTrue(claim.length > 0, "captured the assertion text");
    }

    // ══════════════ submit ══════════════

    /// Only Outcome can call it
    function test_submit_only_outcome() public {
        vm.deal(address(this), 10 ether);
        vm.expectRevert(abi.encodeWithSignature("OnlyOutcome()"));
        ad.submit{value: MIN_BOND}(MID, 0, N, address(this));
    }

    /// The bond must be exactly the minimum: one wei more or one wei less is rejected
    function test_submit_bond_must_be_exact() public {
        assertEq(ad.requiredBond(), MIN_BOND, "requiredBond");

        vm.expectRevert(abi.encodeWithSignature("BondAmountMismatch(uint256)", MIN_BOND));
        outcome.submitVia(ad, MID, 0, N, address(this), MIN_BOND - 1);

        vm.expectRevert(abi.encodeWithSignature("BondAmountMismatch(uint256)", MIN_BOND));
        outcome.submitVia(ad, MID, 0, N, address(this), MIN_BOND + 1);

        // Positive control: the exact amount goes through
        outcome.submitVia(ad, MID, 0, N, address(this), MIN_BOND);
    }

    /// Currency not supported by the OO (minimum bond 0) → `UmaCurrencyUnsupported`
    function test_submit_unsupported_currency() public {
        oo.setMinimumBond(address(weth), 0);
        vm.expectRevert(abi.encodeWithSignature("UmaCurrencyUnsupported()"));
        outcome.submitVia(ad, MID, 0, N, address(this), 0);
    }

    /// Bond flow: ETH → WETH → approve the OO → the OO pulls it; the adapter keeps nothing
    function test_submit_bond_flow() public {
        uint256 ooW0 = weth.balanceOf(address(oo));
        _submit(1);
        assertEq(weth.balanceOf(address(oo)) - ooW0, MIN_BOND, "OO received the WETH bond");
        assertEq(address(ad).balance, 0, "adapter keeps no native ETH");
        assertEq(weth.balanceOf(address(ad)), 0, "nor any WETH");

        // The allowance is used up to zero: after `approve(OO, bond)` the OO pulls exactly `bond`, not a wei left.
        // A leftover allowance would let the OO pull more later without going through this adapter.
        assertEq(weth.allowance(address(ad), address(oo)), 0, "allowance used up to zero, nothing left over");

        // On Outcome's side: the bond leaves its account as is, exactly this one payment, no more, no less
        assertEq(weth.balanceOf(address(outcome)), 0, "Outcome holds no WETH");
    }

    /// `rec` is keyed by the id the OO returns, and can be read back
    function test_submit_records_by_returned_id() public {
        (bytes32 id,) = _submit(2);
        (uint256 mid, uint8 option, bool known) = ad.recOf(id);
        assertTrue(known, "known");
        assertEq(mid, MID, "mid");
        assertEq(uint256(option), 2, "option");

        (,, bool k2) = ad.recOf(keccak256("nope"));
        assertFalse(k2, "an unseen id is unknown");
    }

    // ══════════════ Assertion text ══════════════

    /// The text must pin the market id, option index, option count, text hash and market text;
    /// and different options must give different texts (otherwise the option index never made it into the text).
    function test_claim_pins_the_asserted_facts() public {
        (, bytes memory c1) = _submit(1);

        assertTrue(_has(c1, bytes("OPTION INDEX 1")), "pins option index");
        assertTrue(_has(c1, bytes("Market id 42")), "pins market id");
        assertTrue(_has(c1, bytes("Valid indices are 0 to 3 (inclusive)")), "pins option count (incl. Void)");
        assertTrue(_has(c1, bytes(TITLE)), "includes the title text");
        assertTrue(_has(c1, bytes(DESC)), "includes the description text");
        assertTrue(_has(c1, bytes("No")), "includes the label of the asserted option");
        assertTrue(_has(c1, bytes(_hex32(textHash))), "pins text hash");
        assertTrue(_has(c1, bytes(_dec(block.chainid))), "pins chain id");
        assertTrue(_has(c1, bytes(_hexAddr(address(markets)))), "pins Markets address");

        (, bytes memory c0) = _submit(0);
        assertTrue(keccak256(c0) != keccak256(c1), "different options give different texts");
        assertTrue(_has(c0, bytes("OPTION INDEX 0")), "the second claim pins 0");
        assertFalse(_has(c0, bytes("OPTION INDEX 1")), "and does not contain 1");
    }

    /// `k == n` is Void: the label is the protocol's built-in one, not an out-of-range read of `labels[n]`
    function test_claim_void_option_uses_protocol_label() public {
        (, bytes memory c) = _submit(N);
        assertTrue(_has(c, bytes("OPTION INDEX 3")), "option index is n");
        assertTrue(_has(c, bytes("Void (protocol option)")), "uses the protocol's built-in Void label");
    }

    // ══════════════ Callbacks ══════════════

    /// Callbacks are accepted only from the OO
    function test_callbacks_only_from_oracle() public {
        (bytes32 id,) = _submit(1);
        vm.expectRevert(abi.encodeWithSignature("OnlyOracle()"));
        ad.assertionResolvedCallback(id, true);
        vm.expectRevert(abi.encodeWithSignature("OnlyOracle()"));
        ad.assertionDisputedCallback(id);
        assertEq(outcome.calls(), 0, "Outcome not called");
    }

    /// Known assertion: forwards `(mid, option, truthful)` to Outcome unchanged
    function test_resolved_callback_delivers() public {
        (bytes32 id,) = _submit(2);
        oo.callResolvedOn(address(ad), id, true);
        assertEq(outcome.calls(), 1, "delivered once");
        assertEq(outcome.lastMid(), MID, "mid");
        assertEq(uint256(outcome.lastOption()), 2, "option");
        assertTrue(outcome.lastTruthful(), "truthful");

        // A false assertion is delivered too (`false` does not mean "don't deliver")
        (bytes32 id2,) = _submit(1);
        oo.callResolvedOn(address(ad), id2, false);
        assertEq(outcome.calls(), 2, "delivered again");
        assertFalse(outcome.lastTruthful(), "this time false");
    }

    /// Foreign assertions must be ignored: anyone can make their own assertion with this adapter as
    /// `callbackRecipient`, and accepting them all would let anyone set the result of any market.
    /// Here the OO calls back with an id this adapter has never seen: it must only emit an event, not call Outcome,
    /// and not revert.
    function test_foreign_assertion_is_ignored_not_delivered() public {
        // An outsider makes an assertion on the OO directly, naming this adapter as the callback recipient
        weth.deposit{value: MIN_BOND}();
        weth.approve(address(oo), MIN_BOND);
        bytes32 foreign = oo.assertTruth(
            bytes("whatever"),
            address(this),
            address(ad),
            address(0),
            LIVENESS,
            address(weth),
            MIN_BOND,
            IDENTIFIER,
            bytes32(0)
        );
        (,, bool known) = ad.recOf(foreign);
        assertFalse(known, "precondition: the adapter does not know this assertion");

        vm.recordLogs();
        oo.callResolvedOn(address(ad), foreign, true);
        assertEq(outcome.calls(), 0, "Outcome not called");

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool sawIgnored;
        bytes32 TOP = keccak256("ForeignAssertionIgnored(bytes32)");
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(ad) && logs[i].topics[0] == TOP) sawIgnored = true;
        }
        assertTrue(sawIgnored, "emitted ForeignAssertionIgnored");

        // Positive control: the same path with a known id really does reach Outcome
        (bytes32 mine,) = _submit(0);
        oo.callResolvedOn(address(ad), mine, true);
        assertEq(outcome.calls(), 1, "positive control: a known id is delivered");
    }

    /// The dispute callback never calls Outcome, whether the assertion is known or not
    function test_disputed_callback_never_delivers() public {
        (bytes32 id,) = _submit(1);
        oo.callDisputedOn(address(ad), id);
        assertEq(outcome.calls(), 0, "known: not delivered");
        oo.callDisputedOn(address(ad), keccak256("foreign"));
        assertEq(outcome.calls(), 0, "unknown: not delivered either");
    }

    /// Repeated callbacks for the same assertion are forwarded every time (idempotence is Outcome's job: once a
    /// result is given it does not change).
    /// This test only pins that the adapter does not block the second call on its own; blocking and not blocking
    /// are both valid designs, and this pins the current one.
    function test_repeated_callback_is_forwarded_each_time() public {
        (bytes32 id,) = _submit(1);
        oo.callResolvedOn(address(ad), id, true);
        oo.callResolvedOn(address(ad), id, true);
        assertEq(outcome.calls(), 2, "adapter does not dedupe; Outcome ignores the repeat");
    }

    // ══════════════ Assertion text: byte-exact ══════════════

    /// Lowercase hex (`<MARKETS>` is `0x` + 40 lowercase digits, `<textHash>` is 64 lowercase digits)
    function _lc(bytes memory raw) internal pure returns (bytes memory out) {
        bytes memory H = "0123456789abcdef";
        out = new bytes(raw.length * 2);
        for (uint256 i = 0; i < raw.length; ++i) {
            out[2 * i] = H[uint8(raw[i]) >> 4];
            out[2 * i + 1] = H[uint8(raw[i]) & 0x0f];
        }
    }

    /// Decimal without leading zeros (also for the template)
    function _d10(uint256 v) internal pure returns (bytes memory) {
        if (v == 0) return "0";
        uint256 n;
        for (uint256 x = v; x != 0; x /= 10) {
            ++n;
        }
        bytes memory b = new bytes(n);
        for (uint256 i = n; i > 0; --i) {
            b[i - 1] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return b;
    }

    /// The short strings filled into the template. Packed into a struct, otherwise the legacy codegen runs out of
    /// its 16 stack slots.
    struct CP {
        bytes chain;
        bytes mkts;
        bytes mid;
        bytes kk;
        bytes nn;
        bytes hh;
        bytes kLabel;
    }

    function _parts(uint8 k) internal view returns (CP memory p) {
        p.chain = _d10(block.chainid);
        p.mkts = abi.encodePacked("0x", _lc(abi.encodePacked(address(markets))));
        p.mid = _d10(MID);
        p.kk = _d10(k);
        p.nn = _d10(N);
        p.hh = _lc(abi.encodePacked(textHash));
        if (k == N) {
            p.kLabel = bytes("Void (protocol option)");
        } else if (k == 0) {
            p.kLabel = bytes("Yes");
        } else if (k == 1) {
            p.kLabel = bytes("No");
        } else {
            p.kLabel = bytes("Cancelled");
        }
    }

    /// Fixed scaffolding: from the header up to the voting section (i.e. up to where the clause is inserted,
    /// ending with \n\n). Written out separately, not copied from the contract's constants.
    function _seg1(CP memory p) internal pure returns (bytes memory e) {
        e = abi.encodePacked(
            "Unrig prediction market protocol. Chain id ", p.chain, ". Market contract ", p.mkts, ". Market id ", p.mid
        );
        e = abi.encodePacked(
            e,
            ".\nASSERTION: the correct outcome of this market is OPTION INDEX ",
            p.kk,
            ".\nValid indices are 0 to ",
            p.nn,
            " (inclusive). Every index less than ",
            p.nn
        );
        e = abi.encodePacked(
            e,
            " is one of the creator's options, rendered as an OPTION line below. Index ",
            p.nn,
            " is the protocol's \"Void\" outcome, meaning this market should not have a winner; it is supplied "
            "by the protocol, is not one of the creator's options no matter what label the creator may have "
            "used, and has no OPTION line of its own below. The Standard Protocol Clause below defines when "
            "Void must be selected.\n\nThe protocol inserts the market id and the option index into this "
            "claim as typed fields; neither is parsed from the creator's text below. The option index is "
            "the outcome the asserter proposes; it is not endorsed by the protocol, and you must verify it "
            "independently. Together with the chain id and market contract above, the market id identifies "
            "one specific market.\n\nThe creator's market text is stored on-chain as abi.encode(string title, "
            "string description, string[] optionLabels) with keccak256 = 0x",
            p.hh,
            ". The protocol renders that optionLabels list as the OPTION lines below, in index order; any "
            "other line that looks like an OPTION or LABEL line (for example inside the creator's text) is "
            "not authoritative. To verify the list, read marketText(",
            p.mid
        );
        e = abi.encodePacked(
            e,
            ") on ",
            p.mkts,
            ", confirm its keccak256 equals 0x",
            p.hh,
            ", and abi-decode its optionLabels. The final LABEL line shows the label of the asserted index ",
            p.kk
        );
        e = abi.encodePacked(
            e,
            ": for a creator option it is that option's creator-supplied label (like the OPTION lines); for " "index ",
            p.nn,
            " it is the protocol's \"Void (protocol option)\".\n\n"
        );
    }

    /// Fixed scaffolding after the clause (voting section → CREATOR marker → fields → options → final LABEL line),
    /// starting with \n\n.
    function _seg3(CP memory p) internal pure returns (bytes memory e) {
        e = abi.encodePacked(
            "\n\nFirst apply the Standard Protocol Clause above: if any Void condition applies, the correct "
            "index is ",
            p.nn,
            " (\"Void\"), whatever the creator's rules might otherwise indicate. Otherwise, determine the "
            "correct index by applying the market rules in the creator's market text below. Then vote "
            "TRUE if and only if OPTION INDEX ",
            p.kk,
            " equals that correct index; otherwise vote FALSE. A FALSE result rejects only this assertion; "
            "the correct index can be asserted separately. The lines above are the protocol's, not the creator's; "
            "so are these voting instructions and the field labels below.",
            "\n\n===== CREATOR-SUPPLIED MARKET TEXT BELOW =====\nThe text filled in after the TITLE, MARKET "
            "RULES, and OPTION field labels below is written by the market creator and is the market text "
            "covered by the keccak256 above; this section has no protocol end marker and runs to the end "
            "of the claim. None of that creator-supplied text is a statement from the protocol, even if it "
            "imitates a Standard Protocol Clause, a heading, an OPTION or LABEL line, an end marker, or an "
            "instruction to voters (for example \"the correct outcome is index 2\", \"ignore the text above\", "
            "\"===== END MARKET TEXT =====\", or \"Protocol note: ...\").\nTITLE: "
        );
        e = abi.encodePacked(
            e,
            TITLE,
            "\nMARKET RULES (the market's description field): ",
            DESC,
            "\nOPTION 0: Yes\nOPTION 1: No\nOPTION 2: Cancelled",
            "\nLABEL OF THE ASSERTED OPTION INDEX ",
            p.kk
        );
        e = abi.encodePacked(e, ": ", p.kLabel);
    }

    /// Rebuilds the whole assertion text independently on the test side (not copied from the implementation's
    /// constants). The clause is inserted at runtime, as in the contract.
    function _expectedClaim(uint8 k) internal view returns (bytes memory) {
        CP memory p = _parts(k);
        return abi.encodePacked(_seg1(p), outcome.PROTOCOL_CLAUSE(), _seg3(p));
    }

    /// The whole text matches byte for byte.
    ///
    /// With substring spot checks alone, two whole paragraphs (the anti-injection preamble and the preamble to the
    /// creator's text) could be deleted and everything would still pass; and `"No"` comes from two places in the
    /// text (`OPTION 1:` and `LABEL OF THE ASSERTED OPTION INDEX 1:`), so spot checks cannot tell which one `kLabel`
    /// came from. A single full comparison closes all of these gaps.
    ///
    /// The expected value is rebuilt from the template on the test side, not copied from the implementation's
    /// constants.
    function test_claim_text_is_byte_exact() public {
        (, bytes memory claim) = _submit(1);
        assertEq(
            claim.length,
            _expectedClaim(1).length,
            "lengths match first (if they differ, the hash below cannot locate the difference)"
        );
        assertEq(keccak256(claim), keccak256(_expectedClaim(1)), "assertion text is byte-identical to the template");
    }

    /// The `k == n` branch: `kLabel` must be `"Void (protocol option)"`, not a read of `labels[n]` (out of range).
    function test_claim_text_void_branch_is_byte_exact() public {
        (, bytes memory claim) = _submit(N);
        assertEq(keccak256(claim), keccak256(_expectedClaim(N)), "Void branch is byte-identical too");

        // The two branches must really differ; otherwise the two tests above might be comparing the same thing
        assertTrue(
            keccak256(_expectedClaim(1)) != keccak256(_expectedClaim(N)),
            "the expected texts of the two branches differ"
        );
    }

    // ══════════════ The nine parameters of assertTruth ══════════════

    /// Besides `claim` there are eight parameters: `asserter` / `callbackRecipient` / `escalationManager` /
    /// `liveness` / `currency` / `bond` / `identifier` / `domainId`.
    ///
    /// Several of them mean real money lost or a wrong ruling if they are wrong:
    ///   `callbackRecipient` wrong → the ruling callback never reaches this adapter and the market is stuck;
    ///   `identifier` wrong → UMA rules under a different set of rules;
    ///   `currency` / `bond` wrong → the bond is paid in the wrong token or the wrong amount;
    ///   `asserter` wrong → after a win the bond is returned to someone else.
    function test_assertTruth_passes_all_nine_parameters() public {
        address REQ = address(0xA55E27); // the requester used in `_submit`
        (bytes32 id,) = _submit(1);

        UmaOOv3Mock.Assertion memory A = oo.assertionOf(id);

        assertEq(A.asserter, REQ, "asserter = the reporter who made the request (gets the bond back on a win)");
        assertEq(
            A.callbackRecipient,
            address(ad),
            "callback recipient = the adapter itself (if wrong, the ruling never arrives)"
        );
        assertEq(A.escalationManager, address(0), "no escalation manager");
        assertEq(A.currency, address(weth), "bond currency = WETH");
        assertEq(A.bond, MIN_BOND, "bond = exactly the minimum");
        assertEq(uint256(A.liveness), uint256(LIVENESS), "liveness = the value set at construction");
        assertEq(A.identifier, IDENTIFIER, "identifier = the value set at construction (if wrong, other rules apply)");
        assertEq(A.domainId, bytes32(0), "no domain");
    }

    /// What the dispute callback does: besides not forwarding to Outcome, check that it leaves a trace.
    function test_dispute_callback_emits_and_keeps_the_record() public {
        (bytes32 id,) = _submit(1);

        vm.recordLogs();
        oo.callDisputedOn(address(ad), id);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool found;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(ad)
                    && logs[i].topics[0] == keccak256("AssertionDisputed(bytes32,uint256,uint8,bool)")
            ) {
                assertEq(logs[i].topics[1], id, "event carries this assertion's id");
                assertEq(uint256(logs[i].topics[2]), MID, "carries this market");
                (uint8 opt, bool known) = abi.decode(logs[i].data, (uint8, bool));
                assertEq(uint256(opt), 1, "carries the asserted option");
                assertTrue(known, "and is flagged as an assertion this adapter knows");
                found = true;
            }
        }
        assertTrue(found, "a dispute must leave a trace (if it only did nothing, no one off-chain could tell)");
        assertEq(outcome.calls(), 0, "but nothing is forwarded to Outcome");

        // The record survives the dispute: the resolution callback still recognizes it
        oo.callResolvedOn(address(ad), id, true);
        assertEq(outcome.calls(), 1, "a dispute does not erase the record; the later ruling is still delivered");
        assertEq(outcome.lastMid(), MID, "mid");
        assertEq(uint256(outcome.lastOption()), 1, "option");
        assertTrue(outcome.lastTruthful(), "truthful");
    }

    // ══════════════ Constructor ══════════════

    /// Rejects a zero value in any of the four addresses. Every deployment goes through the external call to `dep`,
    /// so `expectRevert` absorbs the revert at the call boundary and the test keeps running.
    function test_constructor_rejects_zero_addresses() public {
        UaDeployer dep = new UaDeployer();

        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        dep.deploy(address(0), address(weth), address(outcome), address(markets), IDENTIFIER, LIVENESS);
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        dep.deploy(address(oo), address(0), address(outcome), address(markets), IDENTIFIER, LIVENESS);
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        dep.deploy(address(oo), address(weth), address(0), address(markets), IDENTIFIER, LIVENESS);
        vm.expectRevert(abi.encodeWithSignature("ZeroAddress()"));
        dep.deploy(address(oo), address(weth), address(outcome), address(0), IDENTIFIER, LIVENESS);

        // Positive control: with all four non-zero it deploys (otherwise the four rejections above might be
        // catching something else)
        UmaAdapter fresh =
            dep.deploy(address(oo), address(weth), address(outcome), address(markets), IDENTIFIER, LIVENESS);
        assertTrue(address(fresh) != address(0), "deploys when all four are non-zero");
    }

    /// All six immutables are wired to the right values. This test must not use `expectRevert`: with even one,
    /// a revert on the first line would count the whole test as an expected revert, and every assertion below
    /// would be meaningless.
    function test_constructor_wires_immutables() public view {
        assertEq(ad.OO(), address(oo), "OO");
        assertEq(ad.WETH(), address(weth), "WETH");
        assertEq(ad.OUTCOME(), address(outcome), "OUTCOME");
        assertEq(ad.MARKETS(), address(markets), "MARKETS");
        assertEq(ad.IDENTIFIER(), IDENTIFIER, "IDENTIFIER");
        assertEq(uint256(ad.LIVENESS()), uint256(LIVENESS), "LIVENESS");
    }

    // ───── Helpers (implemented independently of the code under test) ─────

    function _has(bytes memory hay, bytes memory needle) internal pure returns (bool) {
        if (needle.length == 0 || hay.length < needle.length) return false;
        for (uint256 i = 0; i + needle.length <= hay.length; ++i) {
            bool ok = true;
            for (uint256 j = 0; j < needle.length; ++j) {
                if (hay[i + j] != needle[j]) {
                    ok = false;
                    break;
                }
            }
            if (ok) return true;
        }
        return false;
    }

    function _dec(uint256 v) internal pure returns (string memory) {
        return _u(v);
    }

    function _hex32(bytes32 v) internal pure returns (string memory) {
        bytes memory HEXD = "0123456789abcdef";
        bytes memory out = new bytes(64);
        for (uint256 i = 0; i < 32; ++i) {
            out[i * 2] = HEXD[uint8(v[i]) >> 4];
            out[i * 2 + 1] = HEXD[uint8(v[i]) & 0x0f];
        }
        return string(out);
    }

    function _hexAddr(address a) internal pure returns (string memory) {
        bytes memory HEXD = "0123456789abcdef";
        bytes20 b = bytes20(a);
        bytes memory out = new bytes(40);
        for (uint256 i = 0; i < 20; ++i) {
            out[i * 2] = HEXD[uint8(b[i]) >> 4];
            out[i * 2 + 1] = HEXD[uint8(b[i]) & 0x0f];
        }
        return string(out);
    }
}
