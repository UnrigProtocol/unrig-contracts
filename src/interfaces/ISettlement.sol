// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayOut, ClaimItem, ItemResult, Receipt, PreviewBlock, SettleRecord} from "./UnrigTypes.sol";
import {Entitlement, ReferralItem} from "./LensTypes.sol";

/// @title ISettlement
/// @notice Per-version settlement: turns a locked (or governance-failed) market into a fixed settlement record.
/// @dev Settlement implements both ISettlement and IClaims; the manifest's `claims` entry is the Settlement address.
/// ReferralItem is defined only in LensTypes.sol; Settlement and Lens use the same type.
interface ISettlement {
    /// @notice Settles market `mid`. Anyone may call; settlement is lazy, and the first claim settles automatically
    /// first.
    /// @dev User write entry point (signature fixed across versions, manifest name settlement).
    /// Reverts: AlreadySettled(mid) if already settled; MarketNotFound(mid) if the market does not exist;
    /// NotSettleable(mid) while the market is open or resolving; Reentrant() on reentry.
    /// @param mid The market id.
    function settle(uint256 mid) external;

    /// @notice The settlement record of market `mid`, stored or computed.
    /// @dev Settled: (stored record, true, predicate status); not settled but LOCKED or GOV_FAILED: (computed record,
    /// false, predicate status); otherwise: (all zeros, false, predicate status). status is enum Status. Never reverts.
    /// @param mid The market id.
    /// @return r The settlement record (see SettleRecord).
    /// @return settled Whether the record is stored.
    /// @return status The resolution status (enum Status).
    function record(uint256 mid) external view returns (SettleRecord memory r, bool settled, uint8 status);

    /// @notice This version's Markets contract.
    /// @return The Markets address.
    function MARKETS() external view returns (address);

    /// @notice This version's Outcome contract.
    /// @return The Outcome address.
    function OUTCOME() external view returns (address);

    /// @notice This version's Admin contract.
    /// @return The Admin address.
    function ADMIN() external view returns (address);
    // Settlement also has the CONVERTER() constructor-parameter getter, see IClaims.

    /// @notice A market was settled, by settle or inline by the first claim.
    /// @param mid The market id.
    /// @param mode The settlement mode (enum Mode).
    /// @param result The resolution result (option index; n = Void).
    /// @param source The result source (enum Source).
    /// @param lockAt When the result locked.
    /// @param gross Total principal plus the penalty pool (WP Ch.2).
    /// @param fee The protocol fee.
    /// @param mint The $UNRIG minted for the market.
    /// @param g Total winner weight (SettleRecord.Gw).
    /// @param pUsed Always 0 in this version.
    event Settled(
        uint256 indexed mid,
        uint8 mode,
        uint8 result,
        uint8 source,
        uint40 lockAt,
        uint256 gross,
        uint256 fee,
        uint256 mint,
        uint256 g,
        uint256 pUsed
    );
}

/// @title IClaims
/// @notice Per-version claims: pays positions, bonds, creator fees and referral shares of settled markets.
interface IClaims {
    /// @notice Claims a batch of items for msg.sender and pays the total out on the chosen rails.
    /// @dev User write entry point (signature fixed across versions, manifest name claims): pays only msg.sender.
    /// ALREADY_CLAIMED / NOTHING_OWED are returned per item (NOT_READY is never returned; that case reverts as below);
    /// a malformed item reverts InvalidClaimItem(index), an item that is not locked or whose finalization is incomplete
    /// reverts ItemNotClaimable(index, mid, kind), and a nonexistent market reverts MarketNotFound(mid), each for the
    /// whole call; a batch that pays nothing reverts NothingToClaim; no try/catch.
    /// @param items The items to claim (see ClaimItem).
    /// @param out The pay-out rails (see PayOut).
    /// @return results One result per item, in order (see ItemResult).
    /// @return receipt The totals paid (see Receipt).
    function claim(ClaimItem[] calldata items, PayOut calldata out)
        external
        returns (ItemResult[] memory results, Receipt memory receipt);

    /// @notice What claim(items, out) would pay `user` now, and what would block it.
    /// @dev Shares _entitled and the claimed-bit checks with execution; never reverts.
    /// An item whose finalization is incomplete is reported here as `NOT_READY` with block reason ITEM_NOT_CLAIMABLE
    /// (`claim` reverts on the same item), so a frontend can assemble a batch that will succeed before sending it;
    /// `finalizedReady` only goes false -> true, so a race only works in the caller's favor.
    /// @param user The claimant.
    /// @param items The items to preview.
    /// @param out The pay-out rails.
    /// @return results One result per item, in order.
    /// @return receipt The totals that would be paid.
    /// @return blocks The reasons the call would revert; empty if it would succeed (see PreviewBlock).
    function previewClaim(address user, ClaimItem[] calldata items, PayOut calldata out)
        external
        view
        returns (ItemResult[] memory results, Receipt memory receipt, PreviewBlock[] memory blocks);

    /// @notice Everything `user` is entitled to in market `mid`.
    /// @dev The entitlement rules live only here; Lens claimBreakdown only forwards.
    /// @param mid The market id.
    /// @param user The account.
    /// @return The entitlement (see Entitlement).
    function entitlementOf(uint256 mid, address user) external view returns (Entitlement memory);

    /// @notice A page of the referral items of `promoter` in market `mid`.
    /// @dev The promoter is passed by address (its external identifier); pagination: next == 0 means there is no next
    /// page; count == 0 returns an empty array and next = from.
    /// @param mid The market id.
    /// @param promoter The promoter address.
    /// @param from The first option index of the page.
    /// @param count The page size.
    /// @return items The referral items (see ReferralItem).
    /// @return next The `from` of the next page, or 0.
    function referralItems(uint256 mid, address promoter, uint256 from, uint256 count)
        external
        view
        returns (ReferralItem[] memory items, uint256 next);

    /// @notice Raw claimed bits of `user` in market `mid`.
    /// @dev Bit 1 POSITION (the pid == 0 key), bit 2 BOND, bit 4 CREATOR_FEE, bit 8 CREATOR_BOND.
    /// @param mid The market id.
    /// @param user The account.
    /// @return The claimed bits.
    function claimedOf(uint256 mid, address user) external view returns (uint8);

    /// @notice Whether the position key (user, pid) of market `mid` has been claimed.
    /// @dev Raw claimed bit of a promoted position key (pid != 0), stored as positionClaimed[mid][user][pid].
    /// Lens needs it to fill PositionInfo.claimed, and only Settlement holds this bit: bit 1 of claimedOf covers only
    /// the pid == 0 key, so for a user with several promoted keys it would show claimed keys as unclaimed.
    /// For pid == 0 it returns claimedOf(mid, user) & 1 != 0, so both paths give the same answer (callers need not
    /// branch). Reads raw storage only, computes no amounts and changes no behavior; a raw getter like claimedOf /
    /// referralClaimedOf.
    /// @param mid The market id.
    /// @param user The account.
    /// @param pid The promoter id of the position key (0 = no promoter).
    /// @return Whether that key has been claimed.
    function positionClaimedOf(uint256 mid, address user, uint32 pid) external view returns (bool);

    /// @notice Raw referral claimed bits of promoter `pid` in market `mid`.
    /// @dev Bit i = promoter id pid has claimed on option i.
    /// @param mid The market id.
    /// @param pid The promoter id.
    /// @return The claimed bits.
    function referralClaimedOf(uint256 mid, uint32 pid) external view returns (uint256);

    /// @notice The Converter used for USDC and ETH payouts.
    /// @dev previewClaim reads the USDC rail status from it.
    /// @return The Converter address.
    function CONVERTER() external view returns (address);

    /// @notice This version's Markets contract.
    /// @return The Markets address.
    function MARKETS() external view returns (address);

    /// @notice An item was processed by claim.
    /// @param mid The market id.
    /// @param user The claimant.
    /// @param kind The item kind (enum ItemKind).
    /// @param a Item field a (see ClaimItem).
    /// @param b Item field b (see ClaimItem).
    /// @param status The item status (enum ItemStatus).
    event ItemClaimed(uint256 indexed mid, address indexed user, uint8 kind, uint256 a, uint256 b, uint8 status);
}
