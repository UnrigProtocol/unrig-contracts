// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IEarlyRewards} from "./interfaces/IEarlyRewards.sol";
import {IUnrigToken} from "./interfaces/IUnrigToken.sol";
import {FixedPointMathLib} from "./lib/FixedPointMathLib.sol";
// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).
import {ZeroAddress, NotMinter, MinterNotEffective} from "./interfaces/UnrigErrors.sol";

/// @title EarlyRewards
/// @notice Early Rewards accounting (WP Ch.6, "Early Rewards").
/// @dev Deployed once with the Token (Token.earlyRewards() == this); no owner, not upgradeable, no admin entry point.
/// Accrue first, mint on unlock (see IEarlyRewards). The minting right and the 5 billion cap are separate from
/// the market-mint ledger: this contract mints only through Token.mintEarlyRewards, which is capped at 5 billion
/// on the Token side as well.
///
/// Early stage: from deployment until Token.minted() (market mints of every version, including the Protocol
/// Treasury's and the Founding Team's shares, excluding Early Rewards) reaches 1 billion. A market whose mint
/// crosses the line earns Early Rewards only for the part below the line. Since traders, creator and promoters
/// get 80% of every mint, 80% * 1 billion * 6.25 = 5 billion: the line and the cap are reached together, and the
/// cap only guards against rounding and against a misbehaving minter.
///
/// Unlock: 12 equal installments; the k-th unlocks k * 30 days after the end of the early stage.
///
/// Callers of allocate / credit are the Token's effective minters (registerMinter, effective after 7 days), so
/// registering a new version's minter also lets it book Early Rewards.
/// @custom:security-contact security@unrig.io
contract EarlyRewards is IEarlyRewards {
    // ----- Constants (WP Ch.6, "Total Supply and Issuance", WP Ch.6, "Early Rewards") -----
    uint256 private constant _CAP = 5_000_000_000e18;
    uint256 private constant _STAGE_MINT = 1_000_000_000e18;
    uint256 private constant _NUM = 625; // 6.25 = 625 / 100
    uint256 private constant _DEN = 100;
    uint256 private constant _UNLOCK_MONTHS = 12;
    uint256 private constant _MONTH = 30 days;

    /// @inheritdoc IEarlyRewards
    address public immutable TOKEN;

    // ----- Storage -----
    struct Totals {
        uint128 allocated; // booked to minters
        uint128 credited; // booked to users
    } // one slot

    struct Stage {
        uint128 claimedTotal; // minted to users
        uint40 endAt; // 0 while the early stage runs
    } // one slot

    struct Account {
        uint128 credited;
        uint128 claimed;
    } // one slot

    Totals internal totals;
    Stage internal stage;
    mapping(address => uint256) internal held;
    mapping(address => Account) internal accounts;

    /// @dev Makes no external calls and emits no events.
    /// Reverts: ZeroAddress if token_ is the zero address.
    /// @param token_ The $UNRIG token.
    constructor(address token_) {
        if (token_ == address(0)) revert ZeroAddress();
        TOKEN = token_;
    }

    // ----- Minter entry points -----

    function _requireMinter() internal view {
        (bool registered,, uint40 effectiveAt, bool effective,) = IUnrigToken(TOKEN).minterStatus(msg.sender);
        if (!registered) revert NotMinter();
        if (!effective) revert MinterNotEffective(effectiveAt);
    }

    /// @inheritdoc IEarlyRewards
    function allocate(uint256 participantMint, uint256 totalMint) external override returns (uint256 got) {
        _requireMinter();
        uint256 mintedNow = IUnrigToken(TOKEN).minted(); // already includes totalMint (called right after the mint)
        uint256 mintedBefore = mintedNow >= totalMint ? mintedNow - totalMint : 0;
        Totals memory t = totals;
        got = _quote(participantMint, totalMint, mintedBefore, t.allocated);
        if (got != 0) {
            t.allocated += uint128(got); // got <= _CAP - allocated
            totals = t;
            held[msg.sender] += got;
        }
        emit Allocated(msg.sender, participantMint, totalMint, got);
        _markEnd(mintedNow);
    }

    /// @inheritdoc IEarlyRewards
    function credit(address user, uint256 amount) external override returns (uint256 credited_) {
        _requireMinter();
        uint256 h = held[msg.sender];
        credited_ = amount <= h ? amount : h;
        if (credited_ != 0) {
            held[msg.sender] = h - credited_;
            Totals memory t = totals;
            t.credited += uint128(credited_); // credited <= allocated <= _CAP
            totals = t;
            accounts[user].credited += uint128(credited_);
            emit Credited(msg.sender, user, credited_);
        }
        if (credited_ < amount) emit CreditTruncated(msg.sender, user, amount, credited_);
    }

    // ----- Anyone -----

    /// @inheritdoc IEarlyRewards
    function claim(address user) external override returns (uint256 minted_) {
        Account memory a = accounts[user];
        uint256 unl = _unlocked(a.credited);
        if (unl <= a.claimed) return 0;
        minted_ = unl - a.claimed;
        accounts[user].claimed = uint128(unl);
        stage.claimedTotal += uint128(minted_);
        emit Claimed(user, minted_);
        IUnrigToken(TOKEN).mintEarlyRewards(user, minted_); // last step; the Token makes no callbacks
    }

    /// @inheritdoc IEarlyRewards
    function markStageEnd() external override returns (uint40) {
        _markEnd(IUnrigToken(TOKEN).minted());
        return stage.endAt;
    }

    // ----- Internal -----

    function _markEnd(uint256 mintedNow) internal {
        if (stage.endAt == 0 && mintedNow >= _STAGE_MINT) {
            uint40 nowT = uint40(block.timestamp);
            stage.endAt = nowT;
            emit StageEnded(nowT, mintedNow);
        }
    }

    /// @dev Never reverts: participantMint is capped at totalMint and the product goes through a 512-bit mulDiv
    /// whose result is at most eligible * 625.
    function _quote(uint256 participantMint, uint256 totalMint, uint256 mintedBefore, uint256 allocatedBefore)
        internal
        pure
        returns (uint256 got)
    {
        if (totalMint == 0 || mintedBefore >= _STAGE_MINT || allocatedBefore >= _CAP) return 0;
        uint256 room = _STAGE_MINT - mintedBefore;
        uint256 eligible = totalMint < room ? totalMint : room;
        uint256 p = participantMint < totalMint ? participantMint : totalMint;
        got = FixedPointMathLib.fullMulDiv(p, eligible * _NUM, totalMint) / _DEN;
        uint256 left = _CAP - allocatedBefore;
        if (got > left) got = left;
    }

    function _unlocked(uint256 creditedAmt) internal view returns (uint256) {
        uint256 endAt = stage.endAt;
        if (endAt == 0) return 0;
        uint256 k = (block.timestamp - endAt) / _MONTH;
        if (k >= _UNLOCK_MONTHS) return creditedAmt;
        return creditedAmt * k / _UNLOCK_MONTHS;
    }

    // ----- Pure / views -----

    /// @inheritdoc IEarlyRewards
    function quoteAllocate(uint256 participantMint, uint256 totalMint, uint256 mintedBefore, uint256 allocatedBefore)
        external
        pure
        override
        returns (uint256)
    {
        return _quote(participantMint, totalMint, mintedBefore, allocatedBefore);
    }

    /// @inheritdoc IEarlyRewards
    function CAP() external pure override returns (uint256) {
        return _CAP;
    }

    /// @inheritdoc IEarlyRewards
    function STAGE_MINT() external pure override returns (uint256) {
        return _STAGE_MINT;
    }

    /// @inheritdoc IEarlyRewards
    function MULTIPLIER_NUM() external pure override returns (uint256) {
        return _NUM;
    }

    /// @inheritdoc IEarlyRewards
    function MULTIPLIER_DEN() external pure override returns (uint256) {
        return _DEN;
    }

    /// @inheritdoc IEarlyRewards
    function UNLOCK_MONTHS() external pure override returns (uint256) {
        return _UNLOCK_MONTHS;
    }

    /// @inheritdoc IEarlyRewards
    function MONTH() external pure override returns (uint256) {
        return _MONTH;
    }

    /// @inheritdoc IEarlyRewards
    function stageEndAt() external view override returns (uint40) {
        return stage.endAt;
    }

    /// @inheritdoc IEarlyRewards
    function allocated() external view override returns (uint256) {
        return totals.allocated;
    }

    /// @inheritdoc IEarlyRewards
    function credited() external view override returns (uint256) {
        return totals.credited;
    }

    /// @inheritdoc IEarlyRewards
    function claimedTotal() external view override returns (uint256) {
        return stage.claimedTotal;
    }

    /// @inheritdoc IEarlyRewards
    function heldOf(address minter) external view override returns (uint256) {
        return held[minter];
    }

    /// @inheritdoc IEarlyRewards
    function accountOf(address user)
        external
        view
        override
        returns (uint256 creditedAmt, uint256 unlocked, uint256 claimed, uint256 claimable)
    {
        Account memory a = accounts[user];
        creditedAmt = a.credited;
        unlocked = _unlocked(a.credited);
        claimed = a.claimed;
        claimable = unlocked > claimed ? unlocked - claimed : 0;
    }
}
