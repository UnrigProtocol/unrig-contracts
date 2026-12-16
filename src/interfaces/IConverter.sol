// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayIn} from "./UnrigTypes.sol";

/// @title IConverter
/// @notice Converts between the stable asset and USDC (via the Maker PSM) on the way in and out, and unwraps WETH
/// payouts to ETH.
/// @dev Per-version Converter (peripheral, via the Maker PSM) implements IConverter; it has no owner or switches and
/// does not read Admin. No contract may grant any permission based on msg.sender == Converter. Write entry points
/// are nonReentrant (error Reentrant()). Rail errors and constructor errors (ZeroAddress, PsmMismatch,
/// DecimalsUnsupported) are declared only in UnrigErrors.sol. The minimal WETH9 interface (deposit / withdraw) is an
/// external dependency, not a cross-contract type of this system, and is declared next to the implementation.
interface IConverter {
    /// @notice Collects `amount` of the stable asset for MARKETS from `payer`, in the stable asset itself or in USDC.
    /// @dev Only MARKETS; the payer is passed in by the core entry point (= that entry point's msg.sender).
    /// PayIn.STABLE: transferFrom payer to MARKETS. PayIn.USDC: takes amount / TO18 USDC from the payer and sells it to
    /// the PSM for MARKETS; amount must be whole USDC units and the PSM sell side must be open, fee-free and hold
    /// enough of the stable asset. Any other payIn reverts PayInNotAllowed.
    /// Reverts: OnlyMarkets if the caller is not MARKETS; PayInNotAllowed as above; NotWholeUsdcUnits if amount is not
    /// a multiple of TO18; PsmSellHalted if the PSM sell side is halted; PsmSellFee if it charges a fee; PsmDaiShort if
    /// the PSM holds less of the stable asset than amount; ConversionMismatch if the balances after the conversion are
    /// not as expected; and the token's transfer failure.
    /// @param payer The account that pays.
    /// @param amount The amount in the stable asset (18 decimals).
    /// @param payIn How the payer pays (enum PayIn).
    function pull(address payer, uint256 amount, PayIn payIn) external;

    /// @notice Pays `amount` of the stable asset to `to` as USDC, plus any remainder below one USDC unit in the stable
    /// asset.
    /// @dev Only MARKETS and STAKING (the contracts that pay out); the caller transfers the funds to Converter first,
    /// with no call in between. Buys amount / TO18 USDC from the PSM for `to`; the PSM buy side must be open,
    /// fee-free and able to deliver.
    /// Reverts: OnlyHolder if the caller is neither MARKETS nor STAKING; NotHeld if Converter holds less of the stable
    /// asset than amount; PsmBuyHalted if the PSM buy side is halted; PsmBuyFee if it charges a fee; PsmUsdcShort if
    /// the PSM pocket's USDC balance or allowance is short; ConversionMismatch if the balances after the conversion are
    /// not as expected.
    /// @param to The recipient.
    /// @param amount The amount in the stable asset (18 decimals), already held by Converter.
    /// @return usdcOut USDC paid (USDC units).
    /// @return stableDust Remainder paid in the stable asset (18 decimals).
    function payUsdc(address to, uint256 amount) external returns (uint256 usdcOut, uint256 stableDust);

    /// @notice Unwraps `amount` WETH and sends it to `to` as ETH.
    /// @dev Only MARKETS and STAKING; the caller transfers the WETH to Converter first, with no call in between.
    /// The ETH call forwards all gas.
    /// Reverts: OnlyHolder if the caller is neither MARKETS nor STAKING; InvalidEthRecipient if `to` is the WETH
    /// contract or Converter itself; NotHeld if Converter holds less WETH than amount; ConversionMismatch if the
    /// balances after unwrapping are not as expected; EthRecipientOutOfGas if the ETH call fails having used up its
    /// gas; EthRejected if it fails otherwise.
    /// @param to The recipient.
    /// @param amount The amount in wei, already held by Converter as WETH.
    function payEth(address to, uint256 amount) external;

    /// @notice Whether pull(payer, amount, PayIn.USDC) would go through.
    /// @dev Never reverts; shares the PSM-side checks _sellRail with execution, then probes the USDC pause and
    /// blacklist flags, the payer's allowance and balance. The status is an enum Rail value (UnrigTypes.sol); enums are
    /// written as uint8 in cross-contract interfaces, which leaves the ABI unchanged.
    /// @param payer The account that would pay.
    /// @param amount The amount in the stable asset (18 decimals).
    /// @return The rail status (enum Rail); Rail.OK if it would go through.
    function usdcInStatus(address payer, uint256 amount) external view returns (uint8);

    /// @notice Whether payUsdc(to, amount) would go through.
    /// @dev Never reverts; shares the PSM-side checks _buyRail with execution, then probes the USDC pause and blacklist
    /// flags. Rail.OK when the USDC part is 0. The status is an enum Rail value.
    /// @param to The recipient.
    /// @param amount The amount in the stable asset (18 decimals).
    /// @return The rail status (enum Rail); Rail.OK if it would go through.
    function usdcOutStatus(address to, uint256 amount) external view returns (uint8);

    /// @notice How payUsdc would split `amount` into USDC and a stable-asset remainder.
    /// @dev Never reverts; the same split as payUsdc.
    /// @param amount The amount in the stable asset (18 decimals).
    /// @return usdcOut USDC that would be paid (USDC units).
    /// @return stableDust Remainder that would be paid in the stable asset (18 decimals).
    function quoteUsdcOut(uint256 amount) external view returns (uint256 usdcOut, uint256 stableDust);

    /// @notice This version's Markets contract.
    /// @return The Markets address.
    function MARKETS() external view returns (address);

    /// @notice The contract that pays staking rewards.
    /// @return The staking address.
    function STAKING() external view returns (address);

    /// @notice A payout in USDC.
    /// @param to The recipient.
    /// @param stableIn The stable-asset amount converted (18 decimals).
    /// @param usdcOut USDC paid (USDC units).
    /// @param stableDust Remainder paid in the stable asset (18 decimals).
    event UsdcPaid(address indexed to, uint256 stableIn, uint256 usdcOut, uint256 stableDust);

    /// @notice A payout in ETH.
    /// @param to The recipient.
    /// @param amount The amount in wei.
    event EthPaid(address indexed to, uint256 amount);
}

/// @title IConverterPsm
/// @notice Extra getters of the production implementation (for deployment checks).
interface IConverterPsm is IConverter {
    /// @notice The USDC token (the PSM gem).
    /// @return The USDC address.
    function USDC() external view returns (address);

    /// @notice The stable asset (the PSM's DAI side).
    /// @return The stable-asset address.
    function DAI() external view returns (address);

    /// @notice The WETH token.
    /// @return The WETH address.
    function WETH() external view returns (address);

    /// @notice The Maker PSM.
    /// @return The PSM address.
    function PSM() external view returns (address);

    /// @notice The PSM pocket that holds its USDC.
    /// @return The pocket address.
    function POCKET() external view returns (address);

    /// @notice Factor from USDC units to 18 decimals.
    /// @return 10 ** (18 - USDC decimals).
    function TO18() external view returns (uint256);
}
