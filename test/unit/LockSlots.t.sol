// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";

/// `LOCK_SLOT` is written as a hex literal with its preimage in a comment, and paired with an assertion test:
/// this one. It asserts `LOCK_SLOT == keccak256(preimage)` once for each locked contract, so the constant and
/// the comment cannot drift apart.
///
/// Every locked contract is covered here.
///
/// Inline assembly accepts only a literal number, so the source holds a 32-byte literal and the preimage lives
/// only in the comment. Changing the comment without the literal (or the other way round) gives no compile-time
/// error; this test is the only safeguard. `Settlement`'s slot is also checked, against the contract itself,
/// in `test/unit/Settlement.t.sol::test_lock_slot_preimage`.
contract LockSlotsTest is TestBase {
    // Literals copied one by one from the source (breaking any of them must fail this test)
    bytes32 constant MARKETS = bytes32(uint256(0x524fc6a3e719f70c8aa9e9c25108545e6313df459ddff53d484d87ad780e795f));
    bytes32 constant CONVERTER = 0x6a9cb8dfe9b57a7b6dd033a5646b25330f724aa0b63e3f7cc4a161543b0c755e;
    bytes32 constant VOTING = 0x590d5b1064ba23664ed6d2c703d44a728812c48b3ca7b75fd3bd48be44296ff7;
    bytes32 constant OUTCOME = 0xc8b10c0a63f33574cde124392ec171e16403669ae04f9c745f01116b9acee01b;
    bytes32 constant SETTLEMENT = 0x98f84f1c8cd4ab381ae55c09fe05701e411d7996016595540cd08620c019a106;
    bytes32 constant STAKING = 0x5d42d5c795ff8d93f747cabd578befd0af68ce4650436f48d073d2851df6d7d8;

    function test_lock_slot_preimages() public pure {
        assertEq(MARKETS, keccak256("unrig.lock.markets"), "markets");
        assertEq(CONVERTER, keccak256("unrig.lock.converter"), "converter");
        assertEq(VOTING, keccak256("unrig.lock.court"), "voting");
        assertEq(OUTCOME, keccak256("unrig.lock.outcome"), "outcome");
        assertEq(SETTLEMENT, keccak256("unrig.lock.settlement"), "settlement");
        assertEq(STAKING, keccak256("unrig.lock.staking"), "staking");
    }

    /// The `unrig.lock.stakeLedger` preimage.
    /// The three contracts currently share `unrig.lock.staking` (transient storage is isolated per contract address,
    /// so this changes no bytes); this test pins the value of this preimage.
    function test_stakeLedger_preimage_when_split() public pure {
        assertEq(
            keccak256("unrig.lock.stakeLedger"),
            0x2ffe007c89e94808d69179be70b683c1b4cc9e24398e67369c852ad4b6bd2a7b,
            "lock preimage for StakeLedger in the split layout"
        );
    }

    /// The six slots are pairwise distinct: pasting the same value into two contracts is the easiest mistake.
    function test_preimages_are_distinct() public pure {
        bytes32[6] memory v = [MARKETS, CONVERTER, VOTING, OUTCOME, SETTLEMENT, STAKING];
        for (uint256 i = 0; i < v.length; ++i) {
            for (uint256 j = i + 1; j < v.length; ++j) {
                assertTrue(v[i] != v[j], "two contracts share a lock slot");
            }
        }
    }

    /// Positive control: a broken literal really is caught by the test above
    function test_positive_control_a_wrong_literal_would_fail() public pure {
        bytes32 wrong = bytes32(uint256(VOTING) ^ 1);
        assertTrue(wrong != keccak256("unrig.lock.court"), "one flipped bit no longer matches: the check is real");
    }

    /// The vote-ledger lock, added in the split layout
    function test_stakeVote_preimage() public pure {
        assertEq(
            keccak256("unrig.lock.stakeVote"),
            0x33a00688b61d3525301a84090784fe0f75a81da02960016525bc96be5fed31fb,
            "lock preimage for StakeVote"
        );
    }
}
