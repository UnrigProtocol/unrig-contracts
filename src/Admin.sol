// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IAdmin} from "./interfaces/IAdmin.sol";
import "./interfaces/UnrigErrors.sol";

/// @title Admin
/// @notice Per-version administration: one instance per protocol version.
/// @dev The UMA adapter address is immutable: no function can change it after deployment, and no
/// storage slot holds it. Consequences (E = the market's endTime):
/// - The adapter's `OO` and `LIVENESS` (immutables of UmaAdapter) cannot change within this
///   version. If `LIVENESS` >= 72 hours the UMA path never delivers: a request opens at E+48h
///   at the earliest, so confirmation comes at E+48h+LIVENESS >= E+120h, and `deliverUma`
///   records every such result as LATE; the UMA window of WP Ch.4, "2. UMA External Arbitration (48 – 120 hours)"
///   then cannot work. If `OO` is wrong, that address decides the result of every market that has an open UMA
///   request and is not yet locked.
/// - A different external arbitration source can be used only from the next version on, and
///   only for new markets. Markets of an older version that receive a wrong UMA result have no
///   on-chain remedy in this version; the remedy is to deploy a new version.
/// @custom:security-contact security@unrig.io
contract Admin is IAdmin {
    // ----- S0: newMarketsStopped and promoterCount packed into one storage slot -----
    struct S0 {
        bool newMarketsStopped; // 8 bits
        uint32 promoterCount; // 32 bits
    }

    S0 internal s0;

    // Owner, treasury and team are immutable: set in the constructor and never changed.
    address internal immutable _owner;
    address internal immutable _treasury;
    address internal immutable _team;

    mapping(address => uint32) internal promoterIdOf;
    mapping(uint32 => address) internal promoterAddr;

    /// The single UMA adapter, fixed at deployment.
    address internal immutable _UMA_ADAPTER;

    // ----- Constructor -----
    /// @dev Admin makes no external calls. New market creation starts stopped. Emits OwnershipTransferred(address(0),
    /// owner_) and NewMarketsStoppedSet(true).
    /// Reverts: ZeroAddress if any argument is the zero address; RolesNotDistinct if treasury_ == team_.
    /// @param owner_ The owner (a multisig); immutable.
    /// @param treasury_ The Protocol Treasury; immutable.
    /// @param team_ The team address; immutable, must differ from treasury_.
    /// @param umaAdapter_ The UMA adapter; immutable.
    constructor(address owner_, address treasury_, address team_, address umaAdapter_) {
        if (owner_ == address(0) || treasury_ == address(0) || team_ == address(0) || umaAdapter_ == address(0)) {
            revert ZeroAddress();
        }
        // Treasury and team must be different addresses: the Protocol Treasury and the
        // Founding Team (5%) are two separate recipients (WP Ch.2). Both are immutable, so the
        // check holds for the contract's whole lifetime; Token applies the same kind of rule to its
        // `ecosystemFund_` and `earlyRewards_`.
        if (treasury_ == team_) revert RolesNotDistinct();
        _owner = owner_;
        _treasury = treasury_;
        _team = team_;
        _UMA_ADAPTER = umaAdapter_;
        // New market creation starts stopped: the owner resumes it with setNewMarketsStopped(false)
        // once the deployment has been checked, so no market can be created before that
        s0.newMarketsStopped = true;
        emit OwnershipTransferred(address(0), owner_);
        emit NewMarketsStoppedSet(true);
    }

    // ----------------- Owner -----------------
    // The owner's only entry point is setNewMarketsStopped: true stops new market creation (WP Ch.9),
    // false resumes it. The owner has no role in outcome determination: the UMA adapter is immutable.

    /// @inheritdoc IAdmin
    function setNewMarketsStopped(bool stopped) external {
        if (msg.sender != _owner) revert NotOwner();
        s0.newMarketsStopped = stopped;
        emit NewMarketsStoppedSet(stopped);
    }

    // ----------------- Anyone -----------------

    /// @inheritdoc IAdmin
    function registerPromoter() external {
        S0 memory s = s0;
        uint32 id0 = promoterIdOf[msg.sender];
        if (id0 != 0) revert AlreadyPromoter(id0);
        if (s.promoterCount == type(uint32).max) revert TooManyPromoters();
        uint32 id = s.promoterCount + 1;
        s.promoterCount = id;
        promoterIdOf[msg.sender] = id;
        promoterAddr[id] = msg.sender;
        s0 = s;
        emit PromoterRegistered(msg.sender, id);
    }

    // ----------------- Views used by this version's contracts -----------------

    /// @inheritdoc IAdmin
    function umaAdapter() external view returns (address) {
        return _UMA_ADAPTER;
    }

    /// @inheritdoc IAdmin
    function treasury() external view returns (address) {
        return _treasury;
    }

    /// @inheritdoc IAdmin
    function team() external view returns (address) {
        return _team;
    }

    /// @inheritdoc IAdmin
    function promoterId(address a) external view returns (uint32) {
        return promoterIdOf[a];
    }

    /// @inheritdoc IAdmin
    function promoterAt(uint32 id) external view returns (address) {
        return promoterAddr[id];
    }

    // ----------------- Other views -----------------

    /// @inheritdoc IAdmin
    function newMarketsStopped() external view returns (bool) {
        return s0.newMarketsStopped;
    }

    /// @inheritdoc IAdmin
    function promoterCount() external view returns (uint32) {
        return s0.promoterCount;
    }

    /// @inheritdoc IAdmin
    function owner() external view returns (address) {
        return _owner;
    }
}
