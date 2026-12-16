// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IUmaAdapter
/// @notice Submits UMA assertions for Outcome and forwards the UMA Optimistic Oracle V3 (OOv3) resolutions back to it.
/// @dev A single adapter is fixed at deployment (Admin.umaAdapter()); Outcome sends every UMA request to it.
/// At the end of every transaction the adapter's WETH balance and its allowance to OOv3 are back to 0;
/// there is no try/catch on any path.
interface IUmaAdapter {
    /// @notice Submits an assertion that `option` is the result of market `mid`, posting the UMA bond in WETH.
    /// @dev Only OUTCOME; bond = OO.getMinimumBond(WETH); requires bond > 0 and msg.value == bond; requester is the
    /// asserter. Failures: OnlyOutcome if the caller is not OUTCOME; UmaCurrencyUnsupported if bond is 0;
    /// BondAmountMismatch(required) if msg.value != bond; OOv3 reverts bubble up.
    /// @param mid The market id.
    /// @param option The asserted option index (n = Void).
    /// @param n The market's number of creator options.
    /// @param requester The asserter: receives the bond back, or loses it, under the OOv3 rules.
    /// @return assertionId The OOv3 assertion id.
    function submit(uint256 mid, uint8 option, uint8 n, address requester)
        external
        payable
        returns (bytes32 assertionId);

    /// @notice OOv3 callback: an assertion was settled.
    /// @dev Only OO (the OOv3 callback signature, unchanged); the only revert is OnlyOracle. A known id is forwarded to
    /// Outcome.deliverUma; an unknown id emits ForeignAssertionIgnored and returns.
    /// @param assertionId The assertion id.
    /// @param assertedTruthfully Whether the assertion was confirmed.
    function assertionResolvedCallback(bytes32 assertionId, bool assertedTruthfully) external;

    /// @notice OOv3 callback: an assertion was disputed.
    /// @dev Only OO; the only revert is OnlyOracle. Emits AssertionDisputed and does not call Outcome.
    /// @param assertionId The assertion id.
    function assertionDisputedCallback(bytes32 assertionId) external;

    /// @notice The market and option of an assertion this adapter submitted.
    /// @dev For indexers and Lens; an unknown id returns known = false.
    /// @param assertionId The assertion id.
    /// @return mid The market id.
    /// @return option The asserted option index.
    /// @return known Whether this adapter submitted the assertion.
    function recOf(bytes32 assertionId) external view returns (uint256 mid, uint8 option, bool known);

    /// @notice The bond a UMA request must carry as msg.value.
    /// @dev The same _bond() that submit checks (OO.getMinimumBond(WETH)); frontends use it to fill msg.value.
    /// @return The required bond in wei.
    function requiredBond() external view returns (uint256);

    /// @notice The UMA Optimistic Oracle V3.
    /// @return The OOv3 address.
    function OO() external view returns (address);

    /// @notice The WETH token used as the bond currency.
    /// @return The WETH address.
    function WETH() external view returns (address);

    /// @notice This version's Outcome contract, the only caller of submit.
    /// @return The Outcome address.
    function OUTCOME() external view returns (address);

    /// @notice This version's Markets contract (the market text is read from it to build the claim).
    /// @return The Markets address.
    function MARKETS() external view returns (address);

    /// @notice The UMA price identifier of every assertion.
    /// @return The identifier.
    function IDENTIFIER() external view returns (bytes32);

    /// @notice The OOv3 liveness of every assertion.
    /// @return The liveness in seconds.
    function LIVENESS() external view returns (uint64);

    /// @notice OOv3 settled an assertion of this adapter; the result was forwarded to Outcome.deliverUma.
    /// @param assertionId The assertion id.
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @param truthful Whether the assertion was confirmed.
    event AssertionResolved(bytes32 indexed assertionId, uint256 indexed mid, uint8 option, bool truthful);

    /// @notice OOv3 reported a dispute of an assertion.
    /// @param assertionId The assertion id.
    /// @param mid The market id (0 if unknown).
    /// @param option The asserted option index (0 if unknown).
    /// @param known Whether this adapter submitted the assertion.
    event AssertionDisputed(bytes32 indexed assertionId, uint256 indexed mid, uint8 option, bool known);

    /// @notice A resolution callback arrived for an assertion this adapter did not submit; it was ignored.
    /// @param assertionId The assertion id.
    event ForeignAssertionIgnored(bytes32 indexed assertionId);
}
