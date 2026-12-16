// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {StakingBase, StakingCfg} from "./base/StakingBase.sol";
import {StakingGlobal} from "./base/StakingGlobal.sol";
import {StakingPersonal} from "./base/StakingPersonal.sol";
import {IStaking, IStakeLedger} from "./interfaces/IStaking.sol";
import {ClipOp, PayOut} from "./interfaces/UnrigTypes.sol";

/// @title Staking
/// @notice Single-contract layout: one contract is both the global ledger and the personal ledger
/// (in the manifest, stakeLedger == staking).
/// @dev The boundary hooks are internal calls here.
/// @custom:security-contact security@unrig.io
contract Staking is StakingGlobal, StakingPersonal {
    /// @dev Runs the StakingBase, StakingGlobal and StakingPersonal constructor checks; emits no events.
    /// Reverts, in this order: ZeroAddress if c.voting is the zero address; BadPeriod if c.u0 fails
    /// Windows.checkPeriod; ZeroAddress if c.asset0, c.asset1 or c.converter is the zero address; RolesNotDistinct
    /// unless c.asset0, c.asset1 and c.token are three different addresses; DecimalsNot18 if c.asset0 or c.asset1 does
    /// not have 18 decimals; ZeroAddress if c.token is the zero address; DecimalsNot18 if c.token does not have 18
    /// decimals.
    /// @param c The constructor arguments (see StakingCfg); c.ledger and c.staking are ignored.
    constructor(StakingCfg memory c) StakingBase(c) StakingGlobal(c) StakingPersonal(c) {}

    // ----- Constructor parameter getters declared in both interfaces (override both) -----

    /// @inheritdoc IStaking
    function VOTING() external view override(IStaking, IStakeLedger) returns (address) {
        return VOTING_;
    }

    /// @inheritdoc IStaking
    function TOKEN() external view override(IStaking, IStakeLedger) returns (address) {
        return TOKEN_;
    }

    /// @inheritdoc IStaking
    function ORIGIN() external view override(IStaking, IStakeLedger) returns (uint256) {
        return U0;
    }

    // ----- Global ledger public entry point -----

    /// @inheritdoc IStakeLedger
    function advance(uint32 maxSteps) external override nonReentrant returns (uint32 remaining) {
        uint40 nowTs = uint40(block.timestamp);
        (, remaining) = _advance(nowTs, maxSteps, false); // no tail segment; no cut at a non-boundary time
    }

    // ----- Boundary hooks: direct internal calls -----

    function _b1Sync() internal override returns (uint256[2] memory) {
        return _syncG();
    }

    function _b2AAtMany(uint32[] memory ks) internal view override returns (uint256[2][] memory) {
        return _aAtManyG(ks);
    }

    function _b4WriteCut(int256 dStake, ClipOp[] memory ops, uint256[2] memory flushAmt, address from)
        internal
        override
    {
        _writeCutB4(dStake, ops, flushAmt, from);
    }

    function _b5Flush(uint256[2] memory amt, address from) internal override {
        _flushG(amt, from);
    }

    function _b6Escrow(uint32 g, int256 dC, bool firstBallot) internal override {
        _escrowG(g, dC, firstBallot);
    }

    function _b7PayReward(address to, uint256 a0, uint256 a1, PayOut memory out) internal override {
        _payRewardG(to, a0, a1, out);
    }

    /// @dev Next-minter cache: kept in the `heads` slot (already warm when A_now is computed)
    function _capRead() internal view override returns (bool set, uint40 eff) {
        Heads memory h = heads;
        return (h.capSet, h.capEff);
    }

    function _capWrite(uint40 eff) internal override {
        // Writes the two cache fields only; the nInj / nRec counters share this slot. Code that writes `heads`
        // back whole (`StakingGlobal._injWrite`) must use a copy read with no write to `heads` in between.
        heads.capEff = eff;
        heads.capSet = true;
    }
}
