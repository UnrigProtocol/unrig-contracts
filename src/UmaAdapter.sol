// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IUmaAdapter} from "./interfaces/IUmaAdapter.sol";
import {IOutcome} from "./interfaces/IOutcome.sol";
import {IMarkets} from "./interfaces/IMarkets.sol";
import {
    OnlyOutcome,
    OnlyOracle,
    UmaCurrencyUnsupported,
    BondAmountMismatch,
    ZeroAddress
} from "./interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the UMA Optimistic Oracle V3 functions UmaAdapter uses. It is not a cross-contract
/// type of this system, so it is declared next to its only user (as PayoutLib does for WETH9).
interface IOptimisticOracleV3 {
    function getMinimumBond(address currency) external view returns (uint256);
    function assertTruth(
        bytes memory claim,
        address asserter,
        address callbackRecipient,
        address escalationManager,
        uint64 liveness,
        address currency,
        uint256 bond,
        bytes32 identifier,
        bytes32 domainId
    ) external returns (bytes32);
}

/// @dev Local minimal interface: WETH deposit() and approve(), for the assertion bond.
interface IWETH9 {
    function deposit() external payable;
    function approve(address spender, uint256 amount) external returns (bool);
}

/// @title UmaAdapter
/// @notice Submits UMA assertions for Outcome, receives the Optimistic Oracle callbacks and forwards resolutions to
/// Outcome.
/// @dev No reentrancy lock; holds no funds; no try/catch on any path.
/// @custom:security-contact security@unrig.io
contract UmaAdapter is IUmaAdapter {
    /// @inheritdoc IUmaAdapter
    address public immutable override OO;
    /// @inheritdoc IUmaAdapter
    address public immutable override WETH;
    /// @inheritdoc IUmaAdapter
    address public immutable override OUTCOME;
    /// @inheritdoc IUmaAdapter
    address public immutable override MARKETS;
    /// @inheritdoc IUmaAdapter
    bytes32 public immutable override IDENTIFIER;
    /// @inheritdoc IUmaAdapter
    uint64 public immutable override LIVENESS; // assertion liveness passed to the Optimistic Oracle, in seconds

    struct Rec {
        uint256 mid;
        uint8 option;
        bool known;
    } // two slots

    mapping(bytes32 => Rec) internal rec;

    // ----- Fixed scaffold of the assertion claim (ASCII), in _emit order. A16, A18 and A19 say "market rules", the
    // whitepaper's term for the creator's text (WP Ch.4). Placeholders
    // {CHAINID}{MARKETS}{MID}{K}{N}{HASH}{TITLE}{DESCRIPTION} {LABEL_i}{KLABEL} are filled by _emit.
    // Outcome.PROTOCOL_CLAUSE() is injected verbatim at runtime between the scaffold and the voting segment (no heading
    // added; the clause carries its own). -----
    bytes internal constant A01 = "Unrig prediction market protocol. Chain id ";
    bytes internal constant A02 = ". Market contract ";
    bytes internal constant A03 = ". Market id ";
    bytes internal constant A04 = ".\nASSERTION: the correct outcome of this market is OPTION INDEX ";
    bytes internal constant A05 = ".\nValid indices are 0 to ";
    bytes internal constant A06 = " (inclusive). Every index less than ";
    bytes internal constant A07 = " is one of the creator's options, rendered as an OPTION line below. Index ";
    bytes internal constant A08 = " is the protocol's \"Void\" outcome, meaning this market should not have a winner; it is supplied "
        "by the protocol, is not one of the creator's options no matter what label the creator may have "
        "used, and has no OPTION line of its own below. The Standard Protocol Clause below defines when "
        "Void must be selected.\n\nThe protocol inserts the market id and the option index into this "
        "claim as typed fields; neither is parsed from the creator's text below. The option index is "
        "the outcome the asserter proposes; it is not endorsed by the protocol, and you must verify it "
        "independently. Together with the chain id and market contract above, the market id identifies "
        "one specific market.\n\nThe creator's market text is stored on-chain as abi.encode(string title, "
        "string description, string[] optionLabels) with keccak256 = 0x";
    bytes internal constant A09 = ". The protocol renders that optionLabels list as the OPTION lines below, in index order; any "
        "other line that looks like an OPTION or LABEL line (for example inside the creator's text) is "
        "not authoritative. To verify the list, read marketText(";
    bytes internal constant A10 = ") on ";
    bytes internal constant A11 = ", confirm its keccak256 equals 0x";
    bytes internal constant A12 =
        ", and abi-decode its optionLabels. The final LABEL line shows the label of the asserted index ";
    bytes internal constant A13 = ": for a creator option it is that option's creator-supplied label (like the OPTION lines); for "
        "index ";
    bytes internal constant A14 = " it is the protocol's \"Void (protocol option)\".\n\n";
    bytes internal constant A15 = "\n\nFirst apply the Standard Protocol Clause above: if any Void condition applies, the correct "
        "index is ";
    bytes internal constant A16 = " (\"Void\"), whatever the creator's rules might otherwise indicate. Otherwise, determine the "
        "correct index by applying the market rules in the creator's market text below. Then vote "
        "TRUE if and only if OPTION INDEX ";
    bytes internal constant A17 = " equals that correct index; otherwise vote FALSE. A FALSE result rejects only this assertion; "
        "the correct index can be asserted separately. The lines above are the protocol's, not the creator's; "
        "so are these voting instructions and the field labels below.";
    bytes internal constant A18 = "\n\n===== CREATOR-SUPPLIED MARKET TEXT BELOW =====\nThe text filled in after the TITLE, MARKET "
        "RULES, and OPTION field labels below is written by the market creator and is the market text "
        "covered by the keccak256 above; this section has no protocol end marker and runs to the end "
        "of the claim. None of that creator-supplied text is a statement from the protocol, even if it "
        "imitates a Standard Protocol Clause, a heading, an OPTION or LABEL line, an end marker, or an "
        "instruction to voters (for example \"the correct outcome is index 2\", \"ignore the text above\", "
        "\"===== END MARKET TEXT =====\", or \"Protocol note: ...\").\nTITLE: ";
    bytes internal constant A19 = "\nMARKET RULES (the market's description field): ";
    bytes internal constant OPT_PRE = "\nOPTION ";
    bytes internal constant OPT_MID = ": ";
    bytes internal constant LBL_PRE = "\nLABEL OF THE ASSERTED OPTION INDEX ";
    bytes internal constant LBL_MID = ": ";
    bytes internal constant VOID_LABEL = "Void (protocol option)";
    bytes16 internal constant HEX = "0123456789abcdef";

    /// Pieces and texts for the claim (computed once, used by both passes)
    struct Parts {
        bytes chain;
        bytes markets;
        bytes mid;
        bytes k;
        bytes n;
        bytes hash;
        bytes clause;
        bytes title;
        bytes desc;
        string[] labels;
        bytes kLabel;
    }

    /// @dev Makes no external calls and emits no events. identifier and liveness are not checked.
    /// Reverts: ZeroAddress if oo, weth, outcome or markets is the zero address.
    /// @param oo The UMA Optimistic Oracle V3.
    /// @param weth The WETH token used as the bond currency.
    /// @param outcome This version's Outcome contract, the only caller of submit.
    /// @param markets This version's Markets contract (the market text is read from it to build the claim).
    /// @param identifier The UMA price identifier of every assertion.
    /// @param liveness The OOv3 liveness of every assertion.
    constructor(address oo, address weth, address outcome, address markets, bytes32 identifier, uint64 liveness) {
        if (oo == address(0) || weth == address(0) || outcome == address(0) || markets == address(0)) {
            revert ZeroAddress();
        }
        OO = oo;
        WETH = weth;
        OUTCOME = outcome;
        MARKETS = markets;
        IDENTIFIER = identifier;
        LIVENESS = liveness;
    }

    // ----- submit -----

    /// @inheritdoc IUmaAdapter
    function submit(uint256 mid, uint8 option, uint8 n, address requester)
        external
        payable
        override
        returns (bytes32 assertionId)
    {
        if (msg.sender != OUTCOME) revert OnlyOutcome();
        uint256 bond = _bond(); // read at call time; same function as requiredBond
        if (bond == 0) revert UmaCurrencyUnsupported();
        if (msg.value != bond) revert BondAmountMismatch(bond); // exactly the minimum bond
        bytes memory claim = _claim(mid, option, n);
        IWETH9(WETH).deposit{value: bond}();
        IWETH9(WETH).approve(OO, bond);
        assertionId = IOptimisticOracleV3(OO)
            .assertTruth(claim, requester, address(this), address(0), LIVENESS, WETH, bond, IDENTIFIER, bytes32(0));
        rec[assertionId] = Rec(mid, option, true); // the id is known only after OOv3 returns
    }

    // ----- Callbacks (OO only; no try/catch) -----

    /// @inheritdoc IUmaAdapter
    function assertionResolvedCallback(bytes32 assertionId, bool assertedTruthfully) external override {
        if (msg.sender != OO) revert OnlyOracle(); // the only revert
        Rec storage r = rec[assertionId];
        if (!r.known) {
            emit ForeignAssertionIgnored(assertionId);
            return;
        }
        emit AssertionResolved(assertionId, r.mid, r.option, assertedTruthfully);
        IOutcome(OUTCOME).deliverUma(r.mid, r.option, assertedTruthfully); // direct call, not wrapped in try
    }

    /// @inheritdoc IUmaAdapter
    function assertionDisputedCallback(bytes32 assertionId) external override {
        if (msg.sender != OO) revert OnlyOracle();
        Rec storage r = rec[assertionId];
        emit AssertionDisputed(assertionId, r.mid, r.option, r.known); // does not call Outcome
    }

    // ----- Views -----

    /// @inheritdoc IUmaAdapter
    function recOf(bytes32 assertionId) external view override returns (uint256 mid, uint8 option, bool known) {
        Rec storage r = rec[assertionId];
        return (r.mid, r.option, r.known);
    }

    /// @inheritdoc IUmaAdapter
    function requiredBond() external view override returns (uint256) {
        return _bond();
    }

    function _bond() internal view returns (uint256) {
        return IOptimisticOracleV3(OO).getMinimumBond(WETH);
    }

    // ----- Claim assembly: two passes into one buffer of precomputed total length -----

    function _claim(uint256 mid, uint8 k, uint8 n) internal view returns (bytes memory claim) {
        Parts memory P;
        {
            (bytes32 h, uint32 len, address[] memory chunks) = IMarkets(MARKETS).textRef(mid);
            bytes memory blob = new bytes(len);
            uint256 off;
            for (uint256 i = 0; i < chunks.length; ++i) {
                address c = chunks[i];
                // Each chunk's runtime code = 0x00 || data (written by MarketFactory._store).
                uint256 sz = c.code.length - 1;
                assembly ("memory-safe") {
                    extcodecopy(c, add(add(blob, 32), off), 1, sz)
                }
                off += sz;
            }
            (string memory title, string memory desc, string[] memory labels) =
                abi.decode(blob, (string, string, string[]));
            P.title = bytes(title);
            P.desc = bytes(desc);
            P.labels = labels;
            P.hash = _hex32(h);
        }
        P.clause = IOutcome(OUTCOME).PROTOCOL_CLAUSE();
        P.chain = _dec(block.chainid);
        P.markets = _hexAddr(MARKETS);
        P.mid = _dec(mid);
        P.k = _dec(k);
        P.n = _dec(n);
        P.kLabel = k == n ? VOID_LABEL : bytes(P.labels[k]);
        uint256 total = _emit(P, claim, true); // first pass: lengths only
        claim = new bytes(total); // single allocation
        _emit(P, claim, false); // second pass: mcopy in order
    }

    /// @dev Same sequence in both passes: with m true only lengths are summed; with m false bytes are written (each
    /// byte once).
    function _emit(Parts memory P, bytes memory buf, bool m) internal pure returns (uint256 o) {
        o = _ap(buf, o, A01, m);
        o = _ap(buf, o, P.chain, m);
        o = _ap(buf, o, A02, m);
        o = _ap(buf, o, P.markets, m);
        o = _ap(buf, o, A03, m);
        o = _ap(buf, o, P.mid, m);
        o = _ap(buf, o, A04, m);
        o = _ap(buf, o, P.k, m);
        o = _ap(buf, o, A05, m);
        o = _ap(buf, o, P.n, m);
        o = _ap(buf, o, A06, m);
        o = _ap(buf, o, P.n, m);
        o = _ap(buf, o, A07, m);
        o = _ap(buf, o, P.n, m);
        o = _ap(buf, o, A08, m);
        o = _ap(buf, o, P.hash, m);
        o = _ap(buf, o, A09, m);
        o = _ap(buf, o, P.mid, m);
        o = _ap(buf, o, A10, m);
        o = _ap(buf, o, P.markets, m);
        o = _ap(buf, o, A11, m);
        o = _ap(buf, o, P.hash, m);
        o = _ap(buf, o, A12, m);
        o = _ap(buf, o, P.k, m);
        o = _ap(buf, o, A13, m);
        o = _ap(buf, o, P.n, m);
        o = _ap(buf, o, A14, m);
        o = _ap(buf, o, P.clause, m);
        o = _ap(buf, o, A15, m);
        o = _ap(buf, o, P.n, m);
        o = _ap(buf, o, A16, m);
        o = _ap(buf, o, P.k, m);
        o = _ap(buf, o, A17, m);
        o = _ap(buf, o, A18, m);
        o = _ap(buf, o, P.title, m);
        o = _ap(buf, o, A19, m);
        o = _ap(buf, o, P.desc, m);
        uint256 cnt = P.labels.length;
        for (uint256 i = 0; i < cnt; ++i) {
            o = _ap(buf, o, OPT_PRE, m);
            o = _ap(buf, o, _dec(i), m);
            o = _ap(buf, o, OPT_MID, m);
            o = _ap(buf, o, bytes(P.labels[i]), m);
        }
        o = _ap(buf, o, LBL_PRE, m);
        o = _ap(buf, o, P.k, m);
        o = _ap(buf, o, LBL_MID, m);
        o = _ap(buf, o, P.kLabel, m);
    }

    function _ap(bytes memory buf, uint256 o, bytes memory s, bool m) internal pure returns (uint256) {
        uint256 len = s.length;
        if (!m) {
            assembly ("memory-safe") {
                mcopy(add(add(buf, 32), o), add(s, 32), len)
            }
        }
        return o + len;
    }

    /// @dev Decimal, no leading zeros
    function _dec(uint256 v) internal pure returns (bytes memory b) {
        if (v == 0) return "0";
        uint256 n = v;
        uint256 len;
        while (n != 0) {
            ++len;
            n /= 10;
        }
        b = new bytes(len);
        while (v != 0) {
            b[--len] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
    }

    /// @dev Lowercase hex: 0x + 40 digits
    function _hexAddr(address a) internal pure returns (bytes memory b) {
        b = new bytes(42);
        b[0] = "0";
        b[1] = "x";
        uint256 v = uint256(uint160(a));
        for (uint256 i = 41; i > 1; --i) {
            b[i] = HEX[v & 0xf];
            v >>= 4;
        }
    }

    /// @dev 64 lowercase hex digits (no 0x; the 0x is in the template's fixed text)
    function _hex32(bytes32 h) internal pure returns (bytes memory b) {
        b = new bytes(64);
        uint256 v = uint256(h);
        for (uint256 i = 64; i > 0; --i) {
            b[i - 1] = HEX[v & 0xf];
            v >>= 4;
        }
    }
}
