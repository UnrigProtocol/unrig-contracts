// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {Token} from "../../src/Token.sol";
import {EcosystemFund} from "../../src/EcosystemFund.sol";
import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {FundStakingStub, FundVotingStub} from "../unit/EcosystemFund.t.sol";

/// Gas measurement of EcosystemFund.sweep: sweeping a dividend asset, and sweeping $UNRIG surplus.
/// Each test measures one external call (`gasleft()` before and after) and logs `[gas] name used=…`;
/// no assertions beyond setup.
contract FundSweepGasTest is TestBase {
    Token t;
    EcosystemFund f;
    ERC20Mock div;
    address constant OP = address(0x0BE7);
    address constant OUT = address(0x0077);

    function setUp() public {
        vm.warp(1_700_000_000);
        div = new ERC20Mock("DAI", "DAI", 18);
        uint256 n = vm.getNonce(address(this));
        address predTok = _create(address(this), n + 1);
        address predFund = _create(address(this), n + 3);
        FundStakingStub stk = new FundStakingStub(Token(predTok), div);
        t = new Token(address(this), predFund, address(0xEA71), address(0x6E00));
        FundVotingStub vot = new FundVotingStub();
        f = new EcosystemFund(address(t), OP, address(stk), address(vot));
        require(address(f) == predFund, "predicted fund");
        div.mint(address(f), 10e18);
        vm.prank(OP);
        f.withdraw(OUT, 10e18);
    }

    function _create(address d, uint256 n) internal pure returns (address) {
        bytes memory rlp;
        if (n <= 0x7f) rlp = abi.encodePacked(bytes1(0xd6), bytes1(0x94), d, uint8(n));
        else rlp = abi.encodePacked(bytes1(0xd7), bytes1(0x94), d, bytes1(0x81), uint8(n));
        return address(uint160(uint256(keccak256(rlp))));
    }

    function _g(string memory name, uint256 used) internal pure {
        log(string.concat("[gas] ", name, " used=", _u(used)));
    }

    function test_gas_sweep_dividend_asset() public {
        vm.prank(OP);
        uint256 g = gasleft();
        f.sweep(address(div), OUT, 3e18);
        _g("sweep dividend asset", g - gasleft());
    }

    function test_gas_sweep_unrig_surplus() public {
        vm.prank(OUT);
        t.transfer(address(f), 4e18);
        vm.prank(OP);
        uint256 g = gasleft();
        f.sweep(address(t), OUT, 4e18);
        _g("sweep UNRIG surplus", g - gasleft());
    }
}
