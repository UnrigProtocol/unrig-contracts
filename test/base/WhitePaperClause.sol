// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Verbatim text of the Standard Protocol Clause (WP Ch.8, "When Void Must Be Selected").
///
/// The clause is three lines, one function each (`clauseLine1` to `clauseLine3`):
/// line 1 is 101 bytes, line 2 is 370 bytes, line 3 is 548 bytes;
/// joined by single LFs they total 1,021 bytes. The dashes are U+2014 (UTF-8 `e2 80 94`);
/// everything else is ASCII, so those bytes are escaped here instead of using a unicode literal.
///
/// This is the expected value, not the thing under test. `test_protocol_clause_bytes` in
/// `test/unit/Outcome.t.sol` writes its expectation as a magic keccak constant, which cannot show where
/// it came from: if one space in the whitepaper changed, nobody would notice that the constant must change too.
/// The clause text in this file is copied verbatim from the whitepaper.
library WhitePaperClause {
    /// Clause line 1 of 3, 101 bytes
    function clauseLine1() internal pure returns (bytes memory) {
        return bytes(
            "Standard Protocol Clause: The market outcome MUST be \"Void\" if ANY of the following condit" "ions apply."
        );
    }

    /// Clause line 2 of 3, 370 bytes
    function clauseLine2() internal pure returns (bytes memory) {
        return bytes(
            "Category A \xe2\x80\x94 Result does not exist or cannot be determined: (1) The event outcome"
            " is ambiguous. (2) Data sources are inaccessible or contradictory. (3) The event is cancelle"
            "d without a pre-defined rule. (4) The actual outcome does not correspond to any of the avail"
            "able options. (5) The outcome cannot be independently verified through publicly accessible i" "nformation."
        );
    }

    /// Clause line 3 of 3, 548 bytes
    function clauseLine3() internal pure returns (bytes memory) {
        return bytes(
            "Category B \xe2\x80\x94 Market creates destructive incentive: The market creates a direct fi"
            "nancial incentive for a participant to cause harm to a specific identifiable target. This co"
            "ndition is met when BOTH are true: (a) the market identifies a specific target, including bu"
            "t not limited to a person, group, organization, facility, location, or asset, AND (b) a part"
            "icipant could directly cause the outcome through harmful acts, including but not limited to:"
            " violence, threats, arson, sabotage, hacking, kidnapping, blackmail, fraud, or privacy viola" "tion."
        );
    }

    /// The three lines joined by single LFs
    function clause() internal pure returns (bytes memory) {
        return bytes.concat(clauseLine1(), LF, clauseLine2(), LF, clauseLine3());
    }

    bytes internal constant LF = hex"0a";
}
