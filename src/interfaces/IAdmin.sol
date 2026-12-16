// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IAdmin
/// @notice Per-version administration: the owner's market-creation switch, the promoter registry, and the fixed
/// addresses (UMA adapter, Protocol Treasury, team) that this version's contracts read.
/// @dev All views are O(1) and never revert; Admin makes no external calls.
/// The owner is fixed at construction (immutable): there is no ownership transfer and no renounceOwnership.
/// The UMA adapter, treasury and team addresses are immutable: no function can change them after deployment.
/// Using a different UMA adapter requires deploying a new version, which applies only to markets created there.
interface IAdmin {
    // ----- Read by this version's contracts -----

    /// @notice The single UMA adapter fixed at deployment.
    /// @dev Immutable; never changes, never zero. Read by Outcome.initiateUma and by Lens.
    /// @return The UMA adapter address.
    function umaAdapter() external view returns (address);

    /// @notice The Protocol Treasury address.
    /// @return The treasury address; never zero.
    function treasury() external view returns (address);

    /// @notice The team address.
    /// @return The team address; never zero and never equal to the treasury.
    function team() external view returns (address);

    /// @notice The promoter id registered for an address.
    /// @param a The address to look up.
    /// @return The promoter id; 0 = not registered.
    function promoterId(address a) external view returns (uint32);

    /// @notice The address registered under a promoter id.
    /// @param id The promoter id.
    /// @return The promoter address; the zero address if the id is not registered.
    function promoterAt(uint32 id) external view returns (address);

    // ----- Other views -----

    /// @notice Whether new market creation is stopped.
    /// @dev True from deployment until the owner resumes creation with setNewMarketsStopped(false).
    /// @return True if new market creation is stopped.
    function newMarketsStopped() external view returns (bool);

    /// @notice The number of registered promoters.
    /// @return The number of promoters; ids run from 1 to this value.
    function promoterCount() external view returns (uint32);

    /// @notice The owner (a multisig), fixed at construction.
    /// @return The owner address.
    function owner() external view returns (address);

    // ----- Anyone -----

    /// @notice Registers the caller as a promoter and assigns the next id.
    /// @dev The assigned id is in the PromoterRegistered event and in promoterId(caller).
    /// Reverts: AlreadyPromoter(id) if the caller is already registered (id = its id); TooManyPromoters if
    /// promoterCount is already type(uint32).max.
    function registerPromoter() external;

    // ----- Owner (multisig) -----

    /// @notice Stops (true) or resumes (false) the creation of new markets.
    /// @dev The owner's only entry point (WP Ch.9). Markets already created are not affected.
    /// Reverts: NotOwner if the caller is not the owner.
    /// @param stopped True to stop new market creation, false to resume it.
    function setNewMarketsStopped(bool stopped) external;

    // ----- Events -----

    /// @notice New market creation was stopped or resumed.
    /// @dev Also emitted once by the constructor as (true), so that indexers get the initial state.
    /// @param stopped The new value of newMarketsStopped.
    event NewMarketsStoppedSet(bool stopped);

    /// @notice An address registered as a promoter.
    /// @param promoter The promoter address.
    /// @param id The id assigned to it.
    event PromoterRegistered(address indexed promoter, uint32 id);

    /// @notice Ownership event, emitted once by the constructor as (address(0), owner) so that indexers can identify
    /// the owner.
    /// @param previousOwner Always address(0).
    /// @param newOwner The owner.
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);
}
