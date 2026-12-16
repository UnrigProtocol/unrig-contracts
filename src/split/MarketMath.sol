// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {ExitIn, ExitOut} from "../interfaces/UnrigTypes.sol";
import {ExitMath} from "../lib/ExitMath.sol";

/// @title IMarketMath
/// @notice The exit pricing call MarketsSplit makes to its MarketMath.
interface IMarketMath {
    /// @notice One exit step of the pricing math (ExitMath.exitStep).
    /// @param x The step inputs (see ExitIn).
    /// @return The step outputs (see ExitOut).
    function exitStep(ExitIn calldata x) external pure returns (ExitOut memory);
}

/// @title MarketMath
/// @notice Exit pricing placed in a separate contract to reduce the bytecode size of MarketsSplit.
/// @dev MarketsSplit always creates it in its constructor (MATH = address(new MarketMath())) and calls
/// exitStep through IMarketMath, an external call. Markets calls ExitMath.exitStep directly. Both paths
/// run the same ExitMath.exitStep code, so they return the same values.
/// @custom:security-contact security@unrig.io
contract MarketMath is IMarketMath {
    /// @inheritdoc IMarketMath
    function exitStep(ExitIn calldata x) external pure returns (ExitOut memory r) {
        // The formula lives in ExitMath; this contract only places it at a separate address.
        return ExitMath.exitStep(x);
    }
}
