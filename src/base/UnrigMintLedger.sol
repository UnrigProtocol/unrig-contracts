// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IUnrigToken} from "../interfaces/IUnrigToken.sol";
import {minterEffective} from "../interfaces/UnrigTypes.sol";
import "../interfaces/UnrigErrors.sol";

/// @title UnrigMintLedger
/// @notice Mint ledger module of the Token.
/// @dev No reentrancy lock: the three ledger functions only write this contract's storage, make no
/// callbacks and read no external contract; the minting in `releaseAndMint` is an internal
/// balance write.
abstract contract UnrigMintLedger is IUnrigToken {
    // ----- Constants (supply figures: WP Ch.6, "Total Supply and Issuance") -----
    // _HARD_CAP = _MARKET_MINT_CAP + _EARLY_REWARDS_CAP + _ECOSYSTEM_FUND_SUPPLY.
    // A newly registered minter becomes effective _REG_DELAY (168 hours = 7 days, WP Ch.9) after registration.
    uint256 internal constant _HARD_CAP = 50_000_000_000e18;
    uint256 internal constant _ECOSYSTEM_FUND_SUPPLY = 2_500_000_000e18;
    uint256 internal constant _MARKET_MINT_CAP = 42_500_000_000e18;
    uint256 internal constant _EARLY_REWARDS_CAP = 5_000_000_000e18;
    uint256 internal constant _REG_DELAY = 168 hours;

    // ----- Owner: immutable, set in the constructor; no function transfers it -----
    address internal immutable _owner;

    // ----- Mint ledger storage -----

    struct Tally {
        uint128 minted;
        uint128 totalHeld;
    }

    Tally internal tally; // one slot

    struct Entry {
        address minter;
        uint40 effectiveAt;
    } // 200 bits, one slot per entry

    Entry[] internal entries;

    struct MinterState {
        uint40 effectiveAt;
        uint32 indexPlus1;
        uint184 held;
    } // 256 bits

    mapping(address => MinterState) internal minterOf;

    /// @dev Implemented by the concrete ERC-20 contract as its `_mint`.
    /// The module never touches balances and does not pre-mint; the Token mints the Ecosystem Fund supply
    /// in its own constructor.
    function _ledgerMint(address to, uint256 amount) internal virtual;

    /// @dev Module constructor: sets the owner and registers the genesis minter, effective immediately. Emits
    /// OwnershipTransferred(address(0), owner_) and MinterRegistered(0, genesisMinter_, block.timestamp).
    /// Reverts: ZeroAddress if owner_ or genesisMinter_ is the zero address.
    /// @param owner_ The owner.
    /// @param genesisMinter_ The first minter.
    constructor(address owner_, address genesisMinter_) {
        if (owner_ == address(0) || genesisMinter_ == address(0)) revert ZeroAddress();
        _owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
        uint40 nowT = uint40(block.timestamp);
        entries.push(Entry(genesisMinter_, nowT));
        minterOf[genesisMinter_] = MinterState(nowT, 1, 0);
        emit MinterRegistered(0, genesisMinter_, nowT);
    }

    // --------------------- Mint ledger ---------------------

    /// @inheritdoc IUnrigToken
    function reserve(uint256 req) external returns (uint256 got) {
        MinterState memory s = minterOf[msg.sender];
        if (s.effectiveAt == 0) revert NotMinter();
        if (!minterEffective(s.effectiveAt)) revert MinterNotEffective(s.effectiveAt);
        if (req == 0) return 0;
        Tally memory t = tally;
        uint256 avail = _MARKET_MINT_CAP - uint256(t.minted) - uint256(t.totalHeld);
        got = req < avail ? req : avail;
        if (got > 0) {
            s.held = uint184(uint256(s.held) + got);
            t.totalHeld = uint128(uint256(t.totalHeld) + got);
            minterOf[msg.sender] = s;
            tally = t;
        }
        emit Reserved(msg.sender, req, got, s.held);
    }

    /// @inheritdoc IUnrigToken
    function release(uint256 r) external {
        if (r == 0) return;
        MinterState memory s = minterOf[msg.sender];
        if (r > s.held) revert ExceedsHeld(r, s.held);
        s.held = uint184(uint256(s.held) - r);
        Tally memory t = tally;
        t.totalHeld = uint128(uint256(t.totalHeld) - r);
        minterOf[msg.sender] = s;
        tally = t;
        emit Released(msg.sender, r, s.held);
    }

    /// @inheritdoc IUnrigToken
    function releaseAndMint(uint256 r, address[3] calldata to, uint256[3] calldata amt) external {
        MinterState memory s = minterOf[msg.sender];
        uint256 sum;
        unchecked {
            for (uint256 k; k < 3; ++k) {
                uint256 ns = sum + amt[k]; // saturating add: the sum never wraps
                sum = ns < sum ? type(uint256).max : ns;
            }
        }
        if (sum > r) revert ReserveMismatch(sum, r, s.held);
        if (r > s.held) revert ReserveMismatch(sum, r, s.held);
        if (r == 0) return; // amt is all zero here
        s.held = uint184(uint256(s.held) - r);
        Tally memory t = tally;
        t.totalHeld = uint128(uint256(t.totalHeld) - r);
        t.minted = uint128(uint256(t.minted) + sum);
        minterOf[msg.sender] = s;
        tally = t;
        emit Released(msg.sender, r, s.held);
        for (uint256 k; k < 3; ++k) {
            uint256 a = amt[k];
            if (a > 0) {
                _ledgerMint(to[k], a);
                emit MarketMinted(msg.sender, to[k], a);
            }
        }
    }

    // --------------------- Minter registry ---------------------

    /// @inheritdoc IUnrigToken
    function registerMinter(address m) external {
        if (msg.sender != _owner) revert NotOwner();
        if (m == address(0)) revert ZeroAddress();
        MinterState memory s = minterOf[m];
        if (s.effectiveAt != 0) revert AlreadyMinter(uint256(s.indexPlus1) - 1);
        uint256 i = entries.length;
        if (i >= type(uint32).max) revert TooManyMinters();
        uint40 e = uint40(block.timestamp + _REG_DELAY);
        entries.push(Entry(m, e));
        minterOf[m] = MinterState(e, uint32(i + 1), 0);
        emit MinterRegistered(i, m, e);
    }

    /// @inheritdoc IUnrigToken
    function revokePendingMinter(uint256 index) external {
        if (msg.sender != _owner) revert NotOwner();
        uint256 n = entries.length;
        if (index + 1 != n) revert NotLastEntry(index, n);
        Entry memory e = entries[index];
        if (minterEffective(e.effectiveAt)) revert MinterAlreadyEffective(index, e.effectiveAt);
        entries.pop();
        delete minterOf[e.minter];
        emit MinterRevoked(index, e.minter);
    }

    // --------------------- Views (all O(1), never revert) ---------------------

    /// @inheritdoc IUnrigToken
    function minterCount() external view returns (uint256) {
        return entries.length;
    }

    /// @inheritdoc IUnrigToken
    function minterAt(uint256 i) external view returns (address minter, uint40 effectiveAt) {
        if (i < entries.length) {
            Entry memory e = entries[i];
            return (e.minter, e.effectiveAt);
        }
        return (address(0), 0); // out of range: all zero
    }

    /// @inheritdoc IUnrigToken
    function minterStatus(address a)
        external
        view
        returns (bool registered, uint32 index, uint40 effectiveAt, bool effective, uint256 held)
    {
        MinterState memory s = minterOf[a];
        if (s.effectiveAt == 0) return (false, 0, 0, false, 0);
        return (true, s.indexPlus1 - 1, s.effectiveAt, minterEffective(s.effectiveAt), s.held);
    }

    /// @inheritdoc IUnrigToken
    function heldOf(address a) external view returns (uint256) {
        return minterOf[a].held;
    }

    /// @inheritdoc IUnrigToken
    function minted() external view returns (uint256) {
        return tally.minted;
    }

    /// @inheritdoc IUnrigToken
    function totalHeld() external view returns (uint256) {
        return tally.totalHeld;
    }

    /// @inheritdoc IUnrigToken
    function available() external view returns (uint256) {
        Tally memory t = tally;
        return _MARKET_MINT_CAP - uint256(t.minted) - uint256(t.totalHeld);
    }

    /// @inheritdoc IUnrigToken
    function owner() external view returns (address) {
        return _owner;
    }

    /// @inheritdoc IUnrigToken
    function HARD_CAP() external pure returns (uint256) {
        return _HARD_CAP;
    }

    /// @inheritdoc IUnrigToken
    function ECOSYSTEM_FUND_SUPPLY() external pure returns (uint256) {
        return _ECOSYSTEM_FUND_SUPPLY;
    }

    /// @inheritdoc IUnrigToken
    function MARKET_MINT_CAP() external pure returns (uint256) {
        return _MARKET_MINT_CAP;
    }

    /// @inheritdoc IUnrigToken
    function EARLY_REWARDS_CAP() external pure returns (uint256) {
        return _EARLY_REWARDS_CAP;
    }

    /// @inheritdoc IUnrigToken
    function REG_DELAY() external pure returns (uint256) {
        return _REG_DELAY;
    }
}
