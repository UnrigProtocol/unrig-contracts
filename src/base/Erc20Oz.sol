// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

// The six OpenZeppelin 5.x ERC-20 errors are declared at file level: they are library-native
// errors and are not in UnrigErrors.sol.

// ----- OpenZeppelin 5.x ERC20 errors -----
error ERC20InsufficientBalance(address sender, uint256 balance, uint256 needed);
error ERC20InvalidSender(address sender);
error ERC20InvalidReceiver(address receiver);
error ERC20InsufficientAllowance(address spender, uint256 allowance, uint256 needed);
error ERC20InvalidApprover(address approver);
error ERC20InvalidSpender(address spender);

import {IUnrigToken} from "../interfaces/IUnrigToken.sol";

/// @title Erc20Oz
/// @notice ERC-20 half of the production Token (Token = this ERC-20 + the mint ledger module).
/// @dev Uses the errors and events of OpenZeppelin Contracts 5.x `ERC20`; unlike OpenZeppelin 5.x, `transferFrom`
/// also emits `Approval` when it spends an allowance. No permit, burn, pause, blacklist or transfer hooks, and no
/// virtual hooks.
///
/// The interface is inherited for the `Transfer` / `Approval` event declarations (they live in
/// `IUnrigToken`). An abstract contract need not implement every interface function: the ledger
/// half comes from `UnrigMintLedger`. Both halves inherit the interface and the derived contract
/// satisfies it as a whole.
abstract contract Erc20Oz is IUnrigToken {
    string private constant _NAME = "UNRIG";
    string private constant _SYMBOL = "UNRIG";

    // ----- ERC-20 storage -----
    mapping(address => uint256) internal _balances;
    mapping(address => mapping(address => uint256)) internal _allowances;
    uint256 internal _totalSupply;

    // --------------------- ERC-20 ---------------------

    /// @inheritdoc IUnrigToken
    function name() external pure returns (string memory) {
        return _NAME;
    }

    /// @inheritdoc IUnrigToken
    function symbol() external pure returns (string memory) {
        return _SYMBOL;
    }

    /// @inheritdoc IUnrigToken
    function decimals() external pure returns (uint8) {
        return 18;
    }

    /// @inheritdoc IUnrigToken
    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    /// @inheritdoc IUnrigToken
    function balanceOf(address a) external view returns (uint256) {
        return _balances[a];
    }

    /// @inheritdoc IUnrigToken
    function allowance(address owner_, address spender) external view returns (uint256) {
        return _allowances[owner_][spender];
    }

    /// @inheritdoc IUnrigToken
    function transfer(address to, uint256 value) external returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    /// @inheritdoc IUnrigToken
    function approve(address spender, uint256 value) external returns (bool) {
        if (spender == address(0)) revert ERC20InvalidSpender(address(0));
        _allowances[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    /// @inheritdoc IUnrigToken
    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 cur = _allowances[from][msg.sender];
        if (cur != type(uint256).max) {
            if (cur < value) revert ERC20InsufficientAllowance(msg.sender, cur, value);
            unchecked {
                _allowances[from][msg.sender] = cur - value;
            }
            emit Approval(from, msg.sender, cur - value);
        }
        _transfer(from, to, value);
        return true;
    }

    function _transfer(address from, address to, uint256 value) internal {
        if (from == address(0)) revert ERC20InvalidSender(address(0));
        if (to == address(0)) revert ERC20InvalidReceiver(address(0));
        uint256 b = _balances[from];
        if (b < value) revert ERC20InsufficientBalance(from, b, value);
        unchecked {
            _balances[from] = b - value;
            _balances[to] += value;
        }
        emit Transfer(from, to, value);
    }

    function _mint(address to, uint256 value) internal {
        if (to == address(0)) revert ERC20InvalidReceiver(address(0));
        unchecked {
            _totalSupply += value;
            _balances[to] += value;
        }
        emit Transfer(address(0), to, value);
    }
}
