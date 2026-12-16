// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IPriceOracle
/// @notice Per-version ETH/USD price used only to size the $UNRIG minting reservation of ETH buy-ins.
/// @dev Takes the lower of the two sources (Uniswap V3 TWAP and Chainlink ETH/USD); if either source is unreliable the
/// value is 0; it only affects minting.
/// Reverts only with OracleGasShort, when there is not enough gas to forward the full call gas; no bare catch.
/// Constructor parameters FEED, POOL, POOL_ETH_TOKEN, TWAP_WINDOW, MAX_STALENESS (mainnet TWAP_WINDOW = 1800,
/// MAX_STALENESS = 7200); G_UNI / G_CL / G_TAIL are source constants.
interface IPriceOracle {
    /// @notice Converts an ETH-like amount into its USDC equivalent at the lower of the two source prices.
    /// @dev Returns 0 if amount is 0, if either source is unreliable, or if amount times the lower price would exceed
    /// 2^256 - 1. A nonzero result is at most (2^256 - 1) / 1e18 < 2^197; buyIn and quoteBuyIn compute 10 * usd and
    /// rely on this bound. Rounds down. Reverts: OracleGasShort if too little gas is left to forward the full call gas
    /// to a source.
    /// @param amount The ETH-like amount (18 decimals).
    /// @return usd The USDC equivalent (18 decimals), or 0.
    function ethUsdValue(uint256 amount) external view returns (uint256 usd);

    /// @notice Status and price of each source, as on-chain visible signals.
    /// @dev The return order (uniStatus, clStatus, uniPriceWad, clPriceWad) is the only order, and Lens OracleInfo uses
    /// the same order; the prices are the values that would enter the min; the source reads are shared with
    /// ethUsdValue. Both statuses take enum SourceStatus (UnrigTypes.sol); enums are written as uint8 in cross-contract
    /// interfaces, which leaves the ABI unchanged. Reverts: OracleGasShort as in ethUsdValue.
    /// @return uniStatus Status of the Uniswap V3 TWAP source (enum SourceStatus).
    /// @return clStatus Status of the Chainlink ETH/USD source (enum SourceStatus).
    /// @return uniPriceWad Uniswap TWAP price of one ETH in the pool's other token, scaled to 18 decimals and biased
    /// low; 0 unless uniStatus is OK.
    /// @return clPriceWad Chainlink price of one ETH in USD, scaled to 18 decimals; 0 unless clStatus is OK.
    function sourceStatus()
        external
        view
        returns (uint8 uniStatus, uint8 clStatus, uint256 uniPriceWad, uint256 clPriceWad);

    // ----- Constructor parameter getters (used by deployment checks) -----

    /// @notice The Chainlink ETH/USD feed.
    /// @return The feed address.
    function FEED() external view returns (address);

    /// @notice The Uniswap V3 pool used for the TWAP.
    /// @return The pool address.
    function POOL() external view returns (address);

    /// @notice The pool token that stands for ETH.
    /// @return The token address; one of the pool's two tokens.
    function POOL_ETH_TOKEN() external view returns (address);

    /// @notice The TWAP window.
    /// @return The window in seconds; never 0.
    function TWAP_WINDOW() external view returns (uint32);

    /// @notice The largest accepted age of the Chainlink answer.
    /// @return The maximum staleness in seconds; never 0.
    function MAX_STALENESS() external view returns (uint256);
}
