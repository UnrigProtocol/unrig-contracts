// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Minimal interface to the forge cheatcodes. forge-std is not installed, so only the cheatcodes the tests use
/// are declared. The address is forge's fixed `address(uint160(uint256(keccak256("hevm cheat code"))))`.
/// Add any missing cheatcode below rather than in a new file (convention: this is the only place cheatcodes are
/// declared).
interface Vm {
    // Time and block
    function warp(uint256 newTimestamp) external;
    function roll(uint256 newHeight) external;
    function fee(uint256 newBasefee) external;
    function chainId(uint256 newChainId) external;

    // Identity
    function prank(address msgSender) external;
    function prank(address msgSender, address txOrigin) external;
    function startPrank(address msgSender) external;
    function startPrank(address msgSender, address txOrigin) external;
    function stopPrank() external;

    // Balances and storage
    function deal(address who, uint256 newBalance) external;
    function store(address target, bytes32 slot, bytes32 value) external;
    function load(address target, bytes32 slot) external view returns (bytes32);
    function etch(address target, bytes calldata newRuntimeBytecode) external;
    function getCode(string calldata artifactPath) external view returns (bytes memory);
    function getDeployedCode(string calldata artifactPath) external view returns (bytes memory);
    function readFile(string calldata path) external view returns (string memory);
    function parseJsonKeys(string calldata json, string calldata key) external pure returns (string[] memory);
    function parseJsonUintArray(string calldata json, string calldata key) external pure returns (uint256[] memory);
    function parseJsonBytes(string calldata json, string calldata key) external pure returns (bytes memory);
    function parseJson(string calldata json, string calldata key) external pure returns (bytes memory);
    /// Storage access recording: `record()` starts recording, and `accesses(a)` returns the slots of account a
    /// that were read and those that were written. Differential checks use it to prove that both sides saw the
    /// same state, by comparing the value of every slot either side actually read, instead of assuming the
    /// seeding was complete.
    function record() external;
    function accesses(address target) external returns (bytes32[] memory readSlots, bytes32[] memory writeSlots);

    // Assertion helpers
    function expectRevert() external;
    function expectRevert(bytes4 revertData) external;
    function expectRevert(bytes calldata revertData) external;
    function expectEmit(bool checkTopic1, bool checkTopic2, bool checkTopic3, bool checkData) external;
    function expectEmit(bool checkTopic1, bool checkTopic2, bool checkTopic3, bool checkData, address emitter) external;
    function expectCall(address callee, bytes calldata data) external;
    function expectCall(address callee, bytes calldata data, uint64 count) external;
    function mockCall(address callee, bytes calldata data, bytes calldata returnData) external;
    function clearMockedCalls() external;
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);

    // Gas gate: run an entry point under a gas cap ("the test environment must enforce a per-call cap, or
    // assert the minimum gasLimit directly")
    function pauseGasMetering() external;
    function resumeGasMetering() external;
    function snapshotGasLastCall(string calldata name) external returns (uint256);

    // State snapshots (restored back and forth while bisecting the minimum gasLimit)
    function snapshotState() external returns (uint256);
    function revertToState(uint256 snapshotId) external returns (bool);

    // Miscellaneous
    function getNonce(address account) external view returns (uint64);
    function label(address account, string calldata newLabel) external;
    function addr(uint256 privateKey) external pure returns (address);
    function assume(bool condition) external pure;
    function toString(uint256 value) external pure returns (string memory);
    function envOr(string calldata name, uint256 defaultValue) external view returns (uint256);
    function writeFile(string calldata path, string calldata data) external;

    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }
}

address constant VM_ADDRESS = 0x7109709ECfa91a80626fF3989D68f67F5b1DD12D;
address constant CONSOLE_ADDRESS = 0x000000000000000000636F6e736F6c652e6c6f67;
