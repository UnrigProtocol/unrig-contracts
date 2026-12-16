// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Test-only ERC-20: settable decimals, plus a few switches to actually exercise the failure branches of
/// PayoutLib and Converter (returns false, returns nothing, frozen addresses, transfer reverts).
/// Not the implementation of any deployed token; not part of src/.
contract ERC20Mock {
    string public name;
    string public symbol;
    uint8 public decimals;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ───── Test switches ─────
    /// true: transfer / transferFrom succeed but return false (tests PayoutLib.send's TokenTransferFailed)
    bool public returnsFalse;
    /// true: transfer / transferFrom return no bytes at all (USDT-style)
    bool public returnsNothing;
    /// true: transfer / transferFrom revert with a custom reason (tests that the token's own reason bubbles up as is)
    bool public reverting;
    /// USDC-style: any transfer to or from a frozen address fails
    mapping(address => bool) public frozen;
    /// true: the whole token is paused (Circle-style)
    bool public paused;
    /// Amount withheld from every transfer (tests collect's DepositShort: the Converter transfers less)
    uint256 public shortfall;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory n, string memory s, uint8 d) {
        name = n;
        symbol = s;
        decimals = d;
    }

    // ───── Switch setters (callable from any test) ─────
    function setDecimals(uint8 d) external {
        decimals = d;
    }

    function setReturnsFalse(bool v) external {
        returnsFalse = v;
    }

    function setReturnsNothing(bool v) external {
        returnsNothing = v;
    }

    function setReverting(bool v) external {
        reverting = v;
    }

    function setFrozen(address a, bool v) external {
        frozen[a] = v;
    }

    function setPaused(bool v) external {
        paused = v;
    }

    function setShortfall(uint256 v) external {
        shortfall = v;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function burn(address from, uint256 amount) external {
        balanceOf[from] -= amount;
        totalSupply -= amount;
        emit Transfer(from, address(0), amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return _ret();
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) allowance[from][msg.sender] = a - amount;
        _move(from, to, amount);
        return _ret();
    }

    function _move(address from, address to, uint256 amount) internal {
        require(!reverting, "ERC20Mock: forced revert");
        require(!paused, "ERC20Mock: paused");
        require(!frozen[from] && !frozen[to], "ERC20Mock: frozen");
        uint256 give = amount - shortfall;
        balanceOf[from] -= amount;
        balanceOf[to] += give;
        if (shortfall != 0) totalSupply -= shortfall;
        emit Transfer(from, to, give);
    }

    /// Freeze query under Circle USDC's name (the Converter's three queries probe `isBlacklisted(address)`)
    function isBlacklisted(address a) external view returns (bool) {
        return frozen[a];
    }

    /// Return value modes: normal true / false / nothing at all
    function _ret() internal view returns (bool) {
        if (returnsNothing) {
            assembly {
                return(0, 0)
            }
        }
        return !returnsFalse;
    }
}
