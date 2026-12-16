// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Minimal mock of UMA OptimisticOracleV3:
/// assertTruth with the exact nine-parameter signature, getMinimumBond and defaultIdentifier,
/// plus two test-driver entry points, resolve / dispute, that fire UmaAdapter's two callbacks.
///
/// Matches mainnet OOv3 on the points that matter:
///  - assertTruth pulls `bond` units of `currency` from msg.sender (the adapter approves first);
///  - making an assertion does not call back the asserter or callbackRecipient;
///  - the assertionId preimage includes this contract's address and the timestamp, so it cannot be computed outside.
/// Test use only.
interface IOOv3CallbackRecipient {
    function assertionResolvedCallback(bytes32 assertionId, bool assertedTruthfully) external;
    function assertionDisputedCallback(bytes32 assertionId) external;
}

interface IERC20Pull {
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
}

contract UmaOOv3Mock {
    struct Assertion {
        address asserter;
        address callbackRecipient;
        address escalationManager;
        address currency;
        uint256 bond;
        uint64 liveness;
        uint64 assertionTime;
        bytes32 identifier;
        bytes32 domainId;
        bool settled;
        bool disputed;
        bool truthful;
    }

    mapping(bytes32 => Assertion) public assertions;

    /// Returns the whole struct. The public mapping getter returns twelve values; destructuring them in a test
    /// hits the stack limit.
    function assertionOf(bytes32 id) external view returns (Assertion memory) {
        return assertions[id];
    }
    mapping(address => uint256) public minimumBond; // currency → minimum bond
    bytes32 public defaultIdentifier = "ASSERT_TRUTH";

    uint256 private _nonce;

    /// true: assertTruth reverts outright (tests that an OOv3 revert bubbles up)
    bool public reverting;
    /// Gas burned at the start of every assertTruth call (for the gas upper-bound runs with long assertion texts)
    uint256 public gasBurn;

    event AssertionMade(bytes32 indexed assertionId, address indexed asserter, uint256 bond, bytes claim);

    // ───── Test switches ─────
    function setMinimumBond(address currency, uint256 v) external {
        minimumBond[currency] = v;
    }

    function setDefaultIdentifier(bytes32 v) external {
        defaultIdentifier = v;
    }

    function setReverting(bool v) external {
        reverting = v;
    }

    function setGasBurn(uint256 v) external {
        gasBurn = v;
    }

    // ───── OOv3 interface ─────

    function getMinimumBond(address currency) external view returns (uint256) {
        return minimumBond[currency];
    }

    /// Same nine-parameter signature as OOv3
    function assertTruth(
        bytes calldata claim,
        address asserter,
        address callbackRecipient,
        address escalationManager,
        uint64 liveness,
        address currency,
        uint256 bond,
        bytes32 identifier,
        bytes32 domainId
    ) external returns (bytes32 assertionId) {
        require(!reverting, "OOv3Mock: refused");
        _burn();

        require(bond >= minimumBond[currency], "OOv3Mock: bond too low");
        if (bond != 0) {
            require(IERC20Pull(currency).transferFrom(msg.sender, address(this), bond), "OOv3Mock: bond pull");
        }

        unchecked {
            ++_nonce;
        }
        // The preimage includes this contract's address and the timestamp: not computable outside
        assertionId = keccak256(abi.encode(address(this), block.timestamp, _nonce, keccak256(claim)));

        assertions[assertionId] = Assertion({
            asserter: asserter,
            callbackRecipient: callbackRecipient,
            escalationManager: escalationManager,
            currency: currency,
            bond: bond,
            liveness: liveness,
            assertionTime: uint64(block.timestamp),
            identifier: identifier,
            domainId: domainId,
            settled: false,
            disputed: false,
            truthful: false
        });

        emit AssertionMade(assertionId, asserter, bond, claim);
        // No callback to callbackRecipient here, same as mainnet OOv3
    }

    // ───── Test drivers: fire the two callbacks ─────

    /// Settles and calls assertionResolvedCallback; if truthful, returns the bond to the asserter
    function resolve(bytes32 assertionId, bool truthful) external {
        Assertion storage a = assertions[assertionId];
        require(a.asserter != address(0), "OOv3Mock: unknown");
        require(!a.settled, "OOv3Mock: settled");
        a.settled = true;
        a.truthful = truthful;
        if (truthful && a.bond != 0) {
            require(IERC20Pull(a.currency).transfer(a.asserter, a.bond), "OOv3Mock: bond back");
        }
        if (a.callbackRecipient != address(0)) {
            IOOv3CallbackRecipient(a.callbackRecipient).assertionResolvedCallback(assertionId, truthful);
        }
    }

    /// Calls assertionDisputedCallback (does not settle)
    function dispute(bytes32 assertionId) external {
        Assertion storage a = assertions[assertionId];
        require(a.asserter != address(0), "OOv3Mock: unknown");
        a.disputed = true;
        if (a.callbackRecipient != address(0)) {
            IOOv3CallbackRecipient(a.callbackRecipient).assertionDisputedCallback(assertionId);
        }
    }

    /// Calls the callback on any address: for the "unknown id emits an event and returns" and
    /// "only the OO may call" tests
    function callResolvedOn(address target, bytes32 assertionId, bool truthful) external {
        IOOv3CallbackRecipient(target).assertionResolvedCallback(assertionId, truthful);
    }

    function callDisputedOn(address target, bytes32 assertionId) external {
        IOOv3CallbackRecipient(target).assertionDisputedCallback(assertionId);
    }

    function _burn() internal view {
        uint256 target = gasBurn;
        if (target == 0) return;
        uint256 start = gasleft();
        while (start - gasleft() < target) {}
    }
}
