// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Minimal mock of WETH9: deposit / withdraw / the standard ERC-20 functions.
/// Used by PayoutLib.collect's nativeWrap branch and by Converter.payEth's unwrap leg. Test use only.
contract WETH9Mock {
    string public constant name = "Wrapped Ether (mock)";
    string public constant symbol = "WETH";
    uint8 public constant decimals = 18;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    /// Nonzero: deposit credits this much less than msg.value (tests PayoutLib.collect's DepositShort branch)
    uint256 public depositShortfall;

    event Approval(address indexed src, address indexed guy, uint256 wad);
    event Transfer(address indexed src, address indexed dst, uint256 wad);
    event Deposit(address indexed dst, uint256 wad);
    event Withdrawal(address indexed src, uint256 wad);

    receive() external payable {
        deposit();
    }

    function setDepositShortfall(uint256 v) external {
        depositShortfall = v;
    }

    function deposit() public payable {
        balanceOf[msg.sender] += msg.value - depositShortfall;
        emit Deposit(msg.sender, msg.value);
    }

    function withdraw(uint256 wad) external {
        balanceOf[msg.sender] -= wad;
        (bool ok,) = msg.sender.call{value: wad}("");
        require(ok, "WETH9Mock: eth send failed");
        emit Withdrawal(msg.sender, wad);
    }

    function totalSupply() external view returns (uint256) {
        return address(this).balance;
    }

    function approve(address guy, uint256 wad) external returns (bool) {
        allowance[msg.sender][guy] = wad;
        emit Approval(msg.sender, guy, wad);
        return true;
    }

    function transfer(address dst, uint256 wad) external returns (bool) {
        return transferFrom(msg.sender, dst, wad);
    }

    function transferFrom(address src, address dst, uint256 wad) public returns (bool) {
        if (src != msg.sender && allowance[src][msg.sender] != type(uint256).max) {
            allowance[src][msg.sender] -= wad;
        }
        balanceOf[src] -= wad;
        balanceOf[dst] += wad;
        emit Transfer(src, dst, wad);
        return true;
    }
}
