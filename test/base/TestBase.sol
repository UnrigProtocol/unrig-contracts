// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Vm, VM_ADDRESS, CONSOLE_ADDRESS} from "./Vm.sol";

/// Test base. There is no forge-std, so the shared pieces live here:
///   (1) the `vm` cheatcode handle; (2) assertions; (3) `log`; (4) two ways of measuring gas (actual gas used, and
///   the minimum gasLimit by binary search).
/// Every test is `contract XxxTest is TestBase`; do not write a separate set of assertions, or the numbers stop
/// being comparable.
abstract contract TestBase {
    Vm internal constant vm = Vm(VM_ADDRESS);

    // ───── Assertions (a failure reverts, which forge reports as a failed test) ─────
    function assertTrue(bool c) internal pure {
        if (!c) revert("assertTrue");
    }

    function assertTrue(bool c, string memory why) internal pure {
        if (!c) revert(why);
    }

    function assertFalse(bool c, string memory why) internal pure {
        if (c) revert(why);
    }

    function assertEq(uint256 a, uint256 b, string memory why) internal pure {
        if (a != b) revert(string.concat(why, ": ", _u(a), " != ", _u(b)));
    }

    function assertEq(int256 a, int256 b, string memory why) internal pure {
        if (a != b) revert(string.concat(why, ": ", _i(a), " != ", _i(b)));
    }

    function assertEq(address a, address b, string memory why) internal pure {
        if (a != b) revert(why);
    }

    function assertEq(bytes32 a, bytes32 b, string memory why) internal pure {
        if (a != b) revert(why);
    }

    function assertLe(uint256 a, uint256 b, string memory why) internal pure {
        if (a > b) revert(string.concat(why, ": ", _u(a), " > ", _u(b)));
    }

    function assertGe(uint256 a, uint256 b, string memory why) internal pure {
        if (a < b) revert(string.concat(why, ": ", _u(a), " < ", _u(b)));
    }

    /// Absolute error at most tol
    function assertApproxAbs(uint256 a, uint256 b, uint256 tol, string memory why) internal pure {
        uint256 d = a > b ? a - b : b - a;
        if (d > tol) revert(string.concat(why, ": |", _u(a), " - ", _u(b), "| = ", _u(d)));
    }

    function assertApproxAbs(int256 a, int256 b, uint256 tol, string memory why) internal pure {
        uint256 d = a > b ? uint256(a - b) : uint256(b - a);
        if (d > tol) revert(string.concat(why, ": |", _i(a), " - ", _i(b), "| = ", _u(d)));
    }

    /// Relative error at most ppm/1e6
    function assertApproxRel(uint256 a, uint256 b, uint256 ppm, string memory why) internal pure {
        uint256 d = a > b ? a - b : b - a;
        uint256 base = b == 0 ? 1 : b;
        if (d * 1e6 > ppm * base) revert(string.concat(why, ": rel too big, d = ", _u(d)));
    }

    function bound(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint256) {
        if (lo > hi) revert("bound: lo > hi");
        unchecked {
            return lo + (x % (hi - lo + 1));
        }
    }

    // ───── Gas measurement (two ways) ─────

    /// Way 1: actual gas used. Usage:
    ///   uint256 g = gasBefore(); target.call(...); uint256 used = gasAfter(g);
    function gasBefore() internal view returns (uint256) {
        return gasleft();
    }

    function gasAfter(uint256 before) internal view returns (uint256) {
        return before - gasleft();
    }

    /// Way 2: the minimum gasLimit needed to run to completion in the worst valid case, found by binary search.
    /// Method: bisect between lo and hi, calling `target.call{gas: mid}(data)` each time; on success, lower the
    /// upper bound. Note: EIP-150's 63/64 rule gives the inner call slightly less than mid, which is exactly the
    /// figure we want to measure.
    /// Each trial is wrapped in a state snapshot and reverted, so the caller does not need to clean up.
    function minGasLimit(address target, bytes memory data, uint256 lo, uint256 hi) internal returns (uint256) {
        // First confirm hi succeeds; otherwise the upper bound is too low
        uint256 s = vm.snapshotState();
        (bool ok,) = target.call{gas: hi}(data);
        vm.revertToState(s);
        if (!ok) revert("minGasLimit: hi too low");

        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            s = vm.snapshotState();
            (bool k,) = target.call{gas: mid}(data);
            vm.revertToState(s);
            if (k) hi = mid;
            else lo = mid + 1;
        }
        return hi;
    }

    /// Gas cap: 12.5M
    uint256 internal constant GAS_CAP = 12_500_000;

    function assertUnderCap(uint256 minLimit, string memory entry) internal pure {
        if (minLimit > GAS_CAP) {
            revert(string.concat("gas over cap @ ", entry, ": ", _u(minLimit)));
        }
    }

    /// One line of the gas table: entry name + actual gas used + minimum gasLimit
    function reportGas(string memory entry, uint256 used, uint256 minLimit) internal pure {
        log(string.concat("[gas] ", entry, " used=", _u(used), " minLimit=", _u(minLimit)));
    }

    // ───── log (forge's console address; works without forge-std) ─────
    function log(string memory s) internal pure {
        _console(abi.encodeWithSignature("log(string)", s));
    }

    function log(string memory s, uint256 v) internal pure {
        _console(abi.encodeWithSignature("log(string,uint256)", s, v));
    }

    function log(string memory s, int256 v) internal pure {
        _console(abi.encodeWithSignature("log(string,int256)", s, v));
    }

    function log(string memory s, address v) internal pure {
        _console(abi.encodeWithSignature("log(string,address)", s, v));
    }

    /// A staticcall is itself view; logging does not change state, so, as forge-std does, the function pointer is
    /// cast to pure so that every assertion helper does not have to be view.
    function _console(bytes memory payload) private pure {
        _asPure(_consoleView)(payload);
    }

    function _consoleView(bytes memory payload) private view {
        address c = CONSOLE_ADDRESS;
        /// @solidity memory-safe-assembly
        assembly {
            pop(staticcall(gas(), c, add(payload, 0x20), mload(payload), 0x00, 0x00))
        }
    }

    function _asPure(function(bytes memory) internal view fnIn)
        private
        pure
        returns (function(bytes memory) internal pure fnOut)
    {
        assembly {
            fnOut := fnIn
        }
    }

    // ───── Number to string (for assertion messages) ─────
    function _u(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 n = v;
        uint256 len;
        while (n != 0) {
            ++len;
            n /= 10;
        }
        bytes memory b = new bytes(len);
        while (v != 0) {
            b[--len] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        return string(b);
    }

    function _i(int256 v) internal pure returns (string memory) {
        return v < 0 ? string.concat("-", _u(uint256(-v))) : _u(uint256(v));
    }
}
