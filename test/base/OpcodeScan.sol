// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Opcode scan for the deployment checks. The requirement:
/// "The on-chain runtime code of every core contract, plus UmaAdapter and Converter, parsed as real opcodes
///  (`PUSH1`–`PUSH32` skip the data bytes that follow them; data is not read as opcodes),
///  contains no `DELEGATECALL` (0xF4), `CALLCODE` (0xF2) or `SELFDESTRUCT` (0xFF),
///  and does not read or write the EIP-1967 implementation, admin or beacon slot."
///
/// Implemented to the letter, that requirement gives false positives. Skipping PUSH immediates is only half of it:
/// solc puts `bytes` / `string` / `bytes32` constants in a data section at the end of the runtime code.
/// The data section is not code, but a linear scan still reads it as opcodes.
///
/// `Staking`'s data section is `fe 5d42d5c795ff8d93…`: one 32-byte constant that happens to contain a `0xff`
/// (right after `5d42d5c795`). So a script written to the letter flags a constant byte in the data section.
///
/// This scan therefore finds the boundary between the code and data sections first and scans only the code.
/// How the boundary is found: after an instruction with no fall-through successor
/// (`STOP` / `JUMP` / `RETURN` / `REVERT` / `INVALID` / `SELFDESTRUCT`) the next byte is reachable only by a jump,
/// and every solc jump target is a `JUMPDEST`. So "a terminating instruction followed by something other than
/// `JUMPDEST`" is the end of the code section. solc also separates code from data with `0xFE`, so the two criteria
/// corroborate each other: callers should also assert `code[codeEnd] == 0xFE`
/// (see `test_opcode_scan_clean` in `Deploy.t.sol`).
library OpScan {
    uint8 internal constant OP_STOP = 0x00;
    uint8 internal constant OP_JUMP = 0x56;
    uint8 internal constant OP_JUMPDEST = 0x5B;
    uint8 internal constant OP_PUSH1 = 0x60;
    uint8 internal constant OP_PUSH4 = 0x63;
    uint8 internal constant OP_PUSH32 = 0x7F;
    uint8 internal constant OP_CREATE = 0xF0;
    uint8 internal constant OP_CALL = 0xF1;
    uint8 internal constant OP_CALLCODE = 0xF2;
    uint8 internal constant OP_RETURN = 0xF3;
    uint8 internal constant OP_DELEGATECALL = 0xF4;
    uint8 internal constant OP_CREATE2 = 0xF5;
    uint8 internal constant OP_STATICCALL = 0xFA;
    uint8 internal constant OP_REVERT = 0xFD;
    uint8 internal constant OP_INVALID = 0xFE;
    uint8 internal constant OP_SELFDESTRUCT = 0xFF;

    struct Report {
        uint256 codeEnd; // end of the code section = start of the data section (code.length if there is none)
        uint8 hitOp; // forbidden opcode found; 0 = clean
        uint256 hitAt; // position of that opcode
        uint256 ops; // number of instructions parsed (non-degeneracy precondition: must not be 0)
    }

    /// No fall-through successor: the next instruction is reachable only by a jump
    function _terminates(uint8 o) private pure returns (bool) {
        return
            o == OP_STOP || o == OP_JUMP || o == OP_RETURN || o == OP_REVERT || o == OP_INVALID || o == OP_SELFDESTRUCT;
    }

    function scan(bytes memory code) internal pure returns (Report memory r) {
        uint256 n = code.length;
        uint256 i;
        bool term;
        while (i < n) {
            uint8 o = uint8(code[i]);
            if (term && o != OP_JUMPDEST) break; // end of the code section; data follows
            if (r.hitOp == 0 && (o == OP_DELEGATECALL || o == OP_CALLCODE || o == OP_SELFDESTRUCT)) {
                r.hitOp = o;
                r.hitAt = i;
            }
            term = _terminates(o);
            unchecked {
                ++r.ops;
                i += (o >= OP_PUSH1 && o <= OP_PUSH32) ? uint256(o) - 0x5E : 1;
            }
        }
        r.codeEnd = i > n ? n : i;
    }

    /// "Can this runtime code initiate an external call?" The forbidden set is wider than `scan`'s:
    /// besides `scan`'s three it also forbids `CALL` (0xF1), `STATICCALL` (0xFA), `CREATE` (0xF0), `CREATE2` (0xF5).
    ///
    /// It answers a separate, reusable question: is a contract structurally able to make an external call at all.
    /// Call it directly to pin a property such as "this address can never be the `msg.sender` of any call".
    /// ⚠ Think before relying on it: it only looks at runtime code. Something added later, such as `receive()`,
    /// a transfer hook or `rescue(address,bytes)`, invalidates the conclusion, and such a diff looks unrelated to
    /// the pinned property.
    ///
    /// `scan` asks "is it upgradeable?" and forbids only `DELEGATECALL` / `CALLCODE` / `SELFDESTRUCT`; this function
    /// asks something else, and the two forbidden sets should not be merged. The code/data boundary is found the
    /// same way as in `scan` (two copies of an engine that must stay identical bit for bit are the easiest place to
    /// go wrong: change both together).
    function hasAnyCall(bytes memory code) internal pure returns (uint8 hitOp, uint256 hitAt) {
        uint256 n = code.length;
        uint256 i;
        bool term;
        while (i < n) {
            uint8 o = uint8(code[i]);
            if (term && o != OP_JUMPDEST) break; // end of the code section; data follows
            if (
                o == OP_CALL || o == OP_CALLCODE || o == OP_DELEGATECALL || o == OP_STATICCALL || o == OP_CREATE
                    || o == OP_CREATE2 || o == OP_SELFDESTRUCT
            ) {
                return (o, i);
            }
            term = _terminates(o);
            unchecked {
                i += (o >= OP_PUSH1 && o <= OP_PUSH32) ? uint256(o) - 0x5E : 1;
            }
        }
        return (0, 0);
    }

    /// The literal implementation: skips PUSH immediates but ignores the boundary between code and data.
    /// For comparison only: `test_literal_version_false_positives_on_staking` in `Deploy.t.sol` uses it to show
    /// that this version flags `Staking`. Do not use it as a check.
    function scanPushOnly(bytes memory code) internal pure returns (uint8 hitOp, uint256 hitAt) {
        uint256 n = code.length;
        uint256 i;
        while (i < n) {
            uint8 o = uint8(code[i]);
            if (o == OP_DELEGATECALL || o == OP_CALLCODE || o == OP_SELFDESTRUCT) {
                return (o, i);
            }
            unchecked {
                i += (o >= OP_PUSH1 && o <= OP_PUSH32) ? uint256(o) - 0x5E : 1;
            }
        }
        return (0, 0);
    }

    /// Whether a 32-byte constant appears as a `PUSH32` immediate.
    /// The requirement only forbids `SLOAD` / `SSTORE` with one of the three slot values as operand; this check is
    /// stricter: the constant must not appear at all. The slot values are a `keccak` minus one, so a chance match is
    /// out of the question and the stricter check cannot cause false positives.
    function pushesWord(bytes memory code, bytes32 w) internal pure returns (bool) {
        uint256 n = code.length;
        if (n < 33) return false;
        for (uint256 i = 0; i + 33 <= n; ++i) {
            if (uint8(code[i]) != OP_PUSH32) continue;
            bytes32 v;
            assembly {
                v := mload(add(add(code, 0x21), i))
            }
            if (v == w) return true;
        }
        return false;
    }

    /// Whether the function dispatcher contains this selector. solc's dispatcher always does `PUSH4 <selector>`
    /// followed by a compare, so this walks the real opcodes and only looks at `PUSH4` immediates.
    /// Searching the raw bytes for the four bytes would also match constants, addresses, even the tail of another
    /// selector.
    function pushesSelector(bytes memory code, bytes4 sel) internal pure returns (bool) {
        uint256 n = code.length;
        uint256 i;
        bool term;
        while (i < n) {
            uint8 o = uint8(code[i]);
            if (term && o != OP_JUMPDEST) break;
            if (o == OP_PUSH4 && i + 5 <= n) {
                if (code[i + 1] == sel[0] && code[i + 2] == sel[1] && code[i + 3] == sel[2] && code[i + 4] == sel[3]) {
                    return true;
                }
            }
            term = _terminates(o);
            unchecked {
                i += (o >= OP_PUSH1 && o <= OP_PUSH32) ? uint256(o) - 0x5E : 1;
            }
        }
        return false;
    }

    /// The three EIP-1967 slots (per the EIP: `keccak256('eip1967.proxy.<name>') - 1`).
    /// Computed rather than written as magic numbers: a mistyped magic number would go unnoticed.
    function slot1967Implementation() internal pure returns (bytes32) {
        return bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1);
    }

    function slot1967Admin() internal pure returns (bytes32) {
        return bytes32(uint256(keccak256("eip1967.proxy.admin")) - 1);
    }

    function slot1967Beacon() internal pure returns (bytes32) {
        return bytes32(uint256(keccak256("eip1967.proxy.beacon")) - 1);
    }
}
