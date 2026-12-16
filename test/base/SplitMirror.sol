// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm} from "./Vm.sol";

/// Shared machinery for the split-layout differential tests: deploy the via-IR artifact, compute slots from the
/// storage layout, mirror state and compare.
///
/// ===== Why this file exists =====
///
/// The contract to be deployed is `MarketsSplit`, and it only compiles under via-IR (`Stack too deep` under
/// legacy), while the test tree only compiles under legacy. No backend compiles both, so the tests cannot compile
/// it directly. Instead, the creation code already compiled in `out-ir-chk/` is read with `vm.getCode` and really
/// deployed with `create` (the constructor runs and all 14 immutables are written; this is not `etch` of the
/// deployedBytecode, which would leave every immutable at 0), then driven through a cast to the `IMarkets`
/// interface (`MarketsSplit` is not `is IMarkets`, but the selectors in its ABI match).
///
/// `test/differential/MarketsSplitClaim.t.sol` and the write-path differential share this one copy instead of
/// each keeping its own: two copies that must stay in sync do not fail to compile or fail a test when they drift,
/// and what would drift here is the storage-layout constants. Once those are off, the differential tests quietly
/// compare the wrong slots and pass.
///
/// ===== Where these slot numbers come from =====
///
/// They are compared from the artifacts' `storageLayout`, not counted from the source.
/// In `out/Markets.sol/Markets.json` and `out-ir-chk/MarketsSplit.sol/MarketsSplit.json`, the ten top-level slots
/// (0 `marketCount` … 9 `userBondTotal`) match entry by entry in slot, offset, label and type; the member slots
/// and in-slot offsets of the four structs `Mkt` (12 slots) / `Opt` (5) / `Pos` (2) / `Promo` (3) match too
/// (only the AST ids in the type names differ). This is re-verified on every run by
/// `MarketsSplitClaim.t.sol::test_layout_assumption_top_slots_and_packing`: it is that test's assertion, not an
/// assumption made here.
abstract contract SplitMirror {
    Vm private constant vmS = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    // ───── Top-level slots (identical in both artifacts, see above) ─────
    uint256 internal constant S_MARKET_COUNT = 0;
    uint256 internal constant S_MKT = 1;
    uint256 internal constant S_OPT = 3;
    uint256 internal constant S_POS = 4;
    uint256 internal constant S_PROMO = 5;
    uint256 internal constant S_UM = 6;
    uint256 internal constant S_BOND_SHARES = 7;
    uint256 internal constant S_USER_BOND_SHARES = 8;
    uint256 internal constant S_USER_BOND_TOTAL = 9;

    // ───── Slots per struct (= numberOfBytes / 32 in storageLayout) ─────
    uint256 internal constant N_MKT = 12;
    uint256 internal constant N_OPT = 5;
    uint256 internal constant N_POS = 2;
    uint256 internal constant N_PROMO = 3;

    /// For a `mapping(K => V)` at slot `p`, the slot of `m[k]` = `keccak256(pad32(k) ‖ pad32(p))`;
    /// nested mappings apply this layer by layer (the outer result is the inner `p`).
    /// Value-type keys are always converted to `uint256` before `abi.encode` (left-padded with zeros), so that if
    /// someone later changes a key type to `bytesN` (right-padded), this does not silently change meaning with
    /// nothing failing.
    function mk(uint256 k, uint256 p) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(k, p)));
    }

    function mkA(address k, uint256 p) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(k, p)));
    }

    /// Really deploys from creation code. Uses `create`, not `etch`: `etch` only places runtime code, leaving all
    /// 14 immutables at 0, and what gets tested would then not be what is deployed.
    function createFrom(bytes memory blob) internal returns (address a) {
        assembly ("memory-safe") {
            a := create(0, add(blob, 0x20), mload(blob))
        }
    }

    /// Copies one slot from `from` to `to` unchanged.
    function cpSlot(address from, address to, uint256 slot) internal {
        bytes32 s = bytes32(slot);
        vmS.store(to, s, vmS.load(from, s));
    }

    function cpRun(address from, address to, uint256 base, uint256 n) internal {
        for (uint256 i; i < n; ++i) {
            cpSlot(from, to, base + i);
        }
    }

    /// Compares slot by slot and returns the first slot that differs; `type(uint256).max` if all match.
    /// It returns the slot rather than a bool so that a failing assertion points at the slot: the least useful
    /// failure a differential test can give is "the two sides differ" without saying where.
    function firstDiff(address a, address b, uint256 base, uint256 n) internal view returns (uint256) {
        for (uint256 i; i < n; ++i) {
            bytes32 s = bytes32(base + i);
            if (vmS.load(a, s) != vmS.load(b, s)) return base + i;
        }
        return type(uint256).max;
    }
}
