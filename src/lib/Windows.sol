// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {BadPeriod} from "../interfaces/UnrigErrors.sol";

/// @title Windows
/// @notice Shared time library: resolution and final determination windows, staking periods, and their durations.
/// @dev Used by Outcome, SovereignVoting, StakingBase, StakingPersonal, StakingGlobal, StakeVote, Lens and LensStake.
/// All functions are internal and compile into each user; no delegatecall.
/// BadPeriod() is declared at file level in UnrigErrors.sol and only imported here.
library Windows {
    // ----- Durations (seconds) -----
    // Resolution timeline 12/48/108/120 hours:
    //   WP Ch.4, "Detailed Mechanism";
    //   WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)";
    //   WP Ch.4, "Backup Reporting Period (12 – 108 hours)";
    //   WP Ch.4, "Rules for Triggering Settlement";
    //   WP Ch.4, "Closing Challenge Period (108 – 120 hours)";
    //   WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)";
    //   WP Ch.4, "4. Community Sovereign Voting (120 – 168 hours)".
    // 24-hour commit and reveal phases, final at 168 hours: WP Ch.4, "Timeline Overview".
    // 3 days before the commit: WP Ch.5, "Voting Eligibility and Allowance".
    // 30 days: WP Ch.5, "Rewards and Lock Penalties".
    uint256 internal constant B12 = 12 hours;

    /// `B24` is also the staking period length Delta; Delta is this constant and can be changed only by
    /// editing this line. The early stop in the two `_scanStart` functions (StakingPersonal and StakeVote)
    /// requires at most one period boundary inside any interval shorter than 24 hours, i.e. Delta >= 24 hours.
    ///
    /// `_scanStart` stops at the first key with `g + M + 2 <= per(t)`, which assumes keyList is sorted by g;
    /// `_register` appends keys in first-registration order without sorting. `escrowWindow` bounds the
    /// disorder to the number of period boundaries inside an interval shorter than 24 hours: with
    /// Delta >= 24 hours that is at most 1 (the break at `g + M + 2` leaves one period of margin). With a
    /// shorter Delta (e.g. 20 or 22.5 hours) it can be 2, and keys still within their lock period are
    /// skipped: incorrectly voted allowance unlocks early while the global `_stepEnd` still re-injects the
    /// full window, so the same dividend is counted twice.
    ///
    /// Before setting this value below 24 hours (or making Delta a parameter), change both `_scanStart`
    /// functions so they scan completely when keyList is out of order (for example, do not stop at the
    /// first expired key, or keep keyList sorted).
    /// `B24` is also the left end of `escrowWindow` and the escrow-change cutoff `H24` (StakingPersonal and
    /// StakeVote accept a change only while nowTs + 24 hours < R).
    uint256 internal constant B24 = 24 hours;
    uint256 internal constant B48 = 48 hours;
    uint256 internal constant B72 = 72 hours;
    uint256 internal constant B108 = 108 hours;
    uint256 internal constant B120 = 120 hours;
    uint256 internal constant B144 = 144 hours;
    uint256 internal constant B168 = 168 hours;
    uint256 internal constant B30D = 30 days;

    /// Number of staking periods m (the 30 days of WP Ch.5, "Rewards and Lock Penalties" = m * Delta,
    /// Delta = B24). PERIODS = B30D / B24 truncates: m * Delta == 30 days requires B24 to divide B30D
    /// exactly (m = 30 at 24 hours).
    /// Code that uses B30D (relNum, StakingBase.T30) and code that uses PERIODS * B24 (lockEnd) agree only then.
    uint256 internal constant PERIODS = B30D / B24;

    // B108 and B120 are the endpoints of the Closing Challenge Period
    // (WP Ch.4, "Closing Challenge Period (108 – 120 hours)"; WP Ch.4, "Timeline Overview");
    // B120, B144 and B168 are the boundaries of the commit and reveal phases (WP Ch.4, "Timeline Overview").

    // ----- Final determination schedule (half-open intervals; E = endTime) -----

    /// @dev E + 120h <= nowTs < E + 144h
    function commitOpen(uint256 nowTs, uint256 E) internal pure returns (bool) {
        return nowTs >= E + B120 && nowTs < E + B144;
    }

    /// @dev E + 144h <= nowTs < E + 168h
    function revealOpen(uint256 nowTs, uint256 E) internal pure returns (bool) {
        return nowTs >= E + B144 && nowTs < E + B168;
    }

    /// @dev R = E + 168h
    function finalAt(uint256 E) internal pure returns (uint256) {
        return E + B168;
    }

    /// @dev Governance failure test (WP Ch.5, "Final Determination")
    function govFailed(uint96 topVotes, bool tie) internal pure returns (bool) {
        return topVotes == 0 || tie;
    }

    // ----- Staking periods -----

    /// @dev t < u0 ? 0 : (t - u0) / B24; the division is the definition of a period, not a rounding point
    function per(uint256 t, uint256 u0) internal pure returns (uint256) {
        unchecked {
            return t < u0 ? 0 : (t - u0) / B24;
        }
    }

    /// @dev u0 + k * B24
    function bnd(uint256 k, uint256 u0) internal pure returns (uint256) {
        return u0 + k * B24;
    }

    /// @dev bnd(g + 1 + PERIODS)
    function lockEnd(uint256 g, uint256 u0) internal pure returns (uint256) {
        return bnd(g + 1 + PERIODS, u0);
    }

    /// @dev nowTs + 24h < R <= nowTs + 48h
    function escrowWindow(uint256 nowTs, uint256 R) internal pure returns (bool) {
        return R > nowTs + B24 && R <= nowTs + B48;
    }

    /// @dev 3 days before the commit: nowTs > 72h ? nowTs - 72h : 0 (WP Ch.5, "Voting Eligibility and Allowance")
    function lookback(uint256 nowTs) internal pure returns (uint256) {
        unchecked {
            return nowTs > B72 ? nowTs - B72 : 0;
        }
    }

    /// @dev Requires u0 <= 2^40 - 1 + 168h: the period origin u0 is a constructor parameter and must not lie
    /// past the latest time a period is computed for (a uint40 E plus 168 hours).
    function checkPeriod(uint256 u0) internal pure {
        uint256 tH = uint256(type(uint40).max) + B168;
        if (tH < u0) revert BadPeriod();
    }

    // ----- Numerator of the release prefix sum (used by StakingGlobal) -----

    /// @dev N = B30D * s0Full + (tau - u0) * (s0Act - s0Full) - B24 * (s1Act - s1Full)
    /// Non-negative when key <= per(tau) - 1, which the caller ensures.
    function relNum(uint256 tau, uint256 u0, uint256 s0Act, uint256 s1Act, uint256 s0Full, uint256 s1Full)
        internal
        pure
        returns (uint256)
    {
        return B30D * s0Full + (tau - u0) * (s0Act - s0Full) - B24 * (s1Act - s1Full);
    }
}
