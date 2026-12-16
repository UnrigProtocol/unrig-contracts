// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Callee stubs for the Markets gas measurements. Only the functions Markets actually calls (see the external calls
// in src/Markets.sol: IAdmin.treasury/team/promoterId/promoterAt, IPriceOracle.ethUsdValue,
// IStakeLedger.inject, IOutcomeResolution.resolution).
// Token and Converter are real contracts, not stubs: on the buy path their cold slots and transfers are most
// of the gas.

contract MAdminStub {
    address public treasury = address(0x7A5E);
    address public team = address(0x7EA1);

    mapping(address => uint32) internal _pid;
    mapping(uint32 => address) internal _at;
    uint32 public promoterCount;

    /// Registers a promoter and returns its ID (starting at 1; 0 = no promoter)
    function addPromoter(address a) external returns (uint32 id) {
        id = ++promoterCount;
        _pid[a] = id;
        _at[id] = a;
    }

    function promoterId(address a) external view returns (uint32) {
        return _pid[a];
    }

    function promoterAt(uint32 id) external view returns (address) {
        return _at[id];
    }
}

/// Price source for ETH markets; fixed at 3,000 USD/ETH, the same number as Fixture's Chainlink mock
contract MOracleStub {
    uint256 public price = 3000e18;

    function setPrice(uint256 p) external {
        price = p;
    }

    function ethUsdValue(uint256 amount) external view returns (uint256) {
        return (amount * price) / 1e18;
    }
}

/// Staking pool injection (only called at settlement; never on the buy / exit paths)
contract MLedgerStub {
    mapping(address => uint256) public credited;

    function inject(address asset) external returns (uint256) {
        credited[asset] += 1;
        return 0;
    }
}

/// The single cold resolution call in Markets.marketView
contract MOutcomeStub {
    struct R {
        uint8 status;
        uint8 result;
        uint8 source;
        uint40 lockAt;
    }

    mapping(uint256 => R) internal _r;

    function set(uint256 mid, uint8 status, uint8 result, uint8 source, uint40 lockAt) external {
        _r[mid] = R(status, result, source, lockAt);
    }

    function resolution(uint256 mid) external view returns (uint8, uint8, uint8, uint40) {
        R memory r = _r[mid];
        return (r.status, r.result, r.source, r.lockAt);
    }
}
