// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {Erc20Oz} from "./base/Erc20Oz.sol";
import {UnrigMintLedger} from "./base/UnrigMintLedger.sol";
import "./interfaces/UnrigErrors.sol";

/// @title Token
/// @notice The $UNRIG token.
/// @dev Token itself holds the immutables behind the getters ecosystemFund(), earlyRewards() and genesisMinter(),
/// the constructor, the `_ledgerMint` hook and the Early Rewards mint. The ERC-20 is in `base/Erc20Oz.sol`;
/// the market-mint ledger is in `base/UnrigMintLedger.sol`.
///
/// Supply (WP Ch.6, "Total Supply and Issuance"): 42.5 billion minted by markets through the ledger, 5 billion Early
/// Rewards minted only through mintEarlyRewards (caller: EarlyRewards), 2.5 billion minted once here to the Ecosystem
/// Fund. Nothing else is pre-minted.
///
/// The inheritance order is fixed: with `is Erc20Oz, UnrigMintLedger`, storage is allocated
/// most-base first. Swapping the two bases moves the whole storage layout.
///
/// Storage layout: `_balances, _allowances, _totalSupply, tally, entries, minterOf, _earlyRewardsMinted` (seven slots).
/// @custom:security-contact security@unrig.io
contract Token is Erc20Oz, UnrigMintLedger {
    // ----- Immutables behind the getters of the same name -----
    address internal immutable _ecosystemFund;
    address internal immutable _earlyRewards;
    address internal immutable _genesisMinter;

    /// Total minted through mintEarlyRewards; never exceeds _EARLY_REWARDS_CAP. Not part of tally.minted
    /// (the market mint that ends the early stage excludes Early Rewards).
    uint256 internal _earlyRewardsMinted;

    // ----- Constructor -----
    /// @dev Emits OwnershipTransferred(address(0), owner_) and MinterRegistered(0, genesisMinter_, block.timestamp)
    /// (UnrigMintLedger), then Transfer(address(0), ecosystemFund_, 2.5 billion $UNRIG), the only pre-mint.
    /// Reverts, in this order: ZeroAddress if owner_ or genesisMinter_ is the zero address (UnrigMintLedger);
    /// ZeroAddress if ecosystemFund_ or earlyRewards_ is the zero address; RolesNotDistinct if ecosystemFund_ ==
    /// earlyRewards_.
    /// @param owner_ The owner, fixed at construction; it can only register and revoke pending minters.
    /// @param ecosystemFund_ The Ecosystem Fund, which receives the 2.5 billion Ecosystem Fund supply here.
    /// @param earlyRewards_ The EarlyRewards contract, the only caller of mintEarlyRewards.
    /// @param genesisMinter_ The first minter, effective at construction (minterAt(0)).
    constructor(address owner_, address ecosystemFund_, address earlyRewards_, address genesisMinter_)
        UnrigMintLedger(owner_, genesisMinter_)
    {
        // The base constructor already checks `owner_` and `genesisMinter_` (it needs them to
        // register the genesis minter); only the other two are checked here.
        if (ecosystemFund_ == address(0) || earlyRewards_ == address(0)) revert ZeroAddress();
        // The Ecosystem Fund (holder of the 2.5 billion) and EarlyRewards (sole caller of mintEarlyRewards)
        // are different contracts; both are immutable, so a shared address could never be split afterwards.
        if (ecosystemFund_ == earlyRewards_) revert RolesNotDistinct();
        _ecosystemFund = ecosystemFund_;
        _earlyRewards = earlyRewards_;
        _genesisMinter = genesisMinter_;
        // Owner setup and genesis-minter registration happen in the base constructor and must
        // not be repeated here.
        // The only pre-mint (WP Ch.6, "Total Supply and Issuance", WP Ch.6, "Ecosystem Fund").
        _mint(ecosystemFund_, _ECOSYSTEM_FUND_SUPPLY);
    }

    /// @dev The ledger's mint hook: the ERC-20 `_mint`.
    function _ledgerMint(address to, uint256 amount) internal override {
        _mint(to, amount);
    }

    // ----- Early Rewards mint -----

    function mintEarlyRewards(address to, uint256 amount) external {
        if (msg.sender != _earlyRewards) revert NotEarlyRewards();
        uint256 m = _earlyRewardsMinted + amount;
        if (m > _EARLY_REWARDS_CAP) revert EarlyRewardsCapExceeded(amount, _EARLY_REWARDS_CAP - _earlyRewardsMinted);
        _earlyRewardsMinted = m;
        _mint(to, amount);
        emit EarlyRewardsMinted(to, amount);
    }

    function earlyRewardsMinted() external view returns (uint256) {
        return _earlyRewardsMinted;
    }

    function ecosystemFund() external view returns (address) {
        return _ecosystemFund;
    }

    function earlyRewards() external view returns (address) {
        return _earlyRewards;
    }

    function genesisMinter() external view returns (address) {
        return _genesisMinter;
    }
}
