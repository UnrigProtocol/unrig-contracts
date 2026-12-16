// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IEcosystemFund} from "./interfaces/IEcosystemFund.sol";
import {IStaking} from "./interfaces/IStaking.sol";
import {ISovereignVoting} from "./interfaces/ISovereignVoting.sol";
import {PayOut, CommitItem} from "./interfaces/UnrigTypes.sol";
import {
    ZeroAddress,
    NotOperator,
    ExceedsReleased,
    ExceedsSurplus,
    TokenTransferFailed
} from "./interfaces/UnrigErrors.sol";
import {PayoutLib} from "./lib/PayoutLib.sol";

/// @dev Local minimal interface: the $UNRIG approve() and balanceOf() the fund uses.
interface IERC20 {
    function approve(address spender, uint256 a) external returns (bool);
    function balanceOf(address a) external view returns (uint256);
}

/// @title EcosystemFund
/// @notice The separate Ecosystem Fund account (WP Ch.6, "Ecosystem Fund").
/// @dev OPERATOR is a dedicated multisig, set at deployment and immutable; only released
/// $UNRIG may be staked or voted with; released $UNRIG and staking dividends stay in the fund until OPERATOR moves
/// them out; the release starts at deployment (first 100 million at once, then 100 million every 30 days, 25 in
/// all); the fund stakes and votes only in this version (STAKING, VOTING immutable).
///
/// $UNRIG sent to the fund from outside (returned by a partner, sent by mistake)
/// is the surplus = balance - (2.5 billion - withdrawn - staked). The fund's own 2.5 billion leaves only through
/// withdraw (bounded by released); the surplus leaves only through sweep. The surplus never raises available(), so
/// it cannot be staked, voted with or withdrawn, and sweep can never reach the fund's own unspent $UNRIG.
///
/// The fund holds no user funds and no protocol permission: it is a $UNRIG holder whose stake and votes are
/// subject to the same rules as anyone else's. No owner, not upgradeable.
/// @custom:security-contact security@unrig.io
contract EcosystemFund is IEcosystemFund {
    // ----- Constants (WP Ch.6, "Total Supply and Issuance", WP Ch.6, "Ecosystem Fund") -----
    uint256 private constant _TOTAL = 2_500_000_000e18;
    uint256 private constant _MONTHLY = 100_000_000e18;
    uint256 private constant _MONTHS = 25;
    uint256 private constant _MONTH = 30 days;

    /// @inheritdoc IEcosystemFund
    address public immutable TOKEN;
    /// @inheritdoc IEcosystemFund
    address public immutable OPERATOR;
    /// @inheritdoc IEcosystemFund
    address public immutable STAKING;
    /// @inheritdoc IEcosystemFund
    address public immutable VOTING;
    /// @inheritdoc IEcosystemFund
    uint40 public immutable START;

    struct Used {
        uint128 withdrawn;
        uint128 staked;
    } // one slot

    Used internal used;

    /// @dev Makes no external calls and emits no events; START is the deployment time.
    /// Reverts: ZeroAddress if any argument is the zero address.
    /// @param token_ The $UNRIG token.
    /// @param operator_ The operator (a multisig), fixed at deployment.
    /// @param staking_ This version's Staking contract.
    /// @param voting_ This version's SovereignVoting contract.
    constructor(address token_, address operator_, address staking_, address voting_) {
        if (token_ == address(0) || operator_ == address(0) || staking_ == address(0) || voting_ == address(0)) {
            revert ZeroAddress();
        }
        TOKEN = token_;
        OPERATOR = operator_;
        STAKING = staking_;
        VOTING = voting_;
        START = uint40(block.timestamp);
    }

    modifier onlyOperator() {
        if (msg.sender != OPERATOR) revert NotOperator();
        _;
    }

    /// Staking dividends may be paid in native ETH
    receive() external payable {}

    // ----- Released $UNRIG -----

    function _released() internal view returns (uint256) {
        uint256 k = 1 + (block.timestamp - START) / _MONTH;
        return (k >= _MONTHS ? _MONTHS : k) * _MONTHLY;
    }

    function _available(Used memory u) internal view returns (uint256) {
        uint256 r = _released();
        uint256 spent = uint256(u.withdrawn) + u.staked;
        return r > spent ? r - spent : 0;
    }

    /// @dev $UNRIG held beyond the fund's own unspent 2.5 billion; withdrawn + staked <= released <= TOTAL
    function _surplus(Used memory u) internal view returns (uint256) {
        uint256 own = _TOTAL - u.withdrawn - u.staked;
        uint256 bal = IERC20(TOKEN).balanceOf(address(this));
        return bal > own ? bal - own : 0;
    }

    /// @inheritdoc IEcosystemFund
    function withdraw(address to, uint256 amount) external override onlyOperator {
        if (to == address(0)) revert ZeroAddress();
        Used memory u = used;
        uint256 av = _available(u);
        if (amount > av) revert ExceedsReleased(amount, av);
        u.withdrawn += uint128(amount); // amount <= _TOTAL
        used = u;
        emit Withdrawn(to, amount);
        PayoutLib.send(TOKEN, to, amount);
    }

    /// @inheritdoc IEcosystemFund
    function sweep(address asset, address to, uint256 amount) external override onlyOperator {
        if (to == address(0)) revert ZeroAddress();
        if (asset == TOKEN) {
            uint256 s = _surplus(used);
            if (amount > s) revert ExceedsSurplus(amount, s);
        }
        emit Swept(asset, to, amount);
        if (asset == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert TokenTransferFailed(address(0));
        } else {
            PayoutLib.send(asset, to, amount);
        }
    }

    // ----- Staking (only released $UNRIG) -----

    /// @inheritdoc IEcosystemFund
    function stake(uint96 amount, uint32 maxClassify) external override onlyOperator {
        Used memory u = used;
        uint256 av = _available(u);
        if (amount > av) revert ExceedsReleased(amount, av);
        u.staked += amount;
        used = u;
        emit FundStaked(amount, u.staked);
        if (!IERC20(TOKEN).approve(STAKING, amount)) revert TokenTransferFailed(TOKEN);
        IStaking(STAKING).stake(amount, maxClassify); // pulls exactly `amount` from this contract
    }

    /// @inheritdoc IEcosystemFund
    function unstake(uint96 amount, uint32 maxClassify) external override onlyOperator {
        Used memory u = used;
        u.staked = amount <= u.staked ? u.staked - amount : 0;
        used = u;
        emit FundUnstaked(amount, u.staked);
        IStaking(STAKING).unstake(amount, maxClassify); // returns exactly `amount` to this contract
    }

    /// @inheritdoc IEcosystemFund
    function claimReward(PayOut calldata out, uint32 maxClassify) external override onlyOperator {
        IStaking(STAKING).claimReward(out, maxClassify); // dividends are paid to this contract
    }

    // ----- Community Sovereign Voting (allowance comes from the fund's stake) -----

    /// @inheritdoc IEcosystemFund
    function commit(uint256 mid, bytes32 hash, uint96 amount, uint32 maxClassify) external override onlyOperator {
        ISovereignVoting(VOTING).commit(mid, hash, amount, maxClassify);
    }

    /// @inheritdoc IEcosystemFund
    function commitMany(CommitItem[] calldata items) external override onlyOperator {
        ISovereignVoting(VOTING).commitMany(items);
    }

    /// @inheritdoc IEcosystemFund
    function withdrawCommit(uint256 mid) external override onlyOperator {
        ISovereignVoting(VOTING).withdrawCommit(mid);
    }

    /// @inheritdoc IEcosystemFund
    function reveal(uint256 mid, uint8 option, bytes32 salt) external override onlyOperator {
        ISovereignVoting(VOTING).reveal(mid, option, salt);
    }

    // ----- Views -----

    /// @inheritdoc IEcosystemFund
    function TOTAL() external pure override returns (uint256) {
        return _TOTAL;
    }

    /// @inheritdoc IEcosystemFund
    function MONTHLY() external pure override returns (uint256) {
        return _MONTHLY;
    }

    /// @inheritdoc IEcosystemFund
    function MONTHS() external pure override returns (uint256) {
        return _MONTHS;
    }

    /// @inheritdoc IEcosystemFund
    function MONTH() external pure override returns (uint256) {
        return _MONTH;
    }

    /// @inheritdoc IEcosystemFund
    function released() external view override returns (uint256) {
        return _released();
    }

    /// @inheritdoc IEcosystemFund
    function withdrawn() external view override returns (uint256) {
        return used.withdrawn;
    }

    /// @inheritdoc IEcosystemFund
    function staked() external view override returns (uint256) {
        return used.staked;
    }

    /// @inheritdoc IEcosystemFund
    function available() external view override returns (uint256) {
        return _available(used);
    }

    /// @inheritdoc IEcosystemFund
    function surplus() external view override returns (uint256) {
        return _surplus(used);
    }
}
