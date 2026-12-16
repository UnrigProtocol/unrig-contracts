// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayIn, MarketMeta} from "./UnrigTypes.sol";

/// @title IMarketFactory
/// @notice Per-version entry point for creating markets.
/// @dev Gate order: NewMarketsStopped -> VersionNotEffective -> parameters.
/// Parameters use narrow types: uint40 itself bounds the timestamps, so there is no separate range check.
/// The version gate reads Token.minterStatus(MARKETS).effective (= minterEffective, UnrigTypes.sol).
/// The event MarketRegistered is emitted by Markets.registerMarket; MarketMetadata is emitted here.
interface IMarketFactory {
    /// @notice Display metadata of a new market, emitted unchanged from createMarket's `meta` (see MarketMeta).
    /// @dev Not stored, not validated, not part of the text hash; no rule reads it.
    /// @param mid The market id.
    /// @param creator The market creator (msg.sender of createMarket).
    /// @param locale Language of the market text.
    /// @param topicIndex Index into the frontend's topic list.
    /// @param regionIndex Index into the frontend's region list.
    /// @param locales Display locales.
    /// @param customTags Creator-supplied tags.
    /// @param iconCID Thumbnail content identifier.
    event MarketMetadata(
        uint256 indexed mid,
        address indexed creator,
        bytes2 locale,
        uint8 topicIndex,
        uint8 regionIndex,
        bytes2[] locales,
        string[] customTags,
        string iconCID
    );

    /// @notice Creates a market. The caller becomes its creator and pays the creation fee plus the creator's bond
    /// (Markets.CREATE_FEE() + Markets.BOND(), in the stable asset; WP Ch.3).
    /// @dev User entry point (ABI frozen). Checks the gates, the parameters and the text (strict UTF-8; no option label
    /// may collide with the reserved Void naming), stores the text in chunk contracts, and registers the market in
    /// Markets, which collects the payment and emits MarketRegistered; then emits MarketMetadata.
    /// Reverts: NewMarketsStopped if Admin has new market creation stopped; VersionNotEffective(effectiveAt) if Markets
    /// is not yet an effective minter of the Token; OptionCountOutOfRange(n) if the label count is outside the bounds
    /// of WP Ch.3; UnsupportedAsset(assetIdx) if assetIdx is neither STABLE nor ETHLIKE; StartInPast if startTime is
    /// before block.timestamp; InvalidTimeRange if endTime is not after startTime; EmptyTitle, EmptyDescription or
    /// EmptyOptionLabel(k) if that text is empty; InvalidUtf8 if a text field is not strict UTF-8;
    /// ReservedOptionLabel(k) if label k collides with the reserved Void naming; ChunkDeployFailed(k) if storing chunk
    /// k fails; and the payment errors of Markets.registerMarket.
    /// @param assetIdx The market's denomination asset: 0 = STABLE, 1 = ETHLIKE.
    /// @param startTime When trading opens; not in the past.
    /// @param endTime When the market expires; after startTime.
    /// @param title The market title; non-empty UTF-8.
    /// @param description The market rules; non-empty UTF-8. Together with the title, the sole authoritative text.
    /// @param optionLabels One non-empty UTF-8 label per option (WP Ch.3 bounds the count).
    /// @param payIn How the caller pays (enum PayIn).
    /// @param meta Display metadata, emitted unchanged.
    /// @return mid The new market id.
    function createMarket(
        uint8 assetIdx,
        uint40 startTime,
        uint40 endTime,
        string calldata title,
        string calldata description,
        string[] calldata optionLabels,
        PayIn payIn,
        MarketMeta calldata meta
    ) external returns (uint256 mid);

    /// @notice This version's Markets contract.
    /// @return The Markets address.
    function MARKETS() external view returns (address);

    /// @notice This version's Admin contract.
    /// @return The Admin address.
    function ADMIN() external view returns (address);

    /// @notice The $UNRIG token.
    /// @return The token address.
    function TOKEN() external view returns (address);
}
