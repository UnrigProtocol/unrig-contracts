// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Fixture} from "./Fixture.sol";
import {Vm, VM_ADDRESS} from "./Vm.sol";
import {Deployer} from "./BatchDeployer.sol";
import {Token} from "../../src/Token.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {EcosystemFund} from "../../src/EcosystemFund.sol";
import {PriceOracle} from "../../src/PriceOracle.sol";
import {Admin} from "../../src/Admin.sol";
import {Converter} from "../../src/Converter.sol";
import {MarketFactory} from "../../src/MarketFactory.sol";
import {Settlement} from "../../src/Settlement.sol";
import {Outcome} from "../../src/Outcome.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {LensMarkets} from "../../src/split/LensMarkets.sol";
import {LensStake} from "../../src/split/LensStake.sol";
import {LensCore} from "../../src/split/LensCore.sol";
import {DeployVerifier, Cfg, Manifest} from "./DeployCheck.sol";

/// Deploys the whole batch in the split layout as deployed and stops right after deployment.
///
/// `DeployOne.sol` checks the single-contract layout table. Four contracts in that table are never deployed
/// (`Markets`, `Staking`, `Lens` and `StakingSplit` exceed EIP-170). Other test files also deploy the split layout
/// (`QuotaLookbackSplit`, `LensSplit`, `MarketsSplitWrite` and others), but each wires its own topology by hand to
/// check one rule; this file runs the whole batch in deployment order and then applies the deployment checklist.
///
/// This file deliberately does not import `Markets` / `Staking` / `Lens`: a stray `type(Markets).creationCode`
/// then fails to compile (see the note in `BatchDeployer.sol`).
///
/// ## Two points about this table, both taken from the source
///
/// 1. There is no `MarketMath` deployment, and `MarketsSplit` takes 12 parameters, not 13.
///    The `MarketsSplit` constructor does `MATH = address(new MarketMath());` (`MATH` handles funds, so the
///    deployer must not supply it), which takes `MarketMath` out of the deployer's nonce table and the manifest.
///    So the core table is 16 deployments at nonces 0–15 (EarlyRewards and EcosystemFund follow at 16 and 17).
///    If a `MarketMath` were deployed anyway and passed as an extra `math_` argument, nothing would point at it,
///    the constructor would silently drop `math_` (extra trailing arguments raise no error), and the
///    precomputed-address and layout checks would all still pass.
/// 2. `Admin` takes 4 parameters, with no `MARKETS` (see the `Admin` constructor).
///
/// ## Three easy wiring mistakes
///
/// - `SovereignVoting.staking_` takes `StakeVote` (nonce 12), not `StakeLedger` or `StakeFund`.
///   SovereignVoting uses it for one thing only, `IStaking(STAKING).setVoteEscrow(...)`, which in the split layout
///   is `StakeVote.setVoteEscrow`.
/// - `LensStake.staking_` takes `StakeFund` (nonce 11). The same name `STAKING` refers to different contracts in
///   SovereignVoting and in LensStake; this is the easiest mistake to make in the whole table.
/// - The three staking contracts break their three-way cycle with two precomputed addresses: in the order
///   `StakeLedger → StakeFund → StakeVote`, only StakeFund and StakeVote need precomputed addresses; every other
///   argument is an already-deployed address. `StakeFund`'s `cfg.staking` points to itself.
///
/// ## Why `MarketsSplit` goes through `vm.getCode`
///
/// The legacy backend cannot compile it (via-IR with the split layout is the only configuration where everything
/// fits under EIP-170), and the standard full build skips `src/split/MarketsSplit.sol` with `--skip`.
/// So its initcode can only come from the via-IR artifact, following the existing code in
/// `MarketsSplitWrite._deploySplit`. The 12 parameters are encoded in three `abi.encode` calls: a dozen or so
/// locals in one call hit Stack too deep on the legacy backend.
abstract contract DeploySplit is Fixture {
    Vm internal constant vmS2 = Vm(VM_ADDRESS);

    // ----- Configuration inputs (the mainnet column); identical to `DeployOne` so the layouts can be compared -----
    address public constant TOKEN_OWNER = address(0x70C0); // Token multisig
    address public constant ADMIN_OWNER = address(0x0AD1); // Admin multisig
    address public constant TREASURY = address(0x7A5E);
    address public constant TEAM = address(0x7EA1);
    address public constant FUND0 = address(0xEA41); // non-zero argument for the tests that deploy a fake Token
    address public constant FUND_OPERATOR = address(0xEC0F); // Ecosystem Fund operator (a separate multisig)

    uint256 public constant CFG_U0 = 0;
    uint32 public constant CFG_TWAP_WINDOW = 1800;
    uint256 public constant CFG_MAX_STALENESS = 7200;
    uint64 public constant CFG_LIVENESS = 7200;
    bytes32 public constant CFG_IDENTIFIER = "ASSERT_TRUTH2";
    bool public constant CFG_NATIVE_WRAP = true;
    uint32 public constant CFG_MINTER_INDEX = 0;

    string internal constant SPLIT_ARTIFACT = "out-ir-chk/MarketsSplit.sol/MarketsSplit.json";

    Deployer public deployer;
    DeployVerifier public ver;

    /// Block timestamps of the Token deployment and of the fund deployment (DeployCheck checks them separately)
    uint256 public tokenDeployTs;
    uint256 public fundDeployTs;

    /// Seconds between the Token deployment and the fund deployment (default 0: the whole batch at one instant).
    /// Tests override it to model a real deployment whose transactions land in different blocks
    function deployGap() internal view virtual returns (uint256) {
        return 0;
    }

    Token public unrig; // split-table nonce 0
    PriceOracle public oracle; // 1
    Admin public admin; // 2
    Converter public conv; // 3
    address public marketsSplit; // 4 (untyped: legacy cannot compile it; only the artifact exists)
    MarketFactory public factory; // 5
    Settlement public settlement; // 6
    Outcome public outcome; // 7
    UmaAdapter public uma; // 8
    SovereignVoting public voting; // 9
    StakeLedger public ledger; // 10 (global ledger = the manifest's stakeLedger)
    StakeFund public fund; // 11 (per-user fund ledger = the manifest's staking)
    StakeVote public vote; // 12 (no manifest name, see below)
    LensMarkets public lensMkt; // 13
    LensStake public lensStk; // 14
    LensCore public lensCore; // 15
    EarlyRewards public earlyRewards; // 16 (deployed after nonces 0–15, which it leaves unchanged)
    EcosystemFund public ecoFund; // 17 (same)

    /// The eighteen addresses precomputed from nonces; index = nonce in the split table
    address[18] internal pre;

    function deployBatch() internal {
        deployFixture();

        ver = new DeployVerifier();
        deployer = new Deployer();
        for (uint256 i = 0; i < 18; ++i) {
            // A contract's first CREATE uses nonce 1 (EIP-161), so table entry n is nonce n + 1 here
            pre[i] = computeCreateAddress(address(deployer), uint64(i + 1));
        }

        tokenDeployTs = block.timestamp;
        unrig =
            Token(_dep(abi.encodePacked(type(Token).creationCode, abi.encode(TOKEN_OWNER, pre[17], pre[16], pre[4]))));
        // ↑ The Token constructor mints 2.5B to pre[17] before the fund contract exists; DeployCheck checks that
        // pre[17] does hold this batch's fund contract
        oracle = PriceOracle(
            _dep(
                abi.encodePacked(
                    type(PriceOracle).creationCode,
                    abi.encode(address(feed), address(pool), address(weth), CFG_TWAP_WINDOW, CFG_MAX_STALENESS)
                )
            )
        );
        admin = Admin(_dep(abi.encodePacked(type(Admin).creationCode, abi.encode(ADMIN_OWNER, TREASURY, TEAM, pre[8]))));
        // ===== Deployment order: Admin's constructor already stops new markets, so no separate "stop new
        // markets" call is needed mid-deployment =====
        // Nobody can create a market even after the factory is deployed; once every check passes, the Admin owner
        // multisig resumes it (the release step in `test_split_release_after_checks_are_green`).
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
        // 12 parameters encoded in three parts (legacy stack limit), in the order of the `MarketsSplit`
        // constructor's parameter list
        marketsSplit = _dep(
            bytes.concat(
                vmS2.getCode(SPLIT_ARTIFACT),
                abi.encode(pre[2], pre[5], pre[6], pre[6], pre[7]),
                abi.encode(pre[0], pre[1], pre[10], pre[3]),
                abi.encode(address(stable), address(weth), CFG_NATIVE_WRAP)
            )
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
        // staking_ = @StakeVote (not @StakeLedger, not @StakeFund)
        voting = SovereignVoting(
            _dep(abi.encodePacked(type(SovereignVoting).creationCode, abi.encode(pre[12], pre[7], CFG_U0)))
        );
        ledger =
            StakeLedger(_dep(abi.encodePacked(type(StakeLedger).creationCode, abi.encode(_scfg(address(0), pre[11])))));
        fund = StakeFund(
            _dep(abi.encodePacked(type(StakeFund).creationCode, abi.encode(_scfg(pre[10], pre[11]), pre[12])))
        );
        vote = StakeVote(
            _dep(
                abi.encodePacked(
                    type(StakeVote).creationCode, abi.encode(pre[9], pre[11], pre[0], CFG_U0, CFG_MINTER_INDEX)
                )
            )
        );
        lensMkt = LensMarkets(
            _dep(
                abi.encodePacked(
                    type(LensMarkets).creationCode, abi.encode(pre[2], pre[4], pre[6], pre[6], pre[7], pre[3], pre[1])
                )
            )
        );
        // staking_ = @StakeFund (not @StakeVote); a separate parameter vote_ takes @StakeVote
        lensStk = LensStake(
            _dep(abi.encodePacked(type(LensStake).creationCode, abi.encode(pre[4], pre[9], pre[11], pre[10], pre[12])))
        );
        lensCore = LensCore(
            _dep(
                abi.encodePacked(
                    type(LensCore).creationCode,
                    abi.encode(
                        LensCore.CoreArgs({
                            token: pre[0],
                            admin: pre[2],
                            markets: pre[4],
                            factory: pre[5],
                            settlement: pre[6],
                            claims: pre[6],
                            outcome: pre[7],
                            voting: pre[9],
                            staking: pre[11],
                            stakeLedger: pre[10],
                            oracle: pre[1],
                            converter: pre[3],
                            umaAdapter0: pre[8],
                            lensMarkets: pre[13],
                            lensStake: pre[14],
                            minterIndex: CFG_MINTER_INDEX
                        })
                    )
                )
            )
        );
        earlyRewards = EarlyRewards(_dep(abi.encodePacked(type(EarlyRewards).creationCode, abi.encode(pre[0]))));
        // The fund stakes into the per-user fund ledger StakeFund (pre[11]) and votes through the Community
        // Sovereign Voting contract (pre[9])
        if (deployGap() != 0) vmS2.warp(block.timestamp + deployGap());
        fundDeployTs = block.timestamp;
        ecoFund = EcosystemFund(
            payable(_dep(
                    abi.encodePacked(
                        type(EcosystemFund).creationCode, abi.encode(pre[0], FUND_OPERATOR, pre[11], pre[9])
                    )
                ))
        );

        // Feeds set to "just updated, complete": the deployment check requires both sources to be OK at deploy time
        feed.setRound(1, 3000e8, block.timestamp, block.timestamp, 1);
        pool.increaseObservationCardinalityNext(1000);
        oo.setMinimumBond(address(weth), MIN_BOND);
        // Seeds: 1 wei of each of the two tokens, sent in by any account after the batch; uses no deployer nonce
        stable.mint(address(this), 1);
        stable.transfer(address(conv), 1);
        vmS2.deal(address(this), 1 ether);
        weth.deposit{value: 1}();
        weth.transfer(address(conv), 1);
    }

    /// `StakingCfg` for the staking contracts. Only the `ledger` and `staking` fields differ between them:
    /// StakeLedger gets `(0, precomputed StakeFund)`, StakeFund gets `(deployed StakeLedger, itself)`.
    function _scfg(address ledger_, address staking_) internal view returns (StakingCfg memory c) {
        c = StakingCfg({
            voting: pre[9],
            token: pre[0],
            asset0: address(stable),
            asset1: address(weth),
            converter: pre[3],
            ledger: ledger_,
            staking: staking_,
            u0: CFG_U0,
            minterIndex: CFG_MINTER_INDEX
        });
    }

    // ----- Check, entry by entry, that each precomputed address holds the expected contract -----
    // Checking only that code exists is not enough: if anyone else could call `Deployer.deploy`, they could put
    // their own contract in one of the entries.
    // Method: compare the on-chain runtime code byte for byte with this build's deployedBytecode. Immutable ranges
    // are zeroed per the artifact's `immutableReferences` (they are already zero in the artifact); everything else
    // must be identical. DeployCheck's getters check the immutable values one by one.

    struct ImmRef {
        uint256 length;
        uint256 start;
    }

    /// Build artifact for entry i (nonce i in the split table)
    function artifactOf(uint256 i) public pure returns (string memory) {
        string[18] memory f = [
            "out/Token.sol/Token.json",
            "out/PriceOracle.sol/PriceOracle.json",
            "out/Admin.sol/Admin.json",
            "out/Converter.sol/Converter.json",
            SPLIT_ARTIFACT,
            "out/MarketFactory.sol/MarketFactory.json",
            "out/Settlement.sol/Settlement.json",
            "out/Outcome.sol/Outcome.json",
            "out/UmaAdapter.sol/UmaAdapter.json",
            "out/SovereignVoting.sol/SovereignVoting.json",
            "out/StakeLedger.sol/StakeLedger.json",
            "out/StakeFund.sol/StakeFund.json",
            "out/StakeVote.sol/StakeVote.json",
            "out/LensMarkets.sol/LensMarkets.json",
            "out/LensStake.sol/LensStake.json",
            "out/LensCore.sol/LensCore.json",
            "out/EarlyRewards.sol/EarlyRewards.json",
            "out/EcosystemFund.sol/EcosystemFund.json"
        ];
        return f[i];
    }

    /// The runtime code at `a` is byte-identical to `artifact` once immutables are masked
    function codeMatches(address a, string memory artifact) public view returns (bool) {
        string memory json = vmS2.readFile(artifact);
        bytes memory want = vmS2.parseJsonBytes(json, ".deployedBytecode.object");
        bytes memory got = a.code;
        if (want.length == 0 || got.length != want.length) return false;
        string[] memory ids = vmS2.parseJsonKeys(json, ".deployedBytecode.immutableReferences");
        for (uint256 k = 0; k < ids.length; ++k) {
            // Each entry is [{start, length}, ...]; foundry decodes an object into a tuple in alphabetical key
            // order: (length, start)
            ImmRef[] memory refs = abi.decode(
                vmS2.parseJson(json, string.concat(".deployedBytecode.immutableReferences.", ids[k])), (ImmRef[])
            );
            for (uint256 j = 0; j < refs.length; ++j) {
                for (uint256 b = refs[j].start; b < refs[j].start + refs[j].length; ++b) {
                    got[b] = 0;
                    want[b] = 0;
                }
            }
        }
        return keccak256(got) == keccak256(want);
    }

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
        c.bondToken = address(weth); // like poolEthToken: same value as ethlike, but a separate configuration item
        c.identifier = CFG_IDENTIFIER;
        c.liveness = CFG_LIVENESS;
        c.twapWindow = CFG_TWAP_WINDOW;
        c.maxStaleness = CFG_MAX_STALENESS;

        c.u0 = CFG_U0;
        c.minterIndex = CFG_MINTER_INDEX;
        c.tokenDeployTs = tokenDeployTs;
        c.fundDeployTs = fundDeployTs;
    }

    /// Address table of the 18 manifest names, mapped for the split layout as deployed:
    /// - `claims = settlement`: `Claims` is not split out.
    /// - `staking = StakeFund` (per-user fund ledger), `stakeLedger = StakeLedger` (global ledger).
    ///   These are two different addresses; in the single-contract layout they are the same one.
    /// - `lens = LensCore`; the other two point to `LensMarkets` / `LensStake`; all three differ.
    ///
    /// `StakeVote` has no manifest name: the manifest freezes write entry points, and `StakeVote`'s only non-view
    /// external functions are `quotaOf` and `setVoteEscrow`, both internal plumbing (`setVoteEscrow` reverts unless
    /// `msg.sender == VOTING`; `quotaOf` has no caller check, but it only computes an allowance for `FUND` and
    /// `LensStake`, and its only write is the next-minter cache) ⟹ outside the frozen surface.
    /// So the table keeps its 18 names and gets no 19th; adding one would make it diverge from the frozen on-chain
    /// table. Checks that need its address ("`SovereignVoting.STAKING()` equals the vote ledger") take it from the
    /// `vote` variable.
    function man() internal view returns (Manifest memory o) {
        o.token = address(unrig);
        o.admin = address(admin);
        o.markets = marketsSplit;
        o.factory = address(factory);
        o.settlement = address(settlement);
        o.claims = address(settlement);
        o.outcome = address(outcome);
        o.voting = address(voting);
        o.staking = address(fund);
        o.stakeLedger = address(ledger);
        o.oracle = address(oracle);
        o.converter = address(conv);
        o.umaAdapter0 = address(uma);
        o.lens = address(lensCore);
        o.lensMarkets = address(lensMkt);
        o.lensStake = address(lensStk);
        o.deployer = address(deployer);
        o.earlyRewards = address(earlyRewards);
        o.ecosystemFund = address(ecoFund);
    }
}
