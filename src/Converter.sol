// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IConverterPsm} from "./interfaces/IConverter.sol";
import {PayIn, Rail} from "./interfaces/UnrigTypes.sol";
import {PayoutLib} from "./lib/PayoutLib.sol";
import "./interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the token views and approve() Converter uses.
interface IERC20 {
    function decimals() external view returns (uint8);
    function balanceOf(address a) external view returns (uint256);
    function allowance(address o, address s) external view returns (uint256);
    function approve(address s, uint256 v) external returns (bool);
}

/// @dev Local minimal interface: the Lite PSM functions Converter uses.
interface ILitePSM {
    function gem() external view returns (address);
    function dai() external view returns (address);
    function pocket() external view returns (address);
    function to18ConversionFactor() external view returns (uint256);
    function tin() external view returns (uint256);
    function tout() external view returns (uint256);
    function sellGem(address usr, uint256 gemAmt) external returns (uint256 daiOutWad);
    function buyGem(address usr, uint256 gemAmt) external returns (uint256 daiInWad);
}

/// @dev Local minimal interface: WETH withdraw().
interface IWETH9 {
    function withdraw(uint256 wad) external;
}

/// @title Converter
/// @notice Converter, PSM version (production). Entry points: pull, payUsdc, payEth and receive.
/// @dev The queries (`quoteUsdcOut`, `usdcInStatus`, `usdcOutStatus`) share `_sellRail` / `_buyRail` / `_split`
/// with the execution paths. Reentrancy lock: `nonReentrant` is written as the leftmost modifier, uses
/// tload/tstore, and LOCK_SLOT is a hex literal.
/// @custom:security-contact security@unrig.io
contract Converter is IConverterPsm {
    uint256 internal constant HALTED = type(uint256).max; // LitePSM's halt value
    /// keccak256("unrig.lock.converter"), written as a literal because inline assembly accepts only
    /// direct number constants
    bytes32 internal constant LOCK_SLOT = 0x6a9cb8dfe9b57a7b6dd033a5646b25330f724aa0b63e3f7cc4a161543b0c755e;

    address internal immutable _USDC;
    address internal immutable _DAI;
    address internal immutable _WETH;
    address internal immutable _PSM;
    address internal immutable _POCKET;
    uint256 internal immutable _TO18;
    address internal immutable _MARKETS;
    address internal immutable _STAKING;

    modifier nonReentrant() {
        assembly ("memory-safe") {
            if tload(LOCK_SLOT) {
                mstore(0, 0xed3ba6a6) // Reentrant()
                revert(0x1c, 4)
            }
            tstore(LOCK_SLOT, 1)
        }
        _;
        assembly ("memory-safe") {
            tstore(LOCK_SLOT, 0)
        }
    }

    // ----- Constructor -----
    /// @dev Reads the PSM's gem(), dai(), to18ConversionFactor() and pocket(), and USDC's decimals(); approves the
    /// PSM for the full amount of both the stable asset and USDC (two Approval events, emitted by those tokens).
    /// Reverts, in this order: ZeroAddress if any argument is the zero address; PsmMismatch if the PSM's gem() is
    /// not usdc_ or its dai() is not dai_; DecimalsUnsupported if USDC's decimals() is 0 or above 18; PsmMismatch if
    /// the PSM's to18ConversionFactor() does not match USDC's decimals.
    /// @param usdc_ The USDC token (the PSM gem).
    /// @param dai_ The stable asset (the PSM's DAI side).
    /// @param weth_ The WETH token.
    /// @param psm_ The Maker PSM.
    /// @param markets_ This version's Markets contract.
    /// @param staking_ The contract that pays staking rewards.
    constructor(address usdc_, address dai_, address weth_, address psm_, address markets_, address staking_) {
        if (
            usdc_ == address(0) || dai_ == address(0) || weth_ == address(0) || psm_ == address(0)
                || markets_ == address(0) || staking_ == address(0)
        ) revert ZeroAddress();
        if (ILitePSM(psm_).gem() != usdc_ || ILitePSM(psm_).dai() != dai_) revert PsmMismatch();
        uint8 ud = IERC20(usdc_).decimals();
        if (ud == 0 || ud > 18) revert DecimalsUnsupported(ud);
        uint256 to18 = 10 ** (18 - ud);
        if (to18 != ILitePSM(psm_).to18ConversionFactor()) revert PsmMismatch();
        _TO18 = to18;
        _POCKET = ILitePSM(psm_).pocket();
        _USDC = usdc_;
        _DAI = dai_;
        _WETH = weth_;
        _PSM = psm_;
        _MARKETS = markets_;
        _STAKING = staking_;
        IERC20(dai_).approve(psm_, type(uint256).max);
        IERC20(usdc_).approve(psm_, type(uint256).max);
    }

    // ----- pull -----
    function pull(address payer, uint256 amount, PayIn payIn) external nonReentrant {
        if (msg.sender != _MARKETS) revert OnlyMarkets();
        if (payIn == PayIn.STABLE) {
            _sendFrom(_DAI, payer, _MARKETS, amount);
        } else if (payIn == PayIn.USDC) {
            uint256 tin = ILitePSM(_PSM).tin();
            uint256 psmDai = IERC20(_DAI).balanceOf(_PSM);
            uint8 rail = _sellRail(amount, tin, psmDai);
            if (rail != uint8(Rail.OK)) _revertSell(rail, amount, tin, psmDai);
            uint256 u = amount / _TO18;
            uint256 b0 = IERC20(_USDC).balanceOf(address(this));
            _sendFrom(_USDC, payer, address(this), u);
            ILitePSM(_PSM).sellGem(_MARKETS, u);
            if (IERC20(_USDC).balanceOf(address(this)) != b0) revert ConversionMismatch();
        } else {
            revert PayInNotAllowed();
        }
    }

    // ----- payUsdc -----
    /// @notice See IConverter.payUsdc (here `d` is `amount`).
    function payUsdc(address to, uint256 d) external nonReentrant returns (uint256 usdcOut, uint256 stableDust) {
        if (msg.sender != _MARKETS && msg.sender != _STAKING) revert OnlyHolder();
        uint256 d0 = IERC20(_DAI).balanceOf(address(this));
        if (d0 < d) revert NotHeld(d, d0);
        (uint256 g, uint256 dust) = _split(d);
        if (g > 0) {
            uint256 tout = ILitePSM(_PSM).tout();
            uint256 pb = IERC20(_USDC).balanceOf(_POCKET);
            uint256 pa = IERC20(_USDC).allowance(_POCKET, _PSM);
            uint8 rail = _buyRail(g, tout, pb, pa);
            if (rail != uint8(Rail.OK)) _revertBuy(rail, g, tout, pb, pa);
            uint256 u0 = IERC20(_USDC).balanceOf(to);
            ILitePSM(_PSM).buyGem(to, g);
            if (IERC20(_USDC).balanceOf(to) < u0 + g) revert ConversionMismatch();
        }
        if (dust > 0) PayoutLib.send(_DAI, to, dust);
        if (IERC20(_DAI).balanceOf(address(this)) != d0 - d) revert ConversionMismatch();
        emit UsdcPaid(to, d, g, dust);
        return (g, dust);
    }

    // ----- payEth -----
    /// @notice See IConverter.payEth (here `w` is `amount`).
    function payEth(address to, uint256 w) external nonReentrant {
        if (msg.sender != _MARKETS && msg.sender != _STAKING) revert OnlyHolder();
        if (to == _WETH || to == address(this)) revert InvalidEthRecipient(to);
        uint256 w0 = IERC20(_WETH).balanceOf(address(this));
        if (w0 < w) revert NotHeld(w, w0);
        uint256 e0 = address(this).balance;
        IWETH9(_WETH).withdraw(w);
        if (IERC20(_WETH).balanceOf(address(this)) != w0 - w || address(this).balance != e0 + w) {
            revert ConversionMismatch();
        }
        emit EthPaid(to, w);
        uint256 g0 = gasleft();
        bool ok;
        assembly ("memory-safe") {
            ok := call(gas(), to, w, 0, 0, 0, 0)
        }
        if (!ok) {
            if (gasleft() <= g0 / 64) revert EthRecipientOutOfGas(to);
            revert EthRejected(to);
        }
    }

    // ----- receive -----
    receive() external payable {
        if (msg.sender != _WETH) revert OnlyWeth();
    }

    // ----- Queries (never revert) -----

    function quoteUsdcOut(uint256 amount) external view returns (uint256 usdcOut, uint256 stableDust) {
        return _split(amount);
    }

    function usdcInStatus(address payer, uint256 amount) external view returns (uint8) {
        (bool ok1, uint256 tin) = _probe(_PSM, abi.encodeWithSelector(ILitePSM.tin.selector));
        (bool ok2, uint256 psmDai) = _probe(_DAI, abi.encodeWithSelector(IERC20.balanceOf.selector, _PSM));
        if (!ok1 || !ok2) return uint8(Rail.PROBE_UNAVAILABLE);
        uint8 r = _sellRail(amount, tin, psmDai);
        if (r != uint8(Rail.OK)) return r;
        uint256 u = amount / _TO18;
        (bool o, uint256 v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0x5c975abb))); // paused()
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.USDC_PAUSED);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), payer)); // isBlacklisted(address)
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.PAYER_FROZEN);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), address(this)));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.CONVERTER_FROZEN);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), _PSM));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.PSM_FROZEN);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), _POCKET));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.POCKET_FROZEN);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(IERC20.allowance.selector, payer, address(this)));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v < u) return uint8(Rail.ALLOWANCE_SHORT);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(IERC20.balanceOf.selector, payer));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v < u) return uint8(Rail.BALANCE_SHORT);
        return uint8(Rail.OK);
    }

    function usdcOutStatus(address to, uint256 amount) external view returns (uint8) {
        (uint256 g,) = _split(amount);
        if (g == 0) return uint8(Rail.OK);
        (bool ok1, uint256 tout) = _probe(_PSM, abi.encodeWithSelector(ILitePSM.tout.selector));
        (bool ok2, uint256 pb) = _probe(_USDC, abi.encodeWithSelector(IERC20.balanceOf.selector, _POCKET));
        (bool ok3, uint256 pa) = _probe(_USDC, abi.encodeWithSelector(IERC20.allowance.selector, _POCKET, _PSM));
        if (!ok1 || !ok2 || !ok3) return uint8(Rail.PROBE_UNAVAILABLE);
        uint8 r = _buyRail(g, tout, pb, pa);
        if (r != uint8(Rail.OK)) return r;
        (bool o, uint256 v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0x5c975abb)));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.USDC_PAUSED);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), to));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.RECIPIENT_FROZEN);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), _PSM));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.PSM_FROZEN);
        (o, v) = _probe(_USDC, abi.encodeWithSelector(bytes4(0xfe575a87), _POCKET));
        if (!o) return uint8(Rail.PROBE_UNAVAILABLE);
        if (v != 0) return uint8(Rail.POCKET_FROZEN);
        return uint8(Rail.OK);
    }

    // ----- Checks shared by execution and queries -----

    function _split(uint256 d) internal view returns (uint256 g, uint256 dust) {
        unchecked {
            g = d / _TO18;
            dust = d - g * _TO18;
        }
    }

    function _sellRail(uint256 amount, uint256 tin, uint256 psmDai) internal view returns (uint8) {
        if (amount % _TO18 != 0) return uint8(Rail.NOT_WHOLE_UNITS);
        if (tin == HALTED) return uint8(Rail.PSM_SELL_HALTED);
        if (tin != 0) return uint8(Rail.PSM_SELL_FEE);
        if (psmDai < amount) return uint8(Rail.PSM_DAI_SHORT);
        return uint8(Rail.OK);
    }

    function _buyRail(uint256 g, uint256 tout, uint256 pb, uint256 pa) internal pure returns (uint8) {
        if (tout == HALTED) return uint8(Rail.PSM_BUY_HALTED);
        if (tout != 0) return uint8(Rail.PSM_BUY_FEE);
        if (pb < g) return uint8(Rail.PSM_USDC_SHORT);
        if (pa < g) return uint8(Rail.PSM_USDC_SHORT);
        return uint8(Rail.OK);
    }

    function _revertSell(uint8 rail, uint256 amount, uint256 tin, uint256 psmDai) internal pure {
        if (rail == uint8(Rail.NOT_WHOLE_UNITS)) revert NotWholeUsdcUnits(amount);
        if (rail == uint8(Rail.PSM_SELL_HALTED)) revert PsmSellHalted();
        if (rail == uint8(Rail.PSM_SELL_FEE)) revert PsmSellFee(tin);
        revert PsmDaiShort(amount, psmDai);
    }

    function _revertBuy(uint8 rail, uint256 g, uint256 tout, uint256 pb, uint256 pa) internal pure {
        if (rail == uint8(Rail.PSM_BUY_HALTED)) revert PsmBuyHalted();
        if (rail == uint8(Rail.PSM_BUY_FEE)) revert PsmBuyFee(tout);
        revert PsmUsdcShort(g, pb < g ? pb : pa);
    }

    /// @dev transferFrom with the same success check as PayoutLib.send
    function _sendFrom(address token, address from, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0x23b872dd, from, to, amount));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        if (ret.length != 0 && !(ret.length == 32 && abi.decode(ret, (bool)))) revert TokenTransferFailed(token);
    }

    function _probe(address t, bytes memory cd) internal view returns (bool ok, uint256 v) {
        (bool s, bytes memory ret) = t.staticcall(cd);
        if (!s || ret.length != 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    // ----- Constructor-parameter getters -----
    function MARKETS() external view returns (address) {
        return _MARKETS;
    }

    function STAKING() external view returns (address) {
        return _STAKING;
    }

    /// @inheritdoc IConverterPsm
    function USDC() external view returns (address) {
        return _USDC;
    }

    /// @inheritdoc IConverterPsm
    function DAI() external view returns (address) {
        return _DAI;
    }

    /// @inheritdoc IConverterPsm
    function WETH() external view returns (address) {
        return _WETH;
    }

    /// @inheritdoc IConverterPsm
    function PSM() external view returns (address) {
        return _PSM;
    }

    /// @inheritdoc IConverterPsm
    function POCKET() external view returns (address) {
        return _POCKET;
    }

    /// @inheritdoc IConverterPsm
    function TO18() external view returns (uint256) {
        return _TO18;
    }
}
