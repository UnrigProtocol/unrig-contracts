// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20Mock} from "./ERC20Mock.sol";

/// Minimal mock of Maker's LitePSM.
/// Defaults to 1:1 with tin == tout == 0; fees and halting (HALTED = type(uint256).max) are settable, and so are
/// the pocket's balance and allowance, so every branch of _sellRail / _buyRail can be exercised. Test use only.
///
/// Semantics (same as mainnet LitePSM):
///  - sellGem(usr, gemAmt): pulls gemAmt USDC from msg.sender into the pocket and sends gemAmt·TO18 DAI to usr;
///  - buyGem(usr, gemAmt): pulls gemAmt·TO18 DAI from msg.sender and sends gemAmt USDC from the pocket to usr.
contract PsmMock {
    uint256 public constant HALTED = type(uint256).max;

    address public immutable gem; // USDC
    address public immutable dai; // DAI
    address public immutable pocket;
    uint256 public immutable to18ConversionFactor;

    uint256 public tin;
    uint256 public tout;

    constructor(address gem_, address dai_, address pocket_, uint256 to18_) {
        gem = gem_;
        dai = dai_;
        pocket = pocket_;
        to18ConversionFactor = to18_;
    }

    // ───── Test switches ─────
    function setTin(uint256 v) external {
        tin = v;
    }

    function setTout(uint256 v) external {
        tout = v;
    }

    function setHaltedIn() external {
        tin = HALTED;
    }

    function setHaltedOut() external {
        tout = HALTED;
    }

    /// Adjusts the PSM's own DAI buffer directly (tests PsmDaiShort)
    function fundDai(uint256 amount) external {
        ERC20Mock(dai).mint(address(this), amount);
    }

    function drainDai(uint256 amount) external {
        ERC20Mock(dai).burn(address(this), amount);
    }

    /// Mints USDC to the pocket directly (tests PsmUsdcShort; the pocket's allowance to the PSM is set through
    /// PocketMock.setAllowance)
    function fundPocket(uint256 amount) external {
        ERC20Mock(gem).mint(pocket, amount);
    }

    // ───── LitePSM interface ─────

    function sellGem(address usr, uint256 gemAmt) external returns (uint256 daiOutWad) {
        require(tin != HALTED, "PsmMock: sell halted");
        daiOutWad = gemAmt * to18ConversionFactor;
        if (tin != 0) daiOutWad = daiOutWad - (daiOutWad * tin) / 1e18;
        require(ERC20Mock(gem).transferFrom(msg.sender, pocket, gemAmt), "PsmMock: gem in");
        require(ERC20Mock(dai).transfer(usr, daiOutWad), "PsmMock: dai out");
    }

    function buyGem(address usr, uint256 gemAmt) external returns (uint256 daiInWad) {
        require(tout != HALTED, "PsmMock: buy halted");
        daiInWad = gemAmt * to18ConversionFactor;
        if (tout != 0) daiInWad = daiInWad + (daiInWad * tout) / 1e18;
        require(ERC20Mock(dai).transferFrom(msg.sender, address(this), daiInWad), "PsmMock: dai in");
        require(ERC20Mock(gem).transferFrom(pocket, usr, gemAmt), "PsmMock: gem out");
    }
}

/// The pocket is a separate address that, as in LitePSM, gives the PSM a standing allowance.
contract PocketMock {
    constructor(address gem, address psm) {
        ERC20Mock(gem).approve(psm, type(uint256).max);
    }

    /// Lets a test lower the allowance, for the "allowance too low" PsmUsdcShort test
    function setAllowance(address gem, address psm, uint256 v) external {
        ERC20Mock(gem).approve(psm, v);
    }
}
