// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @title IUnrigToken
/// @notice The permanent $UNRIG token: an ERC-20 with a market-mint ledger shared by every protocol version's
/// minter, and a separate Early Rewards mint.
/// @dev The Token is deployed once and never replaced, so its events and views must be complete from the start.
/// Core contracts depend only on this interface; in every later version's source, this interface must be a subset of
/// the deployed Token ABI. There is no renounceOwnership.
interface IUnrigToken {
    // ----- ERC-20 (no hooks, pause or blacklist; transferFrom also emits Approval when the allowance is not type(uint256).max) -----

    /// @notice ERC-20 transfer, including mints (from = address(0)).
    /// @param from The sender.
    /// @param to The recipient.
    /// @param value The amount.
    event Transfer(address indexed from, address indexed to, uint256 value);

    /// @notice ERC-20 allowance change.
    /// @param owner The token owner.
    /// @param spender The spender.
    /// @param value The new allowance.
    event Approval(address indexed owner, address indexed spender, uint256 value);

    /// @notice ERC-20 total supply: everything minted so far.
    /// @return The total supply.
    function totalSupply() external view returns (uint256);

    /// @notice ERC-20 balance.
    /// @param a The account.
    /// @return The balance.
    function balanceOf(address a) external view returns (uint256);

    /// @notice ERC-20 transfer.
    /// @param to The recipient.
    /// @param value The amount.
    /// @return Always true; failures revert.
    function transfer(address to, uint256 value) external returns (bool);

    /// @notice ERC-20 allowance.
    /// @param owner_ The token owner.
    /// @param spender The spender.
    /// @return The allowance.
    function allowance(address owner_, address spender) external view returns (uint256);

    /// @notice ERC-20 approve.
    /// @param spender The spender.
    /// @param value The allowance.
    /// @return Always true; failures revert.
    function approve(address spender, uint256 value) external returns (bool);

    /// @notice ERC-20 transferFrom.
    /// @param from The sender.
    /// @param to The recipient.
    /// @param value The amount.
    /// @return Always true; failures revert.
    function transferFrom(address from, address to, uint256 value) external returns (bool);

    /// @notice ERC-20 decimals.
    /// @return The number of decimals.
    function decimals() external view returns (uint8);

    /// @notice ERC-20 name.
    /// @return The token name.
    function name() external view returns (string memory);

    /// @notice ERC-20 symbol.
    /// @return The token symbol.
    function symbol() external view returns (string memory);

    // ----- Minting ledger -----

    /// @notice Reserves up to `req` of the market-mint quota for the calling minter.
    /// @dev Caller must be a registered, effective minter; the grant is capped at the global available quota and does
    /// not revert when the quota is short. Reverts: NotMinter() if the caller is not registered;
    /// MinterNotEffective(effectiveAt) if it is not yet effective.
    /// @param req The amount requested.
    /// @return got The amount reserved (held by the caller).
    function reserve(uint256 req) external returns (uint256 got);

    /// @notice Returns `r` of the caller's reservation to the available quota.
    /// @dev Lowers held[msg.sender] and totalHeld() by r; an amount above held reverts ExceedsHeld(r, held), no
    /// truncation.
    /// @param r The amount released.
    function release(uint256 r) external;

    /// @notice Releases `r` of the caller's reservation and mints part of it to up to three recipients.
    /// @dev to = [Markets, treasury, team]; sum(amt) <= r <= held[msg.sender], otherwise ReserveMismatch; does not read
    /// the minter registry, no callbacks. r - sum(amt) returns to the available quota.
    /// @param r The amount released.
    /// @param to The recipients.
    /// @param amt The amount minted to each recipient.
    function releaseAndMint(uint256 r, address[3] calldata to, uint256[3] calldata amt) external;

    // ----- Minter registration (owner; append only; effective REG_DELAY seconds after registration; effective entries are never revoked, deleted or changed) -----

    /// @notice Registers a new minter (a new protocol version's Markets), effective REG_DELAY seconds later.
    /// @dev Reverts: NotOwner() if the caller is not the owner; ZeroAddress() if m is the zero address;
    /// AlreadyMinter(index) if m is already registered; TooManyMinters() if the registry is full.
    /// @param m The minter.
    function registerMinter(address m) external;

    /// @notice A minter was registered.
    /// @param index The registry index.
    /// @param minter The minter.
    /// @param effectiveAt When it becomes effective.
    event MinterRegistered(uint256 indexed index, address indexed minter, uint40 effectiveAt);

    /// @notice Revokes the last registration while it is not yet effective.
    /// @dev Owner only; only the last entry can be revoked (no gaps); only while `minterEffective(effectiveAt)` is
    /// false, so entry 0 (effective at construction) can never be revoked. After revocation `minterCount` drops by
    /// one; the address may register again, goes to the end and waits the full REG_DELAY again; the index is reused by
    /// the next entry. Reverts: NotOwner() if the caller is not the owner; NotLastEntry(index, count) if index is not
    /// the last entry; MinterAlreadyEffective(index, effectiveAt) if the entry is already effective.
    /// @param index The registry index; must be the last.
    function revokePendingMinter(uint256 index) external;

    /// @notice A pending minter registration was revoked.
    /// @param index The registry index.
    /// @param minter The minter.
    event MinterRevoked(uint256 indexed index, address indexed minter);

    // ----- Owner (fixed at construction; no transfer) -----

    /// @notice The owner, fixed at construction; it can only register and revoke pending minters.
    /// @return The owner address.
    function owner() external view returns (address);

    /// @notice Emitted once by the constructor as (0 -> owner) so that indexers can identify the owner.
    /// @param previousOwner Always address(0).
    /// @param newOwner The owner.
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ----- Ledger events (all carry the minter address) -----

    /// @notice A minter reserved quota.
    /// @param minter The minter.
    /// @param requested The amount requested.
    /// @param got The amount reserved.
    /// @param heldAfter The minter's reservation after the call.
    event Reserved(address indexed minter, uint256 requested, uint256 got, uint256 heldAfter);

    /// @notice A minter released reservation, by release or releaseAndMint.
    /// @param minter The minter.
    /// @param amount The amount released.
    /// @param heldAfter The minter's reservation after the call.
    event Released(address indexed minter, uint256 amount, uint256 heldAfter);

    /// @notice releaseAndMint minted to one recipient.
    /// @param minter The minter.
    /// @param to The recipient.
    /// @param amount The amount minted.
    event MarketMinted(address indexed minter, address indexed to, uint256 amount);

    // ----- Views (all O(1), never revert) -----

    /// @notice Number of minter registrations.
    /// @return The count.
    function minterCount() external view returns (uint256);

    /// @notice Minter registration i.
    /// @dev Out of range returns all zeros (no such entry).
    /// @param i The registry index.
    /// @return minter The minter.
    /// @return effectiveAt When it becomes (or became) effective.
    function minterAt(uint256 i) external view returns (address minter, uint40 effectiveAt);

    /// @notice The registration of `a`.
    /// @dev effective = minterEffective(effectiveAt) (its only definition is in UnrigTypes.sol); all zeros when not
    /// registered.
    /// @param a The address.
    /// @return registered Whether it is registered.
    /// @return index The registry index.
    /// @return effectiveAt When it becomes (or became) effective.
    /// @return effective Whether it is effective now.
    /// @return held Its current reservation.
    function minterStatus(address a)
        external
        view
        returns (bool registered, uint32 index, uint40 effectiveAt, bool effective, uint256 held);

    /// @notice The current reservation of minter `a`.
    /// @param a The minter.
    /// @return The amount held.
    function heldOf(address a) external view returns (uint256);

    /// @notice Total minted through the market-mint ledger (excludes the Ecosystem Fund supply and Early Rewards).
    /// @return The amount minted.
    function minted() external view returns (uint256);

    /// @notice Total reserved by all minters and not yet released.
    /// @return The amount held.
    function totalHeld() external view returns (uint256);

    /// @notice Market-mint quota still free: MARKET_MINT_CAP - minted - totalHeld.
    /// @return The available amount.
    function available() external view returns (uint256);

    /// @notice The total supply cap (WP Ch.6, "Total Supply and Issuance").
    /// @return The cap.
    function HARD_CAP() external view returns (uint256);

    /// @notice The Ecosystem Fund supply minted at construction.
    /// @return The amount.
    function ECOSYSTEM_FUND_SUPPLY() external view returns (uint256);

    /// @notice Cap of the market-mint ledger.
    /// @return The cap.
    function MARKET_MINT_CAP() external view returns (uint256);

    /// @notice Cap of the Early Rewards mint.
    /// @return The cap.
    function EARLY_REWARDS_CAP() external view returns (uint256);

    /// @notice Delay between registering a minter and it becoming effective.
    /// @return The delay in seconds.
    function REG_DELAY() external view returns (uint256);

    // ----- Early Rewards mint (WP Ch.6, "Early Rewards") -----

    /// @notice Mints unlocked Early Rewards to `to`.
    /// @dev Only earlyRewards() may call. Mints to `to` outside the market-mint ledger: minted(), reserve and release
    /// are untouched; earlyRewardsMinted() + amount must stay <= EARLY_REWARDS_CAP(), otherwise
    /// EarlyRewardsCapExceeded. Reverts NotEarlyRewards for any other caller.
    /// @param to The recipient.
    /// @param amount The amount.
    function mintEarlyRewards(address to, uint256 amount) external;

    /// @notice Total minted by mintEarlyRewards.
    /// @return The amount.
    function earlyRewardsMinted() external view returns (uint256);

    /// @notice Early Rewards were minted.
    /// @param to The recipient.
    /// @param amount The amount.
    event EarlyRewardsMinted(address indexed to, uint256 amount);

    // ----- Constructor-parameter getters (deployment checks read only these) -----
    // ecosystemFund() received the 2.5 billion Ecosystem Fund supply at construction (the only pre-mint);
    // earlyRewards() is the only caller of mintEarlyRewards; genesisMinter() == minterAt(0).minter.
    // None of the three can change after deployment. The Token is deployed once, so a getter missing from the first
    // version can never be added. Registering a minter (registerMinter) also lets it book Early Rewards: EarlyRewards
    // accepts allocate/credit from any effective minter.

    /// @notice The Ecosystem Fund, which received the 2.5 billion Ecosystem Fund supply at construction.
    /// @return The fund address.
    function ecosystemFund() external view returns (address);

    /// @notice The EarlyRewards contract, the only caller of mintEarlyRewards.
    /// @return The EarlyRewards address.
    function earlyRewards() external view returns (address);

    /// @notice The first minter, effective at construction; equals minterAt(0).minter.
    /// @return The genesis minter.
    function genesisMinter() external view returns (address);
}
