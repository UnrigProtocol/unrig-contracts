// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {PayIn, PayOut} from "../interfaces/UnrigTypes.sol";
import {IConverter} from "../interfaces/IConverter.sol";
import {
    PayInNotAllowed,
    UnexpectedEth,
    EthAmountMismatch,
    DepositShort,
    TokenTransferFailed
} from "../interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: the external WETH9 deposit() and withdraw(); declared here because it is not a
/// type of this system.
interface IWETH9 {
    function deposit() external payable;
    function withdraw(uint256 wad) external;
}

/// @dev Local minimal interface: ERC-20 balanceOf only; transfers go through send (a low-level call), so no transfer
/// declaration is needed.
interface IERC20 {
    function balanceOf(address account) external view returns (uint256);
}

/// @title PayoutLib
/// @notice Payment helpers: collect (funds into Markets), pay (a payout in the stable leg, then the ETH leg) and
/// send (a checked token transfer).
/// @dev Internal library: its internal functions are inlined into each calling contract (Markets, the staking
/// contract that pays dividends, the Converters). It stores nothing and uses the addresses passed by the caller;
/// no delegatecall. It has no lock of its own: it runs inside the caller's entry point, under the caller's lock,
/// after the caller's checks. Errors are declared only in UnrigErrors.sol and referenced here.
library PayoutLib {
    /// @dev Collects funds into Markets only. ethClass: whether the collected asset is ETHLIKE;
    /// ethIn: native ETH sent with this call (buyIn passes msg.value, registerMarket / depositBond pass 0).
    function collect(
        address conv,
        address stable,
        address ethlike,
        bool nativeWrap,
        address payer,
        uint256 amount,
        PayIn payIn,
        bool ethClass,
        uint256 ethIn
    ) internal {
        uint256 b0;
        uint256 b1;
        if (!ethClass) {
            // Stablecoin: buy-ins in stablecoin markets, market creation (150), bonds (100)
            if (payIn == PayIn.ETH) revert PayInNotAllowed();
            if (ethIn != 0) revert UnexpectedEth();
            b0 = IERC20(stable).balanceOf(address(this));
            IConverter(conv).pull(payer, amount, payIn); // rail errors bubble up unchanged
            b1 = IERC20(stable).balanceOf(address(this));
            if (b1 < b0 + amount) revert DepositShort(b1 >= b0 ? b1 - b0 : 0, amount);
        } else if (nativeWrap) {
            // Production ETH markets: pay native ETH, wrapped into WETH
            if (payIn != PayIn.ETH) revert PayInNotAllowed();
            if (ethIn != amount) revert EthAmountMismatch(ethIn, amount);
            b0 = IERC20(ethlike).balanceOf(address(this));
            IWETH9(ethlike).deposit{value: amount}();
            b1 = IERC20(ethlike).balanceOf(address(this));
            if (b1 < b0 + amount) revert DepositShort(b1 >= b0 ? b1 - b0 : 0, amount);
        } else {
            // Beta ETH markets: pull mockETH through the pass-through Converter; reverts if native ETH is sent
            if (payIn != PayIn.ETH) revert PayInNotAllowed();
            if (ethIn != 0) revert UnexpectedEth();
            b0 = IERC20(ethlike).balanceOf(address(this));
            IConverter(conv).pull(payer, amount, PayIn.ETH);
            b1 = IERC20(ethlike).balanceOf(address(this));
            if (b1 < b0 + amount) revert DepositShort(b1 >= b0 ? b1 - b0 : 0, amount);
        }
    }

    /// @dev Used by Markets and by the contract that pays staking dividends (StakeLedger in the split layout).
    /// Stablecoin leg first, ETH leg second; to is always the beneficiary. A direct payment is a single
    /// transfer with no extra checks.
    function pay(
        address conv,
        address asset0,
        address asset1,
        address to,
        uint256 amt0,
        uint256 amt1,
        PayOut memory out
    ) internal returns (uint256 usdcOut, uint256 stableDust) {
        if (amt0 != 0) {
            if (out.convertStable) {
                send(asset0, conv, amt0);
                // no call between this and the previous line
                (usdcOut, stableDust) = IConverter(conv).payUsdc(to, amt0);
            } else {
                send(asset0, to, amt0);
            }
        }
        if (amt1 != 0) {
            // the ETH leg always comes after the stablecoin leg
            if (out.convertEth) {
                send(asset1, conv, amt1);
                IConverter(conv).payEth(to, amt1); // production: the last external call of the whole operation
            } else {
                send(asset1, to, amt1);
            }
        }
    }

    /// @dev ERC-20 transfer(to, amount) by low-level call. If the call reverts, the token's revert data bubbles up
    /// unchanged. Success requires empty return data or exactly 32 bytes that decode to true; other return data
    /// reverts. There is no check that `token` has code: a call to an address without code counts as success.
    /// Converter has its own copy of this check; EcosystemFund uses this one; StakingPersonal calls
    /// the staked token's transfer / transferFrom directly.
    function send(address token, address to, uint256 amount) internal {
        (bool ok, bytes memory ret) = token.call(abi.encodeWithSelector(0xa9059cbb, to, amount));
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        if (ret.length != 0 && !(ret.length == 32 && abi.decode(ret, (bool)))) {
            revert TokenTransferFailed(token);
        }
    }
}
