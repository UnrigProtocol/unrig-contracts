// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {StakingBase, StakingCfg} from "../base/StakingBase.sol";
import {StakingGlobal} from "../base/StakingGlobal.sol";
import {ClipOp, PayOut} from "../interfaces/UnrigTypes.sol";
import {ZeroAddress, OnlyStaking} from "../interfaces/UnrigErrors.sol";

/// @title StakeLedger
/// @notice Global ledger of the split layouts: holds both dividend assets and exposes the boundary functions
/// externally; the state-changing ones accept calls only from the personal ledger `STAKING`.
/// @dev The boundary functions (sync, aAtMany, writeCut, flush, escrow, payReward) are the external form of
/// StakingGlobal's internal boundary functions, with the same parameters and returns (see IStakeLedgerBoundary in
/// StakingSplit.sol). The lock slot is StakingBase's keccak256("unrig.lock.staking"); transient storage is isolated per
/// contract address, so sharing the preimage does not couple contracts.
/// @custom:security-contact security@unrig.io
contract StakeLedger is StakingGlobal {
    /// @notice The personal ledger, the only caller of the state-changing boundary functions.
    address public immutable STAKING;
    address internal immutable TOKEN_L;

    modifier onlyStaking() {
        if (msg.sender != STAKING) revert OnlyStaking();
        _;
    }

    /// @dev Runs the StakingBase and StakingGlobal constructor checks; emits no events.
    /// Reverts, in this order: ZeroAddress if c.voting is the zero address; BadPeriod if c.u0 fails
    /// Windows.checkPeriod; ZeroAddress if c.asset0, c.asset1 or c.converter is the zero address; RolesNotDistinct
    /// unless c.asset0, c.asset1 and c.token are three different addresses; DecimalsNot18 if c.asset0 or c.asset1 does
    /// not have 18 decimals; ZeroAddress if c.staking or c.token is the zero address.
    /// @param c The constructor arguments (see StakingCfg); c.ledger and c.minterIndex are ignored.
    constructor(StakingCfg memory c) StakingBase(c) StakingGlobal(c) {
        if (c.staking == address(0) || c.token == address(0)) revert ZeroAddress();
        STAKING = c.staking;
        TOKEN_L = c.token; // returned by TOKEN(); the ASSET(i) != TOKEN check is in StakingGlobal's constructor
    }

    // ----- Constructor parameter getters -----

    function VOTING() external view override returns (address) {
        return VOTING_;
    }

    function TOKEN() external view override returns (address) {
        return TOKEN_L;
    }

    function ORIGIN() external view override returns (uint256) {
        return U0;
    }

    // ----- Permissionless entry point -----

    function advance(uint32 maxSteps) external override nonReentrant returns (uint32 remaining) {
        uint40 nowTs = uint40(block.timestamp);
        (, remaining) = _advance(nowTs, maxSteps, false);
    }

    // ----- Boundary functions (writes only from STAKING; same parameters and returns as in Staking) -----

    /// @notice Boundary function: the external form of StakingGlobal's `_syncG`; only STAKING may call.
    function sync() external nonReentrant onlyStaking returns (uint256[2] memory) {
        return _syncG();
    }

    /// @notice Boundary function: the external form of StakingGlobal's `_aAtManyG`.
    function aAtMany(uint32[] calldata ks) external view returns (uint256[2][] memory) {
        return _aAtManyG(ks);
    }

    /// @notice Boundary function: the external form of StakingGlobal's `_writeCutB4`; only STAKING may call.
    function writeCut(int256 dStake, ClipOp[] calldata ops, uint256[2] calldata flushAmt, address from)
        external
        nonReentrant
        onlyStaking
    {
        _writeCutB4(dStake, ops, flushAmt, from);
    }

    /// @notice Boundary function: the external form of StakingGlobal's `_flushG`; only STAKING may call.
    function flush(uint256[2] calldata amt, address from) external nonReentrant onlyStaking {
        _flushG(amt, from);
    }

    /// @notice Boundary function: the external form of StakingGlobal's `_escrowG`; only STAKING may call.
    function escrow(uint32 g, int256 dC, bool firstBallot) external nonReentrant onlyStaking {
        _escrowG(g, dC, firstBallot);
    }

    /// @notice Boundary function: the external form of StakingGlobal's `_payRewardG`; only STAKING may call.
    function payReward(address to, uint256 a0, uint256 a1, PayOut calldata out) external nonReentrant onlyStaking {
        _payRewardG(to, a0, a1, out);
    }
}
