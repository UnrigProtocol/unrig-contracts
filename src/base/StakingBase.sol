// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Windows} from "../lib/Windows.sol";
import {ZeroAddress} from "../interfaces/UnrigErrors.sol";

/// Constructor arguments of the staking contracts, passed as one memory struct because a flat parameter list hits
/// "Stack too deep" on the legacy codegen. Each contract uses only its own fields: Staking ignores ledger / staking;
/// StakeLedger ignores ledger / minterIndex; the split personal ledgers (StakingSplit, StakeFund) ignore asset0 /
/// asset1 / converter / staking.
struct StakingCfg {
    address voting;
    address token;
    address asset0;
    address asset1;
    address converter;
    address ledger;
    address staking;
    uint256 u0;
    uint32 minterIndex;
}

/// @title StakingBase
/// @notice Constructor parameters, derived constants and the transient reentrancy lock shared by the staking
/// contracts.
/// @dev Abstract; compiled into Staking, StakeLedger, StakingSplit and StakeFund.
///
/// `LOCK_SLOT` is the same literal keccak256("unrig.lock.staking") in every contract built on this base.
/// Transient storage is isolated per contract address, so the shared slot does not couple them.
abstract contract StakingBase {
    uint256 internal constant P = 1e18;

    /// keccak256("unrig.lock.staking") (inline assembly accepts only a literal constant; the preimage is given here)
    bytes32 internal constant LOCK_SLOT = 0x5d42d5c795ff8d93f747cabd578befd0af68ce4650436f48d073d2851df6d7d8;

    address internal immutable VOTING_;
    // M * DELTA is the 30-day term of the boost and the lock penalty (WP Ch.5, "Rewards and Lock Penalties").
    // U0, the period origin, is a constructor parameter.
    uint256 internal constant M = Windows.PERIODS;
    uint256 internal constant DELTA = Windows.B24;
    uint256 internal constant T30 = Windows.B30D; // equals M * DELTA only if B24 divides B30D (see Windows.PERIODS)
    uint256 internal constant H24 = Windows.B24;

    uint256 internal immutable U0;

    modifier nonReentrant() {
        assembly {
            if tload(LOCK_SLOT) {
                mstore(0, 0xed3ba6a6) // Reentrant()
                revert(0x1c, 4)
            }
            tstore(LOCK_SLOT, 1)
        }
        _;
        assembly {
            tstore(LOCK_SLOT, 0)
        }
    }

    /// @dev Reverts: ZeroAddress if c.voting is the zero address; BadPeriod if c.u0 fails Windows.checkPeriod.
    /// @param c The constructor arguments (see StakingCfg).
    constructor(StakingCfg memory c) {
        if (c.voting == address(0)) revert ZeroAddress();
        Windows.checkPeriod(c.u0);
        VOTING_ = c.voting;
        U0 = c.u0;
    }

    function _per(uint256 t) internal view returns (uint256) {
        return Windows.per(t, U0);
    }

    function _bnd(uint256 k) internal view returns (uint256) {
        return Windows.bnd(k, U0);
    }

    function _lockEnd(uint256 g) internal view returns (uint256) {
        return Windows.lockEnd(g, U0);
    }
}
