// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {PersonalRaw, KeyRaw, BallotRaw} from "../interfaces/UnrigTypes.sol";

/// @dev Local minimal interface: StakeFund's batch raw storage read.
interface IExtsload {
    function extsloadMany(bytes32[] calldata slots) external view returns (bytes32[] memory);
}

/// @title StakeRaw
/// @notice Reads the personal fund ledger (StakeFund) by raw storage slot.
/// @dev In the split layout `StakeFund` reverts its composite views with `MovedToLens()`; LensStake decodes
/// the raw slots with this library instead. The library is `internal` and is inlined into the caller.
///
/// Bound to the storage layout of `StakingPersonal`: `acct1`, `acct2`, `owed`, `aPaid`, `poolOwed`,
/// `keyList`, `uk1`, `uk2`, `pballot`, `bucket`, `ckpt` (declaration order). The `S_*` constants below
/// must match the compiler's storage layout.
/// If any slot or bit width there changes, the decoding here must change in the same edit.
///
/// Bit layouts (one struct per slot):
/// - `Acct1{uint96 stake; uint40 lastAt}`
/// - `Acct2{uint32 keyTail; uint32 unreadyHead; uint32 nCkpt}`
/// - `UKey1{uint96 c; uint96 W; uint32 nBallots; uint32 nDone}`
/// - `UKey2{uint96 X; uint40 minPendingR; bool ready}`
/// - `PBallot{uint96 amount; uint40 R; uint8 state}`
library StakeRaw {
    // A `/*@off Struct.field*/` comment after a right shift marks the shift amount as that field's bit offset in
    // its slot.
    uint256 internal constant S_ACCT1 = 0;
    uint256 internal constant S_ACCT2 = 1;
    uint256 internal constant S_KEYLIST = 5;
    uint256 internal constant S_UK1 = 6;
    uint256 internal constant S_UK2 = 7;
    uint256 internal constant S_PBALLOT = 8;
    uint256 internal constant S_BUCKET = 9;

    uint256 private constant M96 = (1 << 96) - 1;
    uint256 private constant M40 = (1 << 40) - 1;
    uint256 private constant M32 = (1 << 32) - 1;

    function _slot(address u, uint256 base) private pure returns (bytes32) {
        return keccak256(abi.encode(u, base));
    }

    function _inner(uint256 k, bytes32 outer) private pure returns (bytes32) {
        return keccak256(abi.encode(k, outer));
    }

    function _read(address fund, bytes32[] memory slots) private view returns (bytes32[] memory) {
        return IExtsload(fund).extsloadMany(slots);
    }

    function _one(address fund, bytes32 s) private view returns (uint256) {
        bytes32[] memory a = new bytes32[](1);
        a[0] = s;
        return uint256(_read(fund, a)[0]);
    }

    function stakeOf(address fund, address u) internal view returns (uint256) {
        return _one(fund, _slot(u, S_ACCT1)) & M96;
    }

    function personalRaw(address fund, address u) internal view returns (PersonalRaw memory p) {
        bytes32[] memory s = new bytes32[](2);
        s[0] = _slot(u, S_ACCT1);
        s[1] = _slot(u, S_ACCT2);
        bytes32[] memory r = _read(fund, s);
        uint256 a1 = uint256(r[0]);
        uint256 a2 = uint256(r[1]);
        p.stake = uint96(a1 & M96);
        p.lastAt = uint40(
            (
                    a1
                    >> 96 /*@off Acct1.lastAt*/
                ) & M40
        );
        p.keyTail = uint32(a2 & M32);
        p.unreadyHead = uint32(
            (
                    a2
                    >> 32 /*@off Acct2.unreadyHead*/
                ) & M32
        );
        p.nCkpt = uint32(
            (
                    a2
                    >> 64 /*@off Acct2.nCkpt*/
                ) & M32
        );
    }

    function keyTail(address fund, address u) internal view returns (uint32) {
        return uint32(_one(fund, _slot(u, S_ACCT2)) & M32);
    }

    /// @dev Same semantics as `StakingPersonal.keyAt`: returns all zeros for `j >= keyTail`
    function keyAt(address fund, address u, uint32 j) internal view returns (KeyRaw memory r) {
        if (j >= keyTail(fund, u)) return r;
        KeyRaw[] memory a = keysAt(fund, u, j, j + 1);
        return a[0];
    }

    /// @dev Batch version: reads keyList + uk1 + uk2 for `[from, to)` with `extsloadMany`.
    /// LensStake's `keysOf` / `classifyPending` use this; `keyAt` costs 3 cross-contract calls per key.
    function keysAt(address fund, address u, uint32 from, uint32 to) internal view returns (KeyRaw[] memory out) {
        if (to <= from) return new KeyRaw[](0);
        uint32 n = to - from;
        bytes32 kb = _slot(u, S_KEYLIST);
        bytes32[] memory ks = new bytes32[](n);
        for (uint32 t = 0; t < n; ++t) {
            ks[t] = _inner(uint256(from + t), kb);
        }
        bytes32[] memory gRaw = _read(fund, ks);

        bytes32 b1 = _slot(u, S_UK1);
        bytes32 b2 = _slot(u, S_UK2);
        bytes32[] memory us = new bytes32[](uint256(n) * 2);
        for (uint32 t = 0; t < n; ++t) {
            uint256 g = uint32(uint256(gRaw[t]));
            us[uint256(t) * 2] = _inner(g, b1);
            us[uint256(t) * 2 + 1] = _inner(g, b2);
        }
        bytes32[] memory uRaw = _read(fund, us);

        out = new KeyRaw[](n);
        for (uint32 t = 0; t < n; ++t) {
            uint256 w1 = uint256(uRaw[uint256(t) * 2]);
            uint256 w2 = uint256(uRaw[uint256(t) * 2 + 1]);
            out[t] = KeyRaw({
                g: uint32(uint256(gRaw[t])),
                c: uint96(w1 & M96),
                W: uint96(
                    (
                            w1
                            >> 96 /*@off UKey1.W*/
                        ) & M96
                ),
                nBallots: uint32(
                    (
                            w1
                            >> 192 /*@off UKey1.nBallots*/
                        ) & M32
                ),
                nDone: uint32(
                    (
                            w1
                            >> 224 /*@off UKey1.nDone*/
                        ) & M32
                ),
                X: uint96(w2 & M96),
                minPendingR: uint40(
                    (
                            w2
                            >> 96 /*@off UKey2.minPendingR*/
                        ) & M40
                ),
                ready: ((
                                w2
                                >> 136 /*@off UKey2.ready*/
                            ) & 1) != 0
            });
        }
    }

    function ballotRaw(address fund, address u, uint256 mid) internal view returns (BallotRaw memory b) {
        uint256 w = _one(fund, _inner(mid, _slot(u, S_PBALLOT)));
        b.amount = uint96(w & M96);
        b.R = uint40(
            (
                    w
                    >> 96 /*@off PBallot.R*/
                ) & M40
        );
        b.state = uint8(
            (
                    w
                    >> 136 /*@off PBallot.state*/
                ) & 0xFF
        );
    }

    /// @dev The market ids of all ballots under one key, in one read (used by `classifyPending`)
    function bucketRange(address fund, address u, uint32 g, uint32 from, uint32 to)
        internal
        view
        returns (uint256[] memory out)
    {
        if (to <= from) return new uint256[](0);
        uint32 n = to - from;
        bytes32 gb = _inner(uint256(g), _slot(u, S_BUCKET));
        bytes32[] memory s = new bytes32[](n);
        for (uint32 t = 0; t < n; ++t) {
            s[t] = _inner(uint256(from + t), gb);
        }
        bytes32[] memory r = _read(fund, s);
        out = new uint256[](n);
        for (uint32 t = 0; t < n; ++t) {
            out[t] = uint256(r[t]);
        }
    }

    /// @dev The `PBallot` entries for a batch of market ids, in one read
    function ballotsOf(address fund, address u, uint256[] memory mids) internal view returns (BallotRaw[] memory out) {
        uint256 n = mids.length;
        bytes32 pb = _slot(u, S_PBALLOT);
        bytes32[] memory s = new bytes32[](n);
        for (uint256 t = 0; t < n; ++t) {
            s[t] = _inner(mids[t], pb);
        }
        bytes32[] memory r = _read(fund, s);
        out = new BallotRaw[](n);
        for (uint256 t = 0; t < n; ++t) {
            uint256 w = uint256(r[t]);
            out[t] = BallotRaw(
                uint96(w & M96),
                uint40(
                    (
                            w
                            >> 96 /*@off PBallot.R*/
                        ) & M40
                ),
                uint8(
                    (
                            w
                            >> 136 /*@off PBallot.state*/
                        ) & 0xFF
                )
            );
        }
    }
}
