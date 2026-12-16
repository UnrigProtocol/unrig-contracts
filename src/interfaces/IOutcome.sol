// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {PayIn} from "./UnrigTypes.sol";
import {LocalInfo} from "./LensTypes.sol";

/// @title IOutcome
/// @notice Per-version result determination: local reporting, UMA records, the single result predicate, commitGate.
/// @dev Only initiateUma is payable; there is no receive. The four user write entry points and deliverUma are
/// nonReentrant. Enums in cross-contract interfaces are written as uint8; the values of Status, Source, UmaState,
/// CommitGateCode and Phase are defined in UnrigTypes.sol.
/// Reason: an overriding function must repeat the return types exactly, and returning an enum would Panic on an
/// out-of-range stored value, breaking "views never revert". PayIn in write entry parameters stays an enum
/// (out-of-range calldata reverts in ABI decoding).
/// Times below are offsets from E, the market's endTime. The four user write entry points share the common checks:
/// MarketNotFound(mid), MarketNotEnded(mid), InvalidOption (option > n), and MarketLocked(source) unless the
/// market is resolving.
interface IOutcome {
    // ----- User write entry points (signatures fixed across versions) -----

    /// @notice Reports the result of market `mid` and starts a 12-hour challenge countdown.
    /// @dev Before E + 12 hours only the creator may report, not Void; the bond the creator paid at creation is bound
    /// to the option and payIn is ignored (WP Ch.4, "Creator Exclusive Reporting Period (0 – 12 hours)"). From then
    /// until E + 108 hours anyone but the creator may report, Void included, and pays a bond
    /// (WP Ch.4, "Backup Reporting Period (12 – 108 hours)"). One report per market. The result locks when the
    /// countdown ends without a challenge.
    /// Reverts (besides the common checks): AlreadyReported if the market already has a report; CreatorExclusivePeriod
    /// if someone other than the creator reports before E + 12 hours; CreatorCannotReportVoid if the creator reports
    /// Void; CreatorCannotBackupReport if the creator reports after that; ReportWindowClosed at or after E + 108 hours;
    /// and the payment errors of the bond.
    /// @param mid The market id.
    /// @param option The reported option index (n = Void).
    /// @param payIn How the bond is paid (enum PayIn); ignored for the creator's report.
    function report(uint256 mid, uint8 option, PayIn payIn) external;

    /// @notice Replaces the current reported result with another option and restarts the 12-hour countdown.
    /// @dev Requires a report and block.timestamp < E + 108 hours; the option must differ from the current one. The
    /// creator may challenge only if the creator reported, and not with Void. The challenger pays a bond.
    /// Reverts (besides the common checks): NoReportToChallenge if there is no report; ChallengeWindowClosed at or
    /// after E + 108 hours; CreatorDidNotReport if the creator challenges without having reported;
    /// CreatorCannotReportVoid if the creator proposes Void; SameOptionAsCurrent if option is the current one; and the
    /// payment errors of the bond.
    /// @param mid The market id.
    /// @param option The proposed option index (n = Void).
    /// @param payIn How the bond is paid (enum PayIn).
    function challenge(uint256 mid, uint8 option, PayIn payIn) external;

    /// @notice Challenges the current reported result during the Closing Challenge Period; the market becomes contested
    /// and can no longer lock by local reporting.
    /// @dev Only in [E + 108 hours, E + 120 hours) and only in a market where a result was submitted before then (the
    /// whitepaper does not state this precondition; see docs/known-issues.md). The option must differ from the
    /// current one; the creator rules are those of challenge. The current reporter, option and deadline are not
    /// changed. The challenger pays a bond.
    /// Reverts (besides the common checks): NotInClosingChallengePeriod outside that interval;
    /// NoReportBeforeClosingChallenge if no result was submitted before it; CreatorDidNotReport,
    /// CreatorCannotReportVoid and SameOptionAsCurrent as in challenge; and the payment errors of the bond.
    /// @param mid The market id.
    /// @param option The proposed option index (n = Void).
    /// @param payIn How the bond is paid (enum PayIn).
    function closingChallenge(uint256 mid, uint8 option, PayIn payIn) external;

    /// @notice Requests UMA external arbitration that `option` is the result of market `mid`.
    /// @dev Only in [E + 48 hours, E + 120 hours) (WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)"); at most
    /// one request per (mid, option), ever. msg.value is forwarded unchanged to the UMA adapter; the bond amount is
    /// checked only in the adapter (IUmaAdapter.requiredBond).
    /// Reverts (besides the common checks): NotInUmaWindow outside that interval; DuplicateUmaRequest if (mid, option)
    /// was requested before; and the adapter's errors.
    /// @param mid The market id.
    /// @param option The asserted option index (n = Void).
    function initiateUma(uint256 mid, uint8 option) external payable;

    // ----- Accepts only the adapter bound to the request -----

    /// @notice Delivers a UMA resolution for the request (mid, option).
    /// @dev The only revert is UnauthorizedAdapter; every other case is recorded or ignored, with an event. Rules,
    /// first match applies: already delivered -> UmaDuplicateIgnored; rejected -> UmaAssertionRejected; at or after
    /// E + 120 hours -> UmaLateIgnored; already locked -> UmaIgnoredLocked; otherwise the result locks at the arrival
    /// time -> UmaResultLocked.
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @param truthful Whether UMA confirmed the assertion.
    function deliverUma(uint256 mid, uint8 option, bool truthful) external;

    // ----- Views (never revert) -----

    /// @notice The resolution of market `mid` at block.timestamp: the single result predicate.
    /// @dev A terminal result (LOCKED or GOV_FAILED), once returned, never changes. status is enum Status, source is
    /// enum Source (uint8). A nonexistent market returns all zeros.
    /// @param mid The market id.
    /// @return status The resolution status (enum Status).
    /// @return result The result option index (n = Void); meaningful only when status is LOCKED.
    /// @return source The result source (enum Source).
    /// @return lockAt When the result locked (or governance failed); 0 otherwise.
    function resolution(uint256 mid) external view returns (uint8 status, uint8 result, uint8 source, uint40 lockAt);

    /// @notice Whether Community Sovereign Voting commits are open for market `mid`, and the market facts the voting
    /// contract needs.
    /// @dev Does not go through _natural: it calls _lockOf directly, the same lock check that _natural (and so
    /// resolution) uses. code is enum CommitGateCode, source is enum Source (uint8). E, n and startTime are given
    /// only when code is OPEN, otherwise 0; source is given only when code is LOCKED.
    /// @param mid The market id.
    /// @return code The gate code (enum CommitGateCode).
    /// @return source The source of the lock (enum Source).
    /// @return E The market's endTime.
    /// @return n The number of creator options.
    /// @return startTime The market's startTime.
    function commitGate(uint256 mid)
        external
        view
        returns (uint8 code, uint8 source, uint40 E, uint8 n, uint40 startTime);

    /// @notice The current phase of market `mid` and the local reporting state.
    /// @dev Countdowns use these boundaries. ph is enum Phase; E = market expiry time (the market's endTime), given
    /// once the market has ended, 0 before; nextAt is given only for ph in 3-8 (the next fixed boundary
    /// E + {12, 48, 108, 120, 144, 168} hours), otherwise 0; deadlineAt is given separately.
    /// Lens converts this tuple into PhaseInfo.
    /// @param mid The market id.
    /// @return ph The phase (enum Phase).
    /// @return E The market's endTime, or 0 before it.
    /// @return nextAt The next fixed boundary, or 0.
    /// @return option The currently reported option.
    /// @return hasReport Whether a result was reported.
    /// @return contested Whether a closing challenge made the market contested.
    /// @return creatorReported Whether the creator made the first report.
    /// @return deadlineAt When the current report locks if not challenged.
    function phase(uint256 mid)
        external
        view
        returns (
            uint8 ph,
            uint40 E,
            uint40 nextAt,
            uint8 option,
            bool hasReport,
            bool contested,
            bool creatorReported,
            uint40 deadlineAt
        );

    /// @notice The local reporting state of market `mid`.
    /// @param mid The market id.
    /// @return The local reporting state (see LocalInfo).
    function localView(uint256 mid) external view returns (LocalInfo memory);

    /// @notice The UMA request (mid, option).
    /// @dev adapter == 0 means never initiated (state = NONE = 0); the requester looks up the bond settlement on UMA by
    /// assertionId. state is enum UmaState (uint8).
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @return adapter The adapter the request went to.
    /// @return state The request state (enum UmaState).
    /// @return arrivalAt When the resolution arrived; 0 while pending.
    /// @return assertionId The UMA assertion id.
    function umaRequest(uint256 mid, uint8 option)
        external
        view
        returns (address adapter, uint8 state, uint40 arrivalAt, bytes32 assertionId);

    /// @notice The Standard Protocol Clause that decides when a market must resolve to Void.
    /// @dev Byte-for-byte the UTF-8 of the three paragraphs of the Standard Protocol Clause
    /// (WP Ch.8, "When Void Must Be Selected"), joined with LF: the clause header, Category A and Category B.
    /// @return The clause text.
    function PROTOCOL_CLAUSE() external view returns (bytes memory);

    /// @notice This version's Markets contract.
    /// @return The Markets address.
    function MARKETS() external view returns (address);

    /// @notice This version's Admin contract.
    /// @return The Admin address.
    function ADMIN() external view returns (address);

    /// @notice This version's Community Sovereign Voting contract.
    /// @return The voting address.
    function VOTING() external view returns (address);

    // ----- Events -----

    /// @notice A result was reported.
    /// @param mid The market id.
    /// @param reporter The reporter.
    /// @param option The reported option index.
    /// @param deadlineAt When the result locks if not challenged.
    event ResultReported(uint256 indexed mid, address indexed reporter, uint8 option, uint40 deadlineAt);

    /// @notice The reported result was challenged and replaced.
    /// @param mid The market id.
    /// @param challenger The challenger, now the current reporter.
    /// @param option The new option index.
    /// @param deadlineAt When the new result locks if not challenged.
    event ResultChallenged(uint256 indexed mid, address indexed challenger, uint8 option, uint40 deadlineAt);

    /// @notice A closing challenge was made.
    /// @dev nowContested is true when this closing challenge marks the market contested; false means it was already
    /// contested (closingChallenge requires a result submitted before 108h, so a closing challenge never happens in
    /// a market with no result).
    /// @param mid The market id.
    /// @param challenger The challenger.
    /// @param option The proposed option index.
    /// @param nowContested Whether this challenge made the market contested.
    event ClosingChallenged(uint256 indexed mid, address indexed challenger, uint8 option, bool nowContested);

    /// @notice A UMA request was sent to the adapter.
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @param requester The requester (the asserter).
    /// @param adapter The UMA adapter.
    /// @param assertionId The UMA assertion id.
    /// @param bond The bond forwarded (msg.value).
    event UmaRequested(
        uint256 indexed mid, uint8 option, address indexed requester, address adapter, bytes32 assertionId, uint256 bond
    );

    /// @notice A confirmed UMA assertion locked the result.
    /// @param mid The market id.
    /// @param option The locked option index.
    /// @param lockAt The lock time (the arrival time).
    event UmaResultLocked(uint256 indexed mid, uint8 option, uint40 lockAt);

    /// @notice UMA rejected the assertion; recorded only.
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @param arrivalAt The arrival time.
    event UmaAssertionRejected(uint256 indexed mid, uint8 option, uint40 arrivalAt);

    /// @notice A confirmation arrived at or after E + 120 hours; recorded only.
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @param arrivalAt The arrival time.
    event UmaLateIgnored(uint256 indexed mid, uint8 option, uint40 arrivalAt);

    /// @notice A confirmation arrived after the result had locked by another path; recorded only.
    /// @param mid The market id.
    /// @param option The asserted option index.
    /// @param source The source that locked the result (enum Source).
    /// @param arrivalAt The arrival time.
    event UmaIgnoredLocked(uint256 indexed mid, uint8 option, uint8 source, uint40 arrivalAt);

    /// @notice A second delivery for an already delivered request was ignored.
    /// @param mid The market id.
    /// @param option The asserted option index.
    event UmaDuplicateIgnored(uint256 indexed mid, uint8 option);
}
