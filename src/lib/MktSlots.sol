// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

/// @title MktSlots
/// @notice Slot computation and bit unpacking helpers for the MarketsSplit storage layout.
/// @dev MarketsSplit omits the structured views of Markets (marketView, optionView, positionView, userMarketView,
/// weightView, bondHead, bondOption, promoterOption); LensMarkets computes those values by decoding raw slots read
/// through extsload; they must equal what the Markets views return. This library gives the top-level slot numbers
/// (S_*), the mapping key paths, and helpers that read a field from a slot word at a byte offset (u takes the bit
/// width; b and addr read 8 and 160 bits). For each field LensMarkets reads, the member slot index, the byte offset and
/// the width (the bits argument of u, or the choice of b or addr) are written at its call site in LensMarkets.
///
/// Coupled to the MarketsSplit storage layout: the S_* numbers must equal the slot column of the compiler's
/// storageLayout output for MarketsSplit. If any slot, offset or bit width there changes, the affected S_*
/// numbers here and call-site values in LensMarkets must change in the same edit. Markets has the same layout
/// and must keep it.
///
/// ===== Two encoding conventions =====
///
/// 1. Keys are always converted to uint256 before abi.encode. For mapping(K => V) at slot p,
/// the slot of m[k] = keccak256(pad32(k) || pad32(p)). The key types used here (uint256, uint8, uint32, address)
/// are left-padded, which is what the uintN -> uint256 conversion produces. A bytesN key is right-padded and
/// must be converted with uint256(bytes32(k)), not through a uintN.
///
/// 2. Structs are not hashed again. m[k] gives the first slot; members follow the storageLayout
/// slot column, and within one slot they are packed from the low-order end by byte offset.
library MktSlots {
    // ----- Top-level slots (storageLayout slot column) -----
    uint256 internal constant S_MKT = 1;
    uint256 internal constant S_CHUNKS = 2;
    uint256 internal constant S_OPT = 3;
    uint256 internal constant S_POS = 4;
    uint256 internal constant S_PROMO = 5;
    uint256 internal constant S_UM = 6;
    uint256 internal constant S_BOND_SHARES = 7;
    uint256 internal constant S_USER_BOND_SHARES = 8;
    uint256 internal constant S_USER_BOND_TOTAL = 9;

    // ----- Mapping key derivation, one level at a time -----
    function key(uint256 p, uint256 k) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(k, p)));
    }

    function key(uint256 p, address a) internal pure returns (uint256) {
        return key(p, uint256(uint160(a)));
    }

    // ----- First slot of each struct / value -----

    /// @dev `mkt[mid]`: `Mkt`, 12 slots
    function mkt(uint256 mid) internal pure returns (uint256) {
        return key(S_MKT, mid);
    }

    /// @dev `opt[mid][i]`: `Opt`, 5 slots
    function opt(uint256 mid, uint8 i) internal pure returns (uint256) {
        return key(key(S_OPT, mid), uint256(i));
    }

    /// @dev `pos[mid][user][i][pid]`: `Pos`, 2 slots (four-level mapping)
    function pos(uint256 mid, address user, uint8 i, uint32 pid) internal pure returns (uint256) {
        return key(key(key(key(S_POS, mid), user), uint256(i)), uint256(pid));
    }

    /// @dev `promo[mid][i][pid]`: `Promo`, 3 slots
    function promo(uint256 mid, uint8 i, uint32 pid) internal pure returns (uint256) {
        return key(key(key(S_PROMO, mid), uint256(i)), uint256(pid));
    }

    /// @dev `um[mid][user]`: `uint128`, one slot
    function um(uint256 mid, address user) internal pure returns (uint256) {
        return key(key(S_UM, mid), user);
    }

    /// @dev `bondShares[mid][o]`: `uint64`, one slot
    function bondShares(uint256 mid, uint8 o) internal pure returns (uint256) {
        return key(key(S_BOND_SHARES, mid), uint256(o));
    }

    /// @dev `userBondShares[mid][user][o]`: `uint64`, one slot
    function userBondShares(uint256 mid, address user, uint8 o) internal pure returns (uint256) {
        return key(key(key(S_USER_BOND_SHARES, mid), user), uint256(o));
    }

    /// @dev `userBondTotal[mid][user]`: `uint64`, one slot
    function userBondTotal(uint256 mid, address user) internal pure returns (uint256) {
        return key(key(S_USER_BOND_TOTAL, mid), user);
    }

    // ----- Bit unpacking: offset is in bytes; Solidity packs from the low-order end of the slot -----

    function u(bytes32 w, uint256 offBytes, uint256 bits) internal pure returns (uint256) {
        uint256 v = uint256(w) >> (offBytes * 8);
        return bits == 256 ? v : v & ((uint256(1) << bits) - 1);
    }

    function b(bytes32 w, uint256 offBytes) internal pure returns (bool) {
        return u(w, offBytes, 8) != 0;
    }

    function addr(bytes32 w, uint256 offBytes) internal pure returns (address) {
        return address(uint160(u(w, offBytes, 160)));
    }
}
