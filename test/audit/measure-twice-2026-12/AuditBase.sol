// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../../base/TestBase.sol";
import {Live} from "../../base/Live.sol";
import {
    PayIn,
    PayOut,
    ClaimItem,
    ItemResult,
    Receipt,
    PreviewBlock,
    ItemKind,
    ItemStatus,
    Status
} from "../../../src/interfaces/UnrigTypes.sol";

/// Shared base for the tests in this directory.
/// All thirteen contracts are real (`Live`: the unsplit Markets, statement-for-statement identical to MarketsSplit).
/// Every expected value is computed by hand in its test from the requirements / whitepaper and written as a literal,
/// never read from the contract under test.
abstract contract AuditBase is TestBase, Live {
    address constant CREATOR = address(0xC0);
    address constant BOB = address(0xB0B);
    address constant CAROL = address(0xCA401);
    address constant DAVE = address(0xDA7E);
    address constant EVE = address(0xE7E);
    address constant PROMO = address(0x9909);
    uint256 constant T0 = 1_700_000_000;
    uint256 constant X = 1_000e18;
    uint256 constant ONE_B = 1_000_000_000e18;

    uint40 START;
    uint40 END;

    function nonceHint() internal view override returns (uint64) {
        return vm.getNonce(address(this));
    }

    function _boot() internal {
        vm.warp(T0);
        deployLive();
        fund(CREATOR);
        fund(BOB);
        fund(CAROL);
        fund(DAVE);
        fund(EVE);
        START = uint40(T0);
        END = uint40(T0 + 30 days);
    }

    function _out() internal pure returns (PayOut memory) {
        return PayOut(false, false);
    }

    function _buy(address who, uint256 mid, uint8 option, uint256 amount, address promoter) internal {
        vm.prank(who);
        markets.buyIn(mid, option, amount, promoter, PayIn.STABLE);
    }

    /// The creator reports `option` at E+1h; no challenge within 12 hours ⟹ locked by local reporting
    function _lockByCreator(uint256 mid, uint8 option) internal {
        vm.warp(uint256(END) + 1 hours);
        vm.prank(CREATOR);
        outcome.report(mid, option, PayIn.STABLE);
        vm.warp(uint256(END) + 14 hours);
        (uint8 st, uint8 res,,) = outcome.resolution(mid);
        assertEq(uint256(st), uint256(uint8(Status.LOCKED)), "precondition: locked");
        assertEq(uint256(res), uint256(option), "precondition: result");
    }

    function _item(ItemKind k, uint256 mid, uint256 a, uint256 b) internal pure returns (ClaimItem memory) {
        return ClaimItem(uint8(k), mid, a, b);
    }

    function _one(ItemKind k, uint256 mid, uint256 a, uint256 b) internal pure returns (ClaimItem[] memory items) {
        items = new ClaimItem[](1);
        items[0] = _item(k, mid, a, b);
    }

    /// Previews, then claims, and compares field by field (the seven Receipt fields + four fields per item);
    /// returns the receipt of the actual claim
    function _claimChecked(address user, ClaimItem[] memory items) internal returns (Receipt memory rc) {
        Receipt memory prc;
        ItemResult[] memory pr;
        ItemResult[] memory res;
        (pr, prc,) = settlement.previewClaim(user, items, _out());
        vm.prank(user);
        (res, rc) = settlement.claim(items, _out());
        _sameReceipt(prc, rc);
        for (uint256 i = 0; i < items.length; ++i) {
            assertEq(uint256(pr[i].status), uint256(res[i].status), "preview/claim status");
            assertEq(pr[i].stableAmt, res[i].stableAmt, "preview/claim stableAmt");
            assertEq(pr[i].ethAmt, res[i].ethAmt, "preview/claim ethAmt");
            assertEq(pr[i].unrigAmt, res[i].unrigAmt, "preview/claim unrigAmt");
        }
    }

    function _sameReceipt(Receipt memory a, Receipt memory b) internal pure {
        assertEq(a.stableTotal, b.stableTotal, "preview/claim stableTotal");
        assertEq(a.usdcOut, b.usdcOut, "preview/claim usdcOut");
        assertEq(a.stableDust, b.stableDust, "preview/claim stableDust");
        assertEq(a.ethTotal, b.ethTotal, "preview/claim ethTotal");
        assertTrue(a.asEth == b.asEth, "preview/claim asEth");
        assertEq(a.unrigTotal, b.unrigTotal, "preview/claim unrigTotal");
        assertEq(a.earlyTotal, b.earlyTotal, "preview/claim earlyTotal");
    }

    /// Sets Token's tally.minted (low 128 bits of slot 3) to v, so tests can get near the 1B line without running
    /// tens of thousands of markets
    function _setMinted(uint256 v) internal {
        uint256 raw = uint256(vm.load(address(unrig), bytes32(uint256(3))));
        uint256 held = raw >> 128;
        vm.store(address(unrig), bytes32(uint256(3)), bytes32((held << 128) | v));
        assertEq(unrig.minted(), v, "precondition: minted written to the right slot");
        assertEq(unrig.totalHeld(), held, "precondition: totalHeld untouched");
    }
}
