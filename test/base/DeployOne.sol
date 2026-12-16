// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixture} from "./Fixture.sol";
import {Vm, VM_ADDRESS} from "./Vm.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {EcosystemFund} from "../../src/EcosystemFund.sol";
import {PriceOracle} from "../../src/PriceOracle.sol";
import {Admin} from "../../src/Admin.sol";
import {Converter} from "../../src/Converter.sol";
import {Markets} from "../../src/Markets.sol";
import {MarketFactory} from "../../src/MarketFactory.sol";
import {Settlement} from "../../src/Settlement.sol";
import {Outcome} from "../../src/Outcome.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Staking} from "../../src/Staking.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {Lens} from "../../src/Lens.sol";
import {DeployVerifier, Cfg, Manifest} from "./DeployCheck.sol";
import {Deployer} from "./BatchDeployer.sol";

/// Deploys a whole batch following the nonce table and stops right after deployment.
///
/// Three differences from `Live.sol`, all of which matter:
///
/// 1. The order follows the deployment nonce table, not `Live`'s order.
///    `Live` is Token/Oracle/Admin/Staking/SovereignVoting/Outcome/Uma/Converter/Settlement/Markets/Factory;
///    here it is Token/Oracle/Admin/Converter/Markets/Factory/Settlement/Outcome/Uma/SovereignVoting/Staking.
///    The requirement "a constructor only reads contracts that are already deployed" can only be verified by
///    actually running this order. That `Live`'s order works does not imply that this one does: the two are
///    equivalent only in who reads whom, and external calls during construction depend on when each contract is
///    deployed.
/// 2. No markets are created and nothing is bought. "Just deployed" assertions such as `marketCount() == 0`
///    are already broken by `Live`'s setUp.
///    The fixture flips no switch: new markets are stopped from Admin's constructor on, as the deployment order
///    requires (checked in `deployBatch`).
/// 3. The configuration is the mainnet column, not `Live`'s test values:
///    `U0 = 0` (the deployment checks want `ORIGIN() == 0`; `Live` uses `now − 200·Δ`),
///    `MAX_STALENESS = 7200` (`Live` uses 3600), `IDENTIFIER = "ASSERT_TRUTH2"` (`Live` lacks the 2).
///
/// Nonce mapping: the table assumes an EOA deployer (nonce starts at 0). Here the deployer is a contract, and per
/// EIP-161 a contract's nonce is 1 at creation, so table entry `n` is `n + 1` here; order and relative positions
/// are the same. Lens is not split, so there is a single `Lens`, right after Staking.
abstract contract DeployOne is Fixture {
    Vm internal constant vmD = Vm(VM_ADDRESS);

    // ───── Configuration inputs (the mainnet column) ─────
    address public constant TOKEN_OWNER = address(0x70C0); // Token multisig
    address public constant ADMIN_OWNER = address(0x0AD1); // Admin multisig
    address public constant TREASURY = address(0x7A5E);
    address public constant TEAM = address(0x7EA1);
    address public constant FUND0 = address(0xEA41); // unused by the deployment; non-zero arg for the fake-Token tests
    address public constant FUND_OPERATOR = address(0xEC0F); // Ecosystem Fund operator (a separate multisig)

    uint256 public constant CFG_U0 = 0;
    uint32 public constant CFG_TWAP_WINDOW = 1800;
    uint256 public constant CFG_MAX_STALENESS = 7200;
    uint64 public constant CFG_LIVENESS = 7200;
    bytes32 public constant CFG_IDENTIFIER = "ASSERT_TRUTH2";
    bool public constant CFG_NATIVE_WRAP = true;
    uint32 public constant CFG_MINTER_INDEX = 0;

    Deployer public deployer;
    DeployVerifier public ver;

    /// Timestamps of the blocks holding the Token deployment and the fund deployment (DeployCheck checks each)
    uint256 public tokenDeployTs;
    uint256 public fundDeployTs;

    Token public unrig; // nonce 0
    PriceOracle public oracle; // 1
    Admin public admin; // 2
    Converter public conv; // 3
    Markets public markets; // 4
    MarketFactory public factory; // 5
    Settlement public settlement; // 6
    Outcome public outcome; // 7
    UmaAdapter public uma; // 8
    SovereignVoting public voting; // 9
    Staking public staking; // 10
    Lens public lens; // 11 (the only Lens when not split)
    EarlyRewards public earlyRewards; // 12
    EcosystemFund public ecoFund; // 13

    /// The 14 addresses predicted from the nonces; index = nonce in the table
    address[14] internal pre;

    function deployBatch() internal {
        deployFixture();

        ver = new DeployVerifier();
        deployer = new Deployer();
        for (uint256 i = 0; i < 14; ++i) {
            // A contract deployer's first CREATE uses nonce 1 (EIP-161)
            pre[i] = computeCreateAddress(address(deployer), uint64(i + 1));
        }

        tokenDeployTs = block.timestamp;
        unrig =
            Token(_dep(abi.encodePacked(type(Token).creationCode, abi.encode(TOKEN_OWNER, pre[13], pre[12], pre[4]))));
        oracle = PriceOracle(
            _dep(
                abi.encodePacked(
                    type(PriceOracle).creationCode,
                    abi.encode(address(feed), address(pool), address(weth), CFG_TWAP_WINDOW, CFG_MAX_STALENESS)
                )
            )
        );
        admin = Admin(_dep(abi.encodePacked(type(Admin).creationCode, abi.encode(ADMIN_OWNER, TREASURY, TEAM, pre[8]))));
        // ===== Deployment order =====
        // Admin is constructed with new markets stopped: even once the factory is deployed nobody can create a
        // market, so the window in which anyone could create one is never open. No "stop new markets" transaction
        // is sent mid-deployment, so none can consume a deployer nonce.
        // Once all checks pass, the Admin owner multisig lifts the stop (`test_release_after_checks_are_green`
        // in Deploy.t.sol); the multisig must not be the deployer.
        require(admin.newMarketsStopped(), "Admin starts with new markets stopped");
        require(ADMIN_OWNER != address(deployer), "owner multisig must not be the deployer");
        conv = Converter(
            payable(_dep(
                    abi.encodePacked(
                        type(Converter).creationCode,
                        abi.encode(address(usdc), address(stable), address(weth), address(psm), pre[4], pre[10])
                    )
                ))
        );
        markets = Markets(
            payable(_dep(
                    abi.encodePacked(
                        type(Markets).creationCode,
                        abi.encode(
                            pre[2],
                            pre[5],
                            pre[6],
                            pre[6],
                            pre[7],
                            pre[0],
                            pre[1],
                            pre[10],
                            pre[3],
                            address(stable),
                            address(weth),
                            CFG_NATIVE_WRAP
                        )
                    )
                ))
        );
        factory =
            MarketFactory(_dep(abi.encodePacked(type(MarketFactory).creationCode, abi.encode(pre[4], pre[2], pre[0]))));
        settlement = Settlement(
            payable(_dep(abi.encodePacked(type(Settlement).creationCode, abi.encode(pre[4], pre[7], pre[2], pre[3]))))
        );
        outcome = Outcome(_dep(abi.encodePacked(type(Outcome).creationCode, abi.encode(pre[4], pre[2], pre[9]))));
        uma = UmaAdapter(
            payable(_dep(
                    abi.encodePacked(
                        type(UmaAdapter).creationCode,
                        abi.encode(address(oo), address(weth), pre[7], pre[4], CFG_IDENTIFIER, CFG_LIVENESS)
                    )
                ))
        );
        voting = SovereignVoting(
            _dep(abi.encodePacked(type(SovereignVoting).creationCode, abi.encode(pre[10], pre[7], CFG_U0)))
        );
        staking = Staking(
            _dep(
                abi.encodePacked(
                    type(Staking).creationCode,
                    abi.encode(
                        StakingCfg({
                            voting: pre[9],
                            token: pre[0],
                            asset0: address(stable),
                            asset1: address(weth),
                            converter: pre[3],
                            ledger: address(0),
                            staking: address(0),
                            u0: CFG_U0,
                            minterIndex: CFG_MINTER_INDEX
                        })
                    )
                )
            )
        );
        lens = Lens(
            _dep(
                abi.encodePacked(
                    type(Lens).creationCode,
                    abi.encode(
                        Lens.LensArgs({
                            token: pre[0],
                            admin: pre[2],
                            markets: pre[4],
                            factory: pre[5],
                            settlement: pre[6],
                            claims: pre[6],
                            outcome: pre[7],
                            voting: pre[9],
                            staking: pre[10],
                            stakeLedger: pre[10],
                            oracle: pre[1],
                            converter: pre[3],
                            umaAdapter0: pre[8],
                            lensMarkets: address(0),
                            lensStake: address(0),
                            minterIndex: CFG_MINTER_INDEX
                        })
                    )
                )
            )
        );
        earlyRewards = EarlyRewards(_dep(abi.encodePacked(type(EarlyRewards).creationCode, abi.encode(pre[0]))));
        fundDeployTs = block.timestamp;
        ecoFund = EcosystemFund(
            payable(_dep(
                    abi.encodePacked(
                        type(EcosystemFund).creationCode, abi.encode(pre[0], FUND_OPERATOR, pre[10], pre[9])
                    )
                ))
        );

        // Price feeds set to "just updated, complete": the deployment checks require both sources to be OK at deploy
        feed.setRound(1, 3000e8, block.timestamp, block.timestamp, 1);
        pool.increaseObservationCardinalityNext(1000);
        oo.setMinimumBond(address(weth), MIN_BOND);
        // Seed: 1 wei of each asset, sent by any account after the batch, so it uses no deployer nonce
        stable.mint(address(this), 1);
        stable.transfer(address(conv), 1);
        vmD.deal(address(this), 1 ether);
        weth.deposit{value: 1}();
        weth.transfer(address(conv), 1);
    }

    /// Sends one CREATE. The predicted address is not checked here but in the tests, so the nonce-shift test can
    /// cause a shift itself and see whether the check fails.
    function _dep(bytes memory initcode) private returns (address a) {
        a = deployer.deploy(initcode);
    }

    /// Configuration inputs. Expected values always come from here, never from the contracts under test.
    function cfg() internal view returns (Cfg memory c) {
        c.tokenOwner = TOKEN_OWNER;
        c.adminOwner = ADMIN_OWNER;
        c.treasury = TREASURY;
        c.team = TEAM;
        c.fundOperator = FUND_OPERATOR;
        c.stable = address(stable);
        c.ethlike = address(weth);
        c.usdc = address(usdc);
        c.psm = address(psm);
        c.oo = address(oo);
        c.feed = address(feed);
        c.pool = address(pool);
        c.poolEthToken = address(weth);
        c.bondToken = address(weth); // same value as ethlike when deployed, but a separate input (see the note in Cfg)
        c.identifier = CFG_IDENTIFIER;
        c.liveness = CFG_LIVENESS;
        c.twapWindow = CFG_TWAP_WINDOW;
        c.maxStaleness = CFG_MAX_STALENESS;

        c.u0 = CFG_U0;
        c.minterIndex = CFG_MINTER_INDEX;
        c.tokenDeployTs = tokenDeployTs;
        c.fundDeployTs = fundDeployTs;
    }

    /// Address table for the 18 names, plus the deployer. Single-contract layout: claims = settlement,
    /// stakeLedger = staking, lens.markets = lens.stake = lens.
    function man() internal view returns (Manifest memory o) {
        o.token = address(unrig);
        o.admin = address(admin);
        o.markets = address(markets);
        o.factory = address(factory);
        o.settlement = address(settlement);
        o.claims = address(settlement);
        o.outcome = address(outcome);
        o.voting = address(voting);
        o.staking = address(staking);
        o.stakeLedger = address(staking);
        o.oracle = address(oracle);
        o.converter = address(conv);
        o.umaAdapter0 = address(uma);
        o.lens = address(lens);
        o.lensMarkets = address(lens);
        o.lensStake = address(lens);
        o.deployer = address(deployer);
        o.earlyRewards = address(earlyRewards);
        o.ecosystemFund = address(ecoFund);
    }
}
