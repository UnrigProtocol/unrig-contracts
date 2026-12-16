// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {StakingBase, StakingCfg} from "../base/StakingBase.sol";
import {StakingPersonal} from "../base/StakingPersonal.sol";
import {ClipOp, PayOut} from "../interfaces/UnrigTypes.sol";
import {ZeroAddress} from "../interfaces/UnrigErrors.sol";

/// @title IStakeLedgerBoundary
/// @notice Cross-contract interface of StakeLedger's boundary functions (used by StakingSplit and StakeFund).
/// @dev Each function is the external form of StakingGlobal's internal boundary function of the same role
/// (`_syncG`, `_aAtManyG`, `_writeCutB4`, `_flushG`, `_escrowG`, `_payRewardG`) plus `advance`; the
/// state-changing ones accept calls only from the personal ledger.
interface IStakeLedgerBoundary {
    function sync() external returns (uint256[2] memory);
    function aAtMany(uint32[] calldata ks) external view returns (uint256[2][] memory);
    function writeCut(int256 dStake, ClipOp[] calldata ops, uint256[2] calldata flushAmt, address from) external;
    function flush(uint256[2] calldata amt, address from) external;
    function escrow(uint32 g, int256 dC, bool firstBallot) external;
    function payReward(address to, uint256 a0, uint256 a1, PayOut calldata out) external;
    function advance(uint32 maxSteps) external returns (uint32);
}

/// @title StakingSplit
/// @notice Personal ledger of the two-contract split layout (StakeLedger + StakingSplit).
/// @dev Holds the staked token and reaches the global ledger through the boundary hooks (`_b*`) and the
/// `advance` forwarder. It is the manifest's `staking` entry.
/// @custom:security-contact security@unrig.io
contract StakingSplit is StakingPersonal {
    /// @notice The global ledger StakeLedger.
    address public immutable LEDGER;

    /// Next-minter cache, kept on the personal side when split
    struct NextCap {
        uint40 effAt;
        bool set;
    }

    NextCap internal nextCap;

    /// @dev Runs the StakingBase and StakingPersonal constructor checks; emits no events.
    /// Reverts, in this order: ZeroAddress if c.voting is the zero address; BadPeriod if c.u0 fails
    /// Windows.checkPeriod; ZeroAddress if c.token is the zero address; DecimalsNot18 if c.token does not have 18
    /// decimals; ZeroAddress if c.ledger is the zero address.
    /// @param c The constructor arguments (see StakingCfg); c.asset0, c.asset1, c.converter and c.staking are
    /// ignored.
    constructor(StakingCfg memory c) StakingBase(c) StakingPersonal(c) {
        if (c.ledger == address(0)) revert ZeroAddress();
        LEDGER = c.ledger;
    }

    // ----- Constructor parameter getters -----

    function VOTING() external view override returns (address) {
        return VOTING_;
    }

    function TOKEN() external view override returns (address) {
        return TOKEN_;
    }

    function ORIGIN() external view override returns (uint256) {
        return U0;
    }

    /// @notice Forwards to StakeLedger.advance (see IStakeLedger.advance); same user entry point signature in
    /// every layout.
    /// @param maxSteps The most boundaries to process.
    /// @return Boundaries still pending.
    function advance(uint32 maxSteps) external nonReentrant returns (uint32) {
        return IStakeLedgerBoundary(LEDGER).advance(maxSteps);
    }

    // ----- Boundary hooks: cross-contract calls to StakeLedger -----

    function _b1Sync() internal override returns (uint256[2] memory) {
        return IStakeLedgerBoundary(LEDGER).sync();
    }

    function _b2AAtMany(uint32[] memory ks) internal view override returns (uint256[2][] memory) {
        return IStakeLedgerBoundary(LEDGER).aAtMany(ks);
    }

    function _b4WriteCut(int256 dStake, ClipOp[] memory ops, uint256[2] memory flushAmt, address from)
        internal
        override
    {
        IStakeLedgerBoundary(LEDGER).writeCut(dStake, ops, flushAmt, from);
    }

    function _b5Flush(uint256[2] memory amt, address from) internal override {
        IStakeLedgerBoundary(LEDGER).flush(amt, from);
    }

    function _b6Escrow(uint32 g, int256 dC, bool firstBallot) internal override {
        IStakeLedgerBoundary(LEDGER).escrow(g, dC, firstBallot);
    }

    function _b7PayReward(address to, uint256 a0, uint256 a1, PayOut memory out) internal override {
        IStakeLedgerBoundary(LEDGER).payReward(to, a0, a1, out);
    }

    function _capRead() internal view override returns (bool set, uint40 eff) {
        NextCap memory n = nextCap;
        return (n.set, n.effAt);
    }

    function _capWrite(uint40 eff) internal override {
        nextCap = NextCap(eff, true);
    }
}
