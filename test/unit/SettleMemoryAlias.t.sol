// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";

/// Pins one Solidity semantic and guards against the aliasing trap in `StakingPersonal._settle`.
///
/// Background: if `src/base/StakingPersonal.sol` were written as
///   ```
///   m.aP = aPaid[u];   // storage → memory: independent copy
///   m.aL = m.aP;       // memory  → memory: copies the reference only
///   ```
/// then `m.aL[a] = aR[a]` in `_slow` would write through to `m.aP`, and all three uses in `_tailAdd`
/// (`ow += stake·(aS − aP)`, the ghost term, the left end of `_dbSum`) would read a modified aPaid.
/// `aL` and `aPaid` are two separate quantities.
contract SettleMemoryAliasTest is TestBase {
    struct SMLike {
        uint256[2] aP;
        uint256[2] aL;
        uint256[2] aS;
    }

    uint256[2] internal stored;

    function setUp() public {
        stored[0] = 100;
        stored[1] = 200;
    }

    /// Counterexample: a memory → memory assignment copies only the reference, so writing aL writes aP
    function test_memory_to_memory_assignment_aliases() public view {
        SMLike memory m;
        m.aP = stored; // storage → memory: independent copy
        m.aL = m.aP; // memory → memory: reference
        m.aL[0] = 999;
        assertEq(m.aP[0], 999, "memory-to-memory is a reference, not a copy");
        assertEq(stored[0], 100, "storage copy is independent");
    }

    /// Correct form: after an element-wise copy the two are independent, which is how `_settle` does it
    function test_elementwise_copy_is_independent() public view {
        SMLike memory m;
        m.aP = stored;
        m.aL[0] = m.aP[0];
        m.aL[1] = m.aP[1];
        m.aL[0] = 999;
        assertEq(m.aP[0], 100, "aP untouched");
        assertEq(m.aL[0], 999, "aL advanced");
    }

    /// The arithmetic of that `_tailAdd` term on its own: under aliasing the whole 1x-stake base term is lost
    function test_base_dividend_term_vanishes_under_aliasing() public view {
        uint256 stake = 1_000e18;
        uint256 aNow = 500; // accumulator at settlement time
        uint256[2] memory seg = [uint256(300), 500]; // the two right endpoints _slow walks through

        // aliased: every segment advance of aL writes through to aP, ending with aP == aNow
        SMLike memory bad;
        bad.aP = stored;
        bad.aL = bad.aP;
        for (uint256 i = 0; i < seg.length; ++i) {
            bad.aL[0] = seg[i];
        }
        uint256 owedBad = stake * (aNow - bad.aP[0]);

        // element-wise copy: aP stays at the aPaid from entry
        SMLike memory good;
        good.aP = stored;
        good.aL[0] = good.aP[0];
        good.aL[1] = good.aP[1];
        for (uint256 i = 0; i < seg.length; ++i) {
            good.aL[0] = seg[i];
        }
        uint256 owedGood = stake * (aNow - good.aP[0]);

        assertEq(owedBad, 0, "aliased: base term is exactly 0");
        assertEq(owedGood, stake * (aNow - 100), "fixed: base term is stake x (aS - aPaid)");
        assertTrue(owedGood > 0, "fixed term is non-zero");
    }

    /// Under aliasing the ghost term also hits a checked underflow: aEnd = min(eA, aS) can be below the modified aP
    function test_ghost_term_underflows_under_aliasing() public {
        SMLike memory bad;
        bad.aP = stored;
        bad.aL = bad.aP;
        bad.aL[0] = 500; // _slow advances to 500, writing through to aP
        uint256 aEnd = 400; // end value of the ghost's epoch, below 500
        vm.expectRevert(); // Panic(0x11): checked subtraction underflow
        this.ghostTerm(aEnd, bad.aP[0]);
    }

    function ghostTerm(uint256 aEnd, uint256 aPaid) external pure returns (uint256) {
        return 1e18 * (aEnd - aPaid);
    }
}
