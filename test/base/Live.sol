// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixture} from "./Fixture.sol";
import {Vm, VM_ADDRESS} from "./Vm.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {EcosystemFund} from "../../src/EcosystemFund.sol";
import {Admin} from "../../src/Admin.sol";
import {PriceOracle} from "../../src/PriceOracle.sol";
import {Converter} from "../../src/Converter.sol";
import {Markets} from "../../src/Markets.sol";
import {MarketFactory} from "../../src/MarketFactory.sol";
import {Settlement} from "../../src/Settlement.sol";
import {Outcome} from "../../src/Outcome.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {Staking} from "../../src/Staking.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {PayIn, MarketMeta} from "../../src/interfaces/UnrigTypes.sol";

/// A fully real chain: all 13 contracts are real, no stubs.
///
/// The full "buy → exit → wrap-up → settle → claim → pay out" path cannot run anywhere else:
/// in `Settlement.t.sol` Markets is a stub (the math is right but no money is actually paid out),
/// in `MarketsGas.t.sol` Oracle / Outcome / Staking are stubs,
/// and `ZeroWinnerStakeShare.t.sol` hard-codes `CLAIMS` as `0xC1A1`.
/// This base merges those three setUps into one, so each test only has to write its assertions.
///
/// Address cycle: the 13 contracts reference each other by fixed addresses, so they are deployed in the order
/// below with every address predicted up front. Only the `Markets` constructor makes external calls (it reads
/// `Token.earlyRewards()` and the `decimals` of three tokens), so it only has to come after Token.
abstract contract Live is Fixture {
    Vm internal constant vmL = Vm(VM_ADDRESS);

    Token public unrig;
    PriceOracle public oracle;
    Admin public admin;
    Staking public staking;
    SovereignVoting public voting;
    Outcome public outcome;
    UmaAdapter public uma;
    Converter public conv;
    Settlement public settlement;
    Markets public markets;
    MarketFactory public factory;
    EarlyRewards public earlyR; // Markets calls allocate on settlement and credit on claim
    EcosystemFund public ecoFund; // the Token constructor mints 2.5B to it

    address public constant OWNER = address(0x0A11);
    address public constant TREASURY = address(0x7A5E);
    address public constant TEAM = address(0x7EA1);
    address public constant FUND0 = address(0xEA41); // receives no premint
    address public constant FUND_OPERATOR = address(0xEC0F); // Ecosystem Fund operator

    uint256 public constant SCALE = 1;
    uint256 public constant DELTA = 1 days;
    uint256 public constant M = 30;
    uint32 public constant TWAP_WINDOW = 1800;
    uint256 public constant MAX_STALENESS = 3600;
    uint64 public constant LIVENESS = 7200;
    bytes32 public constant IDENTIFIER = "ASSERT_TRUTH";

    uint256 public U0;

    /// The 13 predicted addresses (order as in `deployLive`; indices 11 and 12 are EarlyRewards and EcosystemFund,
    /// at the end)
    address[13] internal pre;

    /// Deploys the full set. The caller first `vm.warp`s to the desired start time, then calls this.
    function deployLive() internal {
        deployFixture();
        U0 = (block.timestamp / DELTA) * DELTA - 200 * DELTA;

        // All addresses are computed at once into storage: as 13 local variables they would hit the legacy
        // backend's stack limit
        uint64 n = nonceHint();
        for (uint256 i = 0; i < 13; ++i) {
            pre[i] = computeCreateAddress(address(this), n + uint64(i));
        }

        // 0 Token: the genesis minter is this version's Markets
        // constructor is (owner, ecosystemFund, earlyRewards, genesisMinter)
        unrig = new Token(OWNER, pre[12], pre[11], pre[9]);
        // 1 Price oracle: real, not a stub
        oracle = new PriceOracle(address(feed), address(pool), address(weth), TWAP_WINDOW, MAX_STALENESS);
        // 2 Admin
        admin = new Admin(OWNER, TREASURY, TEAM, pre[6]);
        // 3 Staking: the dividend assets are the markets' two settlement assets
        staking = new Staking(
            StakingCfg({
                voting: pre[4],
                token: pre[0],
                asset0: address(stable),
                asset1: address(weth),
                converter: pre[7],
                ledger: address(0),
                staking: address(0),
                u0: U0,
                minterIndex: 0
            })
        );
        // 4 Community Sovereign Voting
        voting = new SovereignVoting(pre[3], pre[5], U0);
        // 5 Outcome determination
        outcome = new Outcome(pre[9], pre[2], pre[4]);
        // 6 UMA adapter
        uma = new UmaAdapter(address(oo), address(weth), pre[5], pre[9], IDENTIFIER, LIVENESS);
        // 7 Funds in and out
        conv = new Converter(address(usdc), address(stable), address(weth), address(psm), pre[9], pre[3]);
        // 8 Settlement and claims (one-click claim lives in Settlement, so it is Markets' CLAIMS below)
        settlement = new Settlement(pre[9], pre[5], pre[2], pre[7]);
        // 9 Markets
        markets = new Markets(
            pre[2],
            pre[10],
            pre[8],
            pre[8],
            pre[5],
            pre[0],
            pre[1],
            pre[3],
            pre[7],
            address(stable),
            address(weth),
            true
        );
        // 10 Factory
        factory = new MarketFactory(pre[9], pre[2], pre[0]);
        // 11 Early Rewards
        earlyR = new EarlyRewards(pre[0]);
        // 12 Ecosystem Fund: stakes into this version's Staking and votes in this version's SovereignVoting
        ecoFund = new EcosystemFund(pre[0], FUND_OPERATOR, pre[3], pre[4]);

        _checkAddrs();

        // Price feeds set to "just updated, complete"
        feed.setRound(1, 3000e8, block.timestamp, block.timestamp, 1);
        pool.increaseObservationCardinalityNext(1000);
        oo.setMinimumBond(address(weth), MIN_BOND);

        // Admin is deployed with new markets stopped; in the real deployment the owner multisig lifts the stop once
        // every check passes. The fixture lifts it here so tests can create markets directly. "Stopped after
        // deployment" is checked by AdminStoppedAtDeploy.t.sol.
        vmL.prank(OWNER);
        admin.setNewMarketsStopped(false);
    }

    function _checkAddrs() private view {
        require(address(unrig) == pre[0], "Live: token");
        require(address(oracle) == pre[1], "Live: oracle");
        require(address(admin) == pre[2], "Live: admin");
        require(address(staking) == pre[3], "Live: staking");
        require(address(voting) == pre[4], "Live: voting");
        require(address(outcome) == pre[5], "Live: outcome");
        require(address(uma) == pre[6], "Live: uma");
        require(address(conv) == pre[7], "Live: conv");
        require(address(settlement) == pre[8], "Live: settlement");
        require(address(markets) == pre[9], "Live: markets");
        require(address(factory) == pre[10], "Live: factory");
        require(address(earlyR) == pre[11], "Live: earlyRewards");
        require(address(ecoFund) == pre[12], "Live: ecosystemFund");
    }

    /// Funds an address with both settlement assets, USDC and native ETH, and approves Converter
    function fund(address who) internal {
        stable.mint(who, 10_000_000e18);
        usdc.mint(who, 10_000_000e6);
        vmL.deal(who, 10_000 ether);
        vmL.startPrank(who);
        stable.approve(address(conv), type(uint256).max);
        usdc.approve(address(conv), type(uint256).max);
        vmL.stopPrank();
    }

    /// Creates a market through the real factory (the text is stored in CREATEd chunks; the UMA assertion text
    /// needs it)
    function createMarket(address creator, uint8 assetIdx, uint40 startTime, uint40 endTime, uint8 n)
        internal
        returns (uint256 mid)
    {
        string[] memory labels = new string[](n);
        for (uint256 i = 0; i < n; ++i) {
            labels[i] = string.concat("Option ", _d(i));
        }
        vmL.prank(creator);
        mid = factory.createMarket(
            assetIdx,
            startTime,
            endTime,
            "Live market title",
            "Live market description",
            labels,
            PayIn.STABLE,
            MarketMeta(bytes2(0), 0, 0, new bytes2[](0), new string[](0), "")
        );
    }

    function _d(uint256 v) private pure returns (string memory) {
        if (v == 0) return "0";
        bytes memory b = new bytes(3);
        uint256 len;
        while (v != 0) {
            b[len++] = bytes1(uint8(48 + (v % 10)));
            v /= 10;
        }
        bytes memory out = new bytes(len);
        for (uint256 i = 0; i < len; ++i) {
            out[i] = b[len - 1 - i];
        }
        return string(out);
    }
}
