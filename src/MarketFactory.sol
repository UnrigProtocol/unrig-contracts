// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IMarketFactory} from "./interfaces/IMarketFactory.sol";
import {IMarkets} from "./interfaces/IMarkets.sol";
import {IAdmin} from "./interfaces/IAdmin.sol";
import {IUnrigToken} from "./interfaces/IUnrigToken.sol";
import {PayIn, Record, Utf8Field, MarketMeta} from "./interfaces/UnrigTypes.sol";
import {
    NewMarketsStopped,
    VersionNotEffective,
    OptionCountOutOfRange,
    UnsupportedAsset,
    StartInPast,
    InvalidTimeRange,
    EmptyTitle,
    EmptyDescription,
    EmptyOptionLabel,
    ReservedOptionLabel,
    InvalidUtf8,
    ChunkDeployFailed
} from "./interfaces/UnrigErrors.sol";

/// @title MarketFactory
/// @notice Creates markets: checks the gates, parameters and text, stores the text in chunk contracts, and
/// registers the market in Markets.
/// @dev Stateless, holds no funds, not payable, no lock (the market record is written only
/// through registerMarket, inside Markets' lock). Markets emits MarketRegistered; this contract emits only
/// MarketMetadata, after registration, with the display metadata exactly as passed.
/// @custom:security-contact security@unrig.io
contract MarketFactory is IMarketFactory {
    /// Each chunk's runtime code = 0x00 || chunk; chunk <= 24,575 bytes
    uint256 private constant CHUNK = 24_575;

    /// @inheritdoc IMarketFactory
    address public immutable MARKETS;
    /// @inheritdoc IMarketFactory
    address public immutable ADMIN;
    /// @inheritdoc IMarketFactory
    address public immutable TOKEN;

    /// @dev Makes no external calls and emits no events. There is no zero-address check.
    /// @param markets_ This version's Markets contract.
    /// @param admin_ This version's Admin contract.
    /// @param token_ The $UNRIG token.
    constructor(address markets_, address admin_, address token_) {
        MARKETS = markets_;
        ADMIN = admin_;
        TOKEN = token_;
    }

    /// @inheritdoc IMarketFactory
    function createMarket(
        uint8 assetIdx,
        uint40 startTime,
        uint40 endTime,
        string calldata title,
        string calldata description,
        string[] calldata optionLabels,
        PayIn payIn,
        MarketMeta calldata meta
    ) external returns (uint256 mid) {
        // 1 gates (NewMarketsStopped -> VersionNotEffective -> parameters)
        {
            bool stopped = IAdmin(ADMIN).newMarketsStopped();
            if (stopped) revert NewMarketsStopped();
            (,, uint40 effectiveAt, bool effective,) = IUnrigToken(TOKEN).minterStatus(MARKETS);
            if (!effective) revert VersionNotEffective(effectiveAt);
        }
        // 2 parameters
        uint256 n = optionLabels.length;
        if (n < 2 || n > 254) revert OptionCountOutOfRange(n); // WP Ch.3
        if (assetIdx > 1) revert UnsupportedAsset(assetIdx);
        if (startTime < block.timestamp) revert StartInPast(startTime, block.timestamp);
        if (endTime <= startTime) revert InvalidTimeRange(startTime, endTime);
        // 3 text
        if (bytes(title).length == 0) revert EmptyTitle();
        if (bytes(description).length == 0) revert EmptyDescription();
        _utf8(uint8(Utf8Field.TITLE), 0, bytes(title));
        _utf8(uint8(Utf8Field.DESCRIPTION), 0, bytes(description));
        for (uint256 k; k < n; ++k) {
            bytes calldata lab = bytes(optionLabels[k]);
            if (lab.length == 0) revert EmptyOptionLabel(k);
            _utf8(uint8(Utf8Field.OPTION_LABEL), k, lab);
            if (_isReservedVoid(lab)) revert ReservedOptionLabel(k);
        }
        // 4 preimage and hash; 5 chunked CREATE; 6 registration
        Record memory rec;
        rec.creator = msg.sender;
        rec.assetIdx = assetIdx;
        rec.startTime = startTime;
        rec.endTime = endTime;
        rec.n = uint8(n);
        {
            bytes memory blob = abi.encode(title, description, optionLabels);
            rec.textHash = keccak256(blob);
            rec.textLength = uint32(blob.length);
            rec.chunks = _store(blob);
        }
        mid = IMarkets(MARKETS).registerMarket(rec, payIn);
        // 7 display metadata: emitted unchanged, never stored or checked
        _emitMeta(mid, meta);
    }

    /// @dev Separate function so the emit's eleven stack values do not add to createMarket's frame
    /// (legacy codegen, 16-slot limit)
    function _emitMeta(uint256 mid, MarketMeta calldata m) private {
        emit MarketMetadata(mid, msg.sender, m.locale, m.topicIndex, m.regionIndex, m.locales, m.customTags, m.iconCID);
    }

    /// @dev Strict RFC 3629 validation. Each 32-byte word is first checked for all-ASCII; otherwise bytes are checked
    /// one by one
    function _utf8(uint8 field, uint256 index, bytes calldata s) private pure {
        uint256 len = s.length;
        uint256 i;
        while (i < len) {
            // fast path: 32 bytes at a time; all high bits 0 means all ASCII
            if (i + 32 <= len) {
                uint256 word;
                assembly { word := calldataload(add(s.offset, i)) }
                if (word & 0x8080808080808080808080808080808080808080808080808080808080808080 == 0) {
                    i += 32;
                    continue;
                }
            }
            uint8 b = uint8(s[i]);
            if (b < 0x80) {
                i += 1;
                continue;
            }
            uint256 need;
            uint8 lo = 0x80;
            uint8 hi = 0xBF;
            if (b >= 0xC2 && b <= 0xDF) {
                need = 1;
            } else if (b >= 0xE0 && b <= 0xEF) {
                need = 2;
                if (b == 0xE0) lo = 0xA0; // overlong encoding
                if (b == 0xED) hi = 0x9F; // surrogates U+D800-DFFF
            } else if (b >= 0xF0 && b <= 0xF4) {
                need = 3;
                if (b == 0xF0) lo = 0x90;
                if (b == 0xF4) hi = 0x8F;
            } else {
                revert InvalidUtf8(field, index, i); // 0x80-0xBF as lead byte, 0xC0/0xC1, 0xF5-0xFF
            }
            if (i + need >= len) revert InvalidUtf8(field, index, i); // truncated sequence
            for (uint256 j = 1; j <= need; ++j) {
                uint8 c = uint8(s[i + j]);
                uint8 l = j == 1 ? lo : 0x80;
                uint8 h = j == 1 ? hi : 0xBF;
                if (c < l || c > h) revert InvalidUtf8(field, index, i);
            }
            i += need + 1;
        }
    }

    /// @dev CREATEs one contract per chunk with runtime code = 0x00 || chunk (the Solady SSTORE2 layout)
    function _store(bytes memory blob) private returns (address[] memory cs) {
        uint256 total = blob.length;
        uint256 nc = (total + CHUNK - 1) / CHUNK;
        if (nc == 0) nc = 1;
        cs = new address[](nc);
        for (uint256 k; k < nc; ++k) {
            uint256 off = k * CHUNK;
            uint256 len = total - off < CHUNK ? total - off : CHUNK;
            bytes memory init = new bytes(len + 11);
            // 0x61 || uint16(len+1) || 0x80 0x60 0x0a 0x3d 0x39 0x3d 0xf3 || 0x00 || chunk
            init[0] = 0x61;
            init[1] = bytes1(uint8((len + 1) >> 8));
            init[2] = bytes1(uint8(len + 1));
            init[3] = 0x80;
            init[4] = 0x60;
            init[5] = 0x0a;
            init[6] = 0x3d;
            init[7] = 0x39;
            init[8] = 0x3d;
            init[9] = 0xf3;
            init[10] = 0x00;
            for (uint256 j; j < len; ++j) {
                init[11 + j] = blob[off + j];
            }
            address a;
            assembly { a := create(0, add(init, 0x20), mload(init)) }
            if (a == address(0)) revert ChunkDeployFailed(k);
            cs[k] = a;
        }
    }

    /// @dev Reject a creator option label that collides with the protocol's reserved Void naming. The check
    /// is ASCII-only: the label is trimmed of ASCII whitespace (0x20/0x09/0x0a/0x0d) and ASCII case-folded
    /// (A-Z -> a-z), then compared to "void" (the bare word, the common collision) and "void (protocol option)"
    /// (the full reserved marker). Full-width / Unicode look-alikes are intentionally NOT caught (enumeration is
    /// infeasible and over-eager); such a label is left to outcome determination.
    function _isReservedVoid(bytes calldata s) private pure returns (bool) {
        uint256 lo = 0;
        uint256 hi = s.length;
        while (lo < hi) {
            uint8 c = uint8(s[lo]);
            if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) ++lo;
            else break;
        }
        while (hi > lo) {
            uint8 c = uint8(s[hi - 1]);
            if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) --hi;
            else break;
        }
        uint256 len = hi - lo;
        if (len != 4 && len != 22) return false; // "void" = 4, "void (protocol option)" = 22
        bytes memory t = new bytes(len);
        for (uint256 i = 0; i < len; ++i) {
            uint8 b = uint8(s[lo + i]);
            if (b >= 0x41 && b <= 0x5a) b += 32; // A-Z -> a-z
            t[i] = bytes1(b);
        }
        return keccak256(t) == keccak256(bytes("void")) || keccak256(t) == keccak256(bytes("void (protocol option)"));
    }
}
