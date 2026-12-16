// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TestBase} from "../base/TestBase.sol";
import {DeploySplit} from "../base/DeploySplit.sol";
import {DeployVerifier, Cfg, Manifest} from "../base/DeployCheck.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {LensStake} from "../../src/split/LensStake.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {Entry, QuoteCode} from "../../src/interfaces/UnrigTypes.sol";

/// Configurable manifest stand-in: the eighteen names in fixed order, addresses from the constructor argument,
/// and the `lens` entry reports the stub itself (so `Q-3.lensIsSelf` passes).
/// Used to build a manifest where every `Q-2.*` check passes and exactly one `Q-3.*` check fails.
/// The `Q-3.*` checks read the return value of the on-chain `manifest()`, not the `Manifest` the test passes in,
/// so changing a `Manifest` field alone cannot reach them (a `Q-2.*` check would fail first).
contract ManifestStub {
    address[18] internal a;

    constructor(address[18] memory a_) {
        a = a_;
    }

    function manifest() external view returns (uint32 minterIndex, Entry[] memory es) {
        bytes32[18] memory n = [
            bytes32("token"),
            "admin",
            "markets",
            "factory",
            "settlement",
            "claims",
            "outcome",
            "voting",
            "staking",
            "stakeLedger",
            "oracle",
            "converter",
            "umaAdapter0",
            "lens",
            "lens.markets",
            "lens.stake",
            "earlyRewards",
            "ecosystemFund"
        ];
        es = new Entry[](18);
        for (uint256 i = 0; i < 18; ++i) {
            es[i].name = n[i];
            es[i].a = i == 13 ? address(this) : a[i];
        }
        minterIndex = 0;
    }
}

/// Deployment checks on the split layout, the one that is deployed.
///
/// Why a separate file instead of parameterizing `DeployOne`: the two layouts' nonce tables have different lengths
/// (18 steps vs 14), and the split layout's `MarketsSplit` can only be deployed via `vm.getCode`.
/// Parameterizing would leak that artifact dependency into the single-contract layout, which does not need it.
contract DeploySplitTest is TestBase, DeploySplit {
    function setUp() public {
        deployBatch();
    }

    function _expect(bytes32 id) internal {
        vmS2.expectRevert(abi.encodeWithSelector(DeployVerifier.CheckFailed.selector, id));
    }

    /// The eighteen real addresses, fed to `ManifestStub`
    function _entries() internal view returns (address[18] memory o) {
        Manifest memory m = man();
        o[0] = m.token;
        o[1] = m.admin;
        o[2] = m.markets;
        o[3] = m.factory;
        o[4] = m.settlement;
        o[5] = m.claims;
        o[6] = m.outcome;
        o[7] = m.voting;
        o[8] = m.staking;
        o[9] = m.stakeLedger;
        o[10] = m.oracle;
        o[11] = m.converter;
        o[12] = m.umaAdapter0;
        o[13] = m.lens;
        o[14] = m.lensMarkets;
        o[15] = m.lensStake;
        o[16] = m.earlyRewards;
        o[17] = m.ecosystemFund;
    }

    // ===== 1. The whole table =====

    /// Each of the eighteen actual addresses equals the address predicted from its nonce (nonces 16 and 17 are
    /// EarlyRewards and EcosystemFund).
    /// This is the foundation of the whole table: one entry off and every immutable after it points to the wrong
    /// contract.
    function test_split_addresses_match_nonce_table() public view {
        assertEq(address(unrig), pre[0], "nonce 0 Token");
        assertEq(address(oracle), pre[1], "nonce 1 PriceOracle");
        assertEq(address(admin), pre[2], "nonce 2 Admin");
        assertEq(address(conv), pre[3], "nonce 3 Converter");
        assertEq(marketsSplit, pre[4], "nonce 4 MarketsSplit");
        assertEq(address(factory), pre[5], "nonce 5 MarketFactory");
        assertEq(address(settlement), pre[6], "nonce 6 Settlement");
        assertEq(address(outcome), pre[7], "nonce 7 Outcome");
        assertEq(address(uma), pre[8], "nonce 8 UmaAdapter");
        assertEq(address(voting), pre[9], "nonce 9 SovereignVoting");
        assertEq(address(ledger), pre[10], "nonce 10 StakeLedger");
        assertEq(address(fund), pre[11], "nonce 11 StakeFund");
        assertEq(address(vote), pre[12], "nonce 12 StakeVote");
        assertEq(address(lensMkt), pre[13], "nonce 13 LensMarkets");
        assertEq(address(lensStk), pre[14], "nonce 14 LensStake");
        assertEq(address(lensCore), pre[15], "nonce 15 LensCore");
        assertEq(address(earlyRewards), pre[16], "nonce 16 EarlyRewards");
        assertEq(address(ecoFund), pre[17], "nonce 17 EcosystemFund");
    }

    /// `MarketMath` does not use a deployer nonce.
    /// `MarketsSplit`'s constructor creates it with `new`, so it takes `MarketsSplit`'s nonce 1.
    /// This test pins that as a regression fact: if anyone reorders the deployment by a different table
    /// (nonce 4 = MarketMath, `MarketsSplit` with 13 parameters), this test fails.
    /// Without it, a deployment written from that table would pass every check: the constructor silently drops the
    /// extra `math_` argument (extra trailing arguments raise no error), and the address test above
    /// (`test_split_addresses_match_nonce_table`) is self-consistent too.
    function test_split_marketMath_is_not_a_deployer_nonce() public view {
        // The deployer sent only 18 CREATEs in total
        assertEq(uint256(vmS2.getNonce(address(deployer))), 19, "18 CREATEs + initial nonce 1");
        // MarketsSplit sent one itself (that is MarketMath)
        address math = computeCreateAddress(marketsSplit, 1);
        assertTrue(math.code.length != 0, "MarketMath is at MarketsSplit's nonce 1");
        // and it is not among the deployer's nonces 1..18
        for (uint256 i = 0; i < 18; ++i) {
            assertTrue(pre[i] != math, "MarketMath is not in the deployer's nonce table");
        }
    }

    /// The three groups of addresses in the split layout must be pairwise distinct. In the single-contract
    /// layout they are the same contract, so this check is trivially true there and only has content here.
    function test_split_layout_identities_differ() public view {
        assertTrue(address(fund) != address(ledger), "staking and stakeLedger must be two contracts");
        assertTrue(address(fund) != address(vote), "fund ledger and vote ledger must be two contracts");
        assertTrue(address(lensCore) != address(lensMkt), "the three Lenses must all differ");
        assertTrue(address(lensCore) != address(lensStk), "the three Lenses must all differ");
        assertTrue(address(lensMkt) != address(lensStk), "the three Lenses must all differ");
        // Claims is not split out: this pins the opposite, that it is Settlement
        assertEq(man().claims, address(settlement), "split layout: claims still = settlement");
    }

    /// The easiest place in the table to miswire: `SovereignVoting` and `LensStake` both have a `STAKING`, but they
    /// point to two different contracts. This test pins both.
    function test_split_two_meanings_of_STAKING() public view {
        assertEq(voting.STAKING(), address(vote), "SovereignVoting.STAKING is the vote ledger");
        assertEq(lensStk.STAKING(), address(fund), "LensStake.STAKING is the fund ledger");
        assertEq(lensStk.VOTE(), address(vote), "LensStake has a separate VOTE wired to the vote ledger");
    }

    // ===== 2. The nine check groups =====

    function test_split_group_D() public view {
        ver.checkD(cfg(), man());
    }

    function test_split_group_T() public view {
        ver.checkT(cfg(), man());
    }

    function test_split_group_A() public view {
        ver.checkA(cfg(), man());
    }

    function test_split_group_K() public view {
        ver.checkK(cfg(), man());
    }

    function test_split_group_S() public view {
        ver.checkS(cfg(), man());
    }

    function test_split_group_C() public view {
        ver.checkC(cfg(), man(), address(vote));
    }

    function test_split_group_V() public view {
        ver.checkV(cfg(), man());
    }

    function test_split_group_Q() public view {
        ver.checkQ(cfg(), man());
    }

    /// E group (`checkE`): Early Rewards and Ecosystem Fund
    function test_split_group_E() public view {
        ver.checkE(cfg(), man());
    }

    // ===== 2'. Restricted deployer and per-entry contract checks =====

    /// Each of the eighteen entries holds the contract from this build (byte-identical once immutables are masked)
    function test_split_every_slot_holds_the_expected_contract() public view {
        for (uint256 i = 0; i < 18; ++i) {
            assertTrue(
                codeMatches(pre[i], artifactOf(i)),
                string.concat("entry ", vmS2.toString(i), ": code is not the expected contract")
            );
        }
    }

    /// Reverse check: comparing against the wrong artifact (entry 0 as Admin, entry 17 as EarlyRewards) must not
    /// match; otherwise the "all match" in the test above might only mean the comparison compares nothing
    function test_split_code_check_rejects_wrong_contract() public view {
        assertFalse(codeMatches(pre[0], artifactOf(2)), "Token entry posing as Admin must be detected");
        assertFalse(
            codeMatches(pre[17], artifactOf(16)), "Ecosystem Fund entry posing as Early Rewards must be detected"
        );
        assertFalse(codeMatches(address(0xE0DE), artifactOf(0)), "an empty address must not match");
    }

    /// Reverse check: when an entry is replaced by another contract of the same kind (same code, different
    /// immutables), the code comparison passes and DeployCheck's getters catch it. Only the two together establish
    /// "this entry is the one from this batch"
    function test_split_same_code_other_wiring_caught_by_getters() public {
        address rogue = address(new EarlyRewards(address(0xBEEF)));
        assertTrue(codeMatches(rogue, artifactOf(16)), "precondition: same code, matches once immutables are masked");
        Manifest memory m = man();
        m.earlyRewards = rogue;
        _expect("T-3.earlyRewards");
        ver.checkT(cfg(), m);
    }

    /// A third party calling the deployer must revert without using up a deployer nonce (otherwise it could put its
    /// own contract at the next entry)
    function test_split_deployer_rejects_third_party() public {
        uint64 n0 = vmS2.getNonce(address(deployer));
        vmS2.prank(address(0xBAD));
        vmS2.expectRevert(bytes("Deployer: not creator"));
        deployer.deploy(hex"00");
        assertEq(uint256(vmS2.getNonce(address(deployer))), uint256(n0), "a rejected call does not use a nonce");
        assertEq(deployer.CREATOR(), address(this), "the creator is whoever launched the whole batch");
    }

    /// After release, in the same order as the single-contract layout test: every check passes → the multisig
    /// resumes new market creation → no market exists yet at release.
    /// New markets are stopped from deployment on, so running the after-release check without releasing must fail
    /// (the next test is that control).
    function test_split_release_after_checks_are_green() public {
        ver.checkA(cfg(), man());
        assertTrue(admin.newMarketsStopped(), "new markets are stopped while the checks run");
        vmS2.prank(ADMIN_OWNER);
        admin.setNewMarketsStopped(false);
        ver.checkAfterRelease(cfg(), man());
    }

    function test_split_positive_control_not_released_yet() public {
        _expect("R-1.released");
        ver.checkAfterRelease(cfg(), man());
    }

    // ===== 3. Positive controls for the checks =====
    //
    // A check that no test ever makes fail is no different from one that does not exist.

    /// Control: split layout, but called as if unsplit (`stakeVote` passed as 0) ⟹ `C-1.layoutArg` must fail.
    /// What this guards against is not a missing check but the wrong branch being taken:
    /// passing 0 sends the check down the unsplit branch, which checks `SovereignVoting.STAKING() == staking`,
    /// and that is false on the split layout anyway. Without `layoutArg` the failure would be `C-1.staking`,
    /// which reads like "the wiring is wrong" when the real cause is "the caller named the wrong layout".
    function test_split_control_layout_argument_says_unsplit() public {
        _expect("C-1.layoutArg");
        ver.checkC(cfg(), man(), address(0));
    }

    /// Control: `stakeVote` set to another real contract (the global ledger) ⟹ `C-1.stakingIsVote` must fail.
    function test_split_control_staking_must_be_the_vote_ledger() public {
        _expect("C-1.stakingIsVote");
        ver.checkC(cfg(), man(), address(ledger));
    }

    /// Control: the manifest's `staking` set to the vote ledger
    /// ⟹ `C-1.voteIsNotFund` must fail.
    /// This test checks exactly the case where `C-1.stakingIsVote` passes and this one fails:
    /// `SovereignVoting.STAKING() == stakeVote` holds, so only the second check catches it.
    function test_split_control_vote_ledger_must_not_be_the_fund_ledger() public {
        Manifest memory m = man();
        m.staking = address(vote);
        _expect("C-1.voteIsNotFund");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: a cloned global ledger with the wrong `staking` ⟹ `C-6.ledgerStaking` must fail.
    /// The clone's `STAKING` points to the vote ledger instead of the fund ledger: one link of the three-way cycle is
    /// wrong. Two contracts each point to a third address, and each looks right on its own.
    function test_split_control_global_ledger_points_to_wrong_staking() public {
        StakeLedger bad = new StakeLedger(_scfg(address(0), address(vote)));
        Manifest memory m = man();
        m.stakeLedger = address(bad);
        _expect("C-6.ledgerStaking");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: a cloned global ledger with every field correct ⟹ `C-6.fundLedger` must fail.
    /// The clone avoids the previous test's error (its `STAKING` points to the real fund ledger);
    /// the failure is at the other end: the fund ledger's `LEDGER` points to the original global ledger.
    ///
    /// Why both tests break the `stakeLedger` end instead of replacing `staking`:
    /// `StakeVote.FUND()` is immutable and points to the real fund ledger, so any replacement of `staking`
    /// hits `C-7.voteFund` first. Tightly interlocked checks are good, but the error must be injected where it
    /// reaches the intended check.
    function test_split_control_fund_ledger_points_to_wrong_global_ledger() public {
        StakeLedger clone = new StakeLedger(_scfg(address(0), address(fund)));
        Manifest memory m = man();
        m.stakeLedger = address(clone);
        _expect("C-6.fundLedger");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: the fund ledger's `VOTE` points to the wrong contract ⟹ `C-7.fundVote` must fail.
    /// The `C-7.*` checks verify that both ends of the second hop of `SovereignVoting -> StakeVote -> StakeFund`,
    /// the only vote custody chain, point to each other: the fund ledger's write permission rests entirely on
    /// `VOTE`, and every read path of the vote ledger uses `FUND` as its only data source.
    function test_split_control_fund_ledger_points_to_wrong_vote_ledger() public {
        StakeFund bad = new StakeFund(_scfg(address(ledger), address(fund)), address(ledger));
        Manifest memory m = man();
        m.staking = address(bad);
        _expect("C-7.fundVote");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: the two ends no longer point to each other ⟹ `C-7.voteFund` must fail.
    /// A fund ledger clone with every field correct goes into the manifest, so `C-7.fundVote` passes
    /// (the clone's `VOTE` points to the real vote ledger), while the real vote ledger's `FUND` points to the
    /// original fund ledger ⟹ this check fails.
    /// This test covers exactly the error the previous check cannot catch: the fund ledger looks fine on its own,
    /// the error is at the other end.
    ///
    /// The error is injected at the manifest's `staking` end because `SovereignVoting.STAKING` is immutable:
    /// pointing SovereignVoting to a broken vote ledger means redeploying SovereignVoting too, and then
    /// `C-3.voting` would fail first. The assertion is an equality between two sides, so breaking either end
    /// exercises the same check.
    function test_split_control_vote_and_fund_ledgers_do_not_point_to_each_other() public {
        StakeFund clone = new StakeFund(_scfg(address(ledger), address(fund)), address(vote));
        Manifest memory m = man();
        m.staking = address(clone);
        _expect("C-7.voteFund");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: the fund ledger's `u0` differs from the vote ledger's ⟹ `C-7.voteOrigin` must fail.
    /// None of `C-2.origin` / `C-6.ledgerOrigin` / `C-4.origin` covers the vote ledger, and `StakeVote` itself only
    /// range-checks the value without checking that it matches the others.
    function test_split_control_vote_ledger_origin_differs() public {
        StakingCfg memory c = _scfg(address(ledger), address(fund));
        c.u0 = CFG_U0 + 1 days; // a different but valid start time
        StakeFund bad = new StakeFund(c, address(vote));
        Manifest memory m = man();
        m.staking = address(bad);
        _expect("C-7.voteOrigin");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: the fund ledger's `minterIndex` differs from the vote ledger's ⟹ `C-7.voteMinterIndex` must fail.
    /// `u0` is kept equal, so `C-7.voteOrigin` passes: this test covers exactly the error that check cannot catch.
    function test_split_control_vote_ledger_minter_index_differs() public {
        StakingCfg memory c = _scfg(address(ledger), address(fund));
        c.minterIndex = CFG_MINTER_INDEX + 1;
        StakeFund bad = new StakeFund(c, address(vote));
        Manifest memory m = man();
        m.staking = address(bad);
        _expect("C-7.voteMinterIndex");
        ver.checkC(cfg(), m, address(vote));
    }

    /// Control: `LIVENESS` set to 72 hours ⟹ `U-3.livenessUnder72h` must fail.
    /// With `LIVENESS` ≥ 72h the whole UMA path is unusable, and the value is fixed with no way to correct it.
    /// This test also puts 72h in the config, so `U-3.liveness` (equal to the config value) passes:
    /// this is exactly the error that a check comparing only against the config value cannot catch.
    function test_split_control_liveness_of_72h_is_rejected() public {
        UmaAdapter bad =
            new UmaAdapter(address(oo), address(weth), address(outcome), marketsSplit, CFG_IDENTIFIER, 72 hours);
        Cfg memory c = cfg();
        c.liveness = 72 hours; // the config is set wrong too
        Manifest memory m = man();
        m.umaAdapter0 = address(bad);
        _expect("U-3.livenessUnder72h");
        ver.checkS(c, m);
    }

    /// Control: the on-chain manifest reports both sub-Lenses at the same address ⟹ `Q-3.lensSubsDiffer` must fail.
    /// A stand-in is needed because the `Q-3.*` checks read the on-chain `manifest()`; changing the `Manifest`
    /// passed in cannot reach them.
    function test_split_control_lens_sub_contracts_at_the_same_address() public {
        address[18] memory a = _entries();
        a[15] = a[14]; // lens.stake reported as lens.markets
        Manifest memory m = man();
        m.lens = address(new ManifestStub(a));
        m.lensStake = a[14]; // so the `Q-2.*` checks pass and the failure lands on `Q-3.*`
        _expect("Q-3.lensSubsDiffer");
        ver.checkQ(cfg(), m);
    }

    /// Control: the on-chain manifest reports the global ledger at an address with no code ⟹ `Q-3.ledgerHasCode`
    /// must fail. Checking only that two addresses differ is not enough: an empty address differs too,
    /// and such a manifest would only blow up on the first call.
    function test_split_control_manifest_ledger_without_code() public {
        address[18] memory a = _entries();
        address empty = address(0xE0DE);
        assertEq(empty.code.length, 0, "precondition: this address really has no code");
        a[9] = empty;
        Manifest memory m = man();
        m.lens = address(new ManifestStub(a));
        m.stakeLedger = empty;
        _expect("Q-3.ledgerHasCode");
        ver.checkQ(cfg(), m);
    }

    /// Control: LensStake's `markets_` wired to Admin (five same-typed addresses shifted by one position)
    /// ⟹ `Q-4.lensStakeMarkets` must fail.
    /// The constructor only checks `STAKING.VOTING() == voting_` and `vote_ != 0`, so such an instance deploys and
    /// passes every `Q-3.*` check.
    function test_split_control_lens_stake_reads_the_wrong_markets() public {
        address[18] memory a = _entries();
        address bad = address(new LensStake(a[1], a[7], a[8], a[9], address(vote)));
        a[15] = bad;
        Manifest memory m = man();
        m.lens = address(new ManifestStub(a));
        m.lensStake = bad; // so the `Q-2.*` checks pass and the failure lands on `Q-4.*`
        _expect("Q-4.lensStakeMarkets");
        ver.checkQ(cfg(), m);
    }

    /// The only reason this test exists: no test in the whole tree calls `MarketsSplit.quoteBuyIn`.
    /// In `test_lensMkt_quotes_match_markets` (`test/integration/LensMarkets.t.sol`) `markets` is the unsplit
    /// `Markets`, so that test proves nothing about the split side.
    ///
    /// `MarketsSplit` is not `is IMarkets`, and the consumer `LensMarkets.quoteBuyIn` calls through
    /// `IMarkets(MARKETS)` ⟹ a signature mismatch shows up only at runtime, as a revert with empty data;
    /// nothing catches it at compile time.
    ///
    /// No market needs to be created; call it for a nonexistent market:
    /// selector matches ⟹ goes through `MarketsSplit._buyInCheck`, returns `MARKET_NOT_FOUND`, no revert;
    /// selector does not match ⟹ revert with empty data, this test fails. This is the minimal check that this edge
    /// is connected.
    ///
    /// This test does not compare return values between the two layouts: this fixture deliberately does not import
    /// `Markets` (so the compiler guarantees it never deploys the four contracts over EIP-170, see
    /// `BatchDeployer.sol`).
    function test_split_lensMkt_quoteBuyIn_reaches_MarketsSplit() public view {
        // The code value is pinned too: `MARKET_NOT_FOUND` must still be 1. This fails if a value is removed from
        // or inserted into the middle of the enum.
        assertEq(uint256(uint8(QuoteCode.MARKET_NOT_FOUND)), 1, "code value: MARKET_NOT_FOUND = 1");
        (uint8 code, uint256 snap, uint256 req) = lensMkt.quoteBuyIn(1, 0, 1e18);
        assertEq(
            uint256(code), 1, "via LensMarkets to MarketsSplit: nonexistent market returns MARKET_NOT_FOUND (no revert)"
        );
        assertEq(snap, 0, "rejected input: snap should be 0");
        assertEq(req, 0, "rejected input: reserveRequested should be 0");
    }

    // ===== NATIVE_WRAP literal, fund operator vs the other multisigs, two deploy times checked separately =====

    /// On-chain `NATIVE_WRAP()` reads false ⟹ `K-5.nativeWrap` fails. A check that only compares against the
    /// config value would pass when the config is also false; this one checks the literal true.
    function test_split_native_wrap_false_caught_by_markets_check() public {
        vmS2.mockCall(marketsSplit, abi.encodeWithSignature("NATIVE_WRAP()"), abi.encode(false));
        _expect("K-5.nativeWrap");
        ver.checkK(cfg(), man());
    }

    /// Same, for the V group check
    function test_split_native_wrap_false_caught_by_converter_check() public {
        vmS2.mockCall(marketsSplit, abi.encodeWithSignature("NATIVE_WRAP()"), abi.encode(false));
        _expect("V-2.nativeWrap");
        ver.checkV(cfg(), man());
    }

    /// Ecosystem Fund operator equals the Token owner ⟹ only this check fails (the config sets that role to the
    /// operator address, and only checkE is called)
    function test_split_fund_operator_must_not_be_token_owner() public {
        Cfg memory c = cfg();
        c.tokenOwner = FUND_OPERATOR;
        _expect("E-4.opNotTokenOwner");
        ver.checkE(c, man());
    }

    function test_split_fund_operator_must_not_be_admin_owner() public {
        Cfg memory c = cfg();
        c.adminOwner = FUND_OPERATOR;
        _expect("E-4.opNotAdminOwner");
        ver.checkE(c, man());
    }

    function test_split_fund_operator_must_not_be_treasury() public {
        Cfg memory c = cfg();
        c.treasury = FUND_OPERATOR;
        _expect("E-4.opNotTreasury");
        ver.checkE(c, man());
    }

    function test_split_fund_operator_must_not_be_team() public {
        Cfg memory c = cfg();
        c.team = FUND_OPERATOR;
        _expect("E-4.opNotTeam");
        ver.checkE(c, man());
    }

    /// This fixture deploys the whole batch at one timestamp: the two times are equal, and
    /// `E-4.startAfterToken` also passes with equality
    function test_split_deploy_times_same_block() public view {
        assertEq(tokenDeployTs, fundDeployTs, "precondition: same timestamp");
        ver.checkT(cfg(), man());
        ver.checkE(cfg(), man());
    }
}

/// Token and the Ecosystem Fund in different blocks.
/// A real deployment is 18 transactions, so Token (nonce 0) and the fund (nonce 17) most likely land in different
/// blocks. Here the fund's transaction is 1 hour later: the full set of checks still passes, and only mixing up
/// the two times fails. A check that uses a single `deployTs` for both fails here (in the Token checks or the
/// Ecosystem Fund checks).
contract DeploySplitGapTest is TestBase, DeploySplit {
    uint256 constant GAP = 1 hours;

    function deployGap() internal pure override returns (uint256) {
        return GAP;
    }

    function setUp() public {
        deployBatch();
    }

    function _expect(bytes32 id) internal {
        vmS2.expectRevert(abi.encodeWithSelector(DeployVerifier.CheckFailed.selector, id));
    }

    function test_gap_all_groups_green() public view {
        assertEq(fundDeployTs, tokenDeployTs + GAP, "precondition: the fund is 1 hour later");
        assertEq(uint256(ecoFund.START()), fundDeployTs, "precondition: START is the time of the fund's transaction");
        (, uint40 e0) = unrig.minterAt(0);
        assertEq(uint256(e0), tokenDeployTs, "precondition: genesis minter takes effect at Token's transaction time");
        Cfg memory c = cfg();
        Manifest memory m = man();
        ver.checkD(c, m);
        ver.checkT(c, m);
        ver.checkA(c, m);
        ver.checkK(c, m);
        ver.checkS(c, m);
        ver.checkC(c, m, address(vote));
        ver.checkV(c, m);
        ver.checkQ(c, m);
        ver.checkE(c, m);
    }

    /// Fund time set to Token's ⟹ `E-4.start` fails
    function test_gap_fund_ts_wrong() public {
        Cfg memory c = cfg();
        c.fundDeployTs = c.tokenDeployTs;
        _expect("E-4.start");
        ver.checkE(c, man());
    }

    /// On-chain START earlier than the genesis minter's effective time (config matches the chain, so `E-4.start`
    /// passes) ⟹ only `E-4.startAfterToken` fails
    function test_gap_fund_before_token() public {
        uint40 early = uint40(tokenDeployTs - 1);
        vmS2.mockCall(address(ecoFund), abi.encodeWithSignature("START()"), abi.encode(early));
        Cfg memory c = cfg();
        c.fundDeployTs = early;
        _expect("E-4.startAfterToken");
        ver.checkE(c, man());
    }

    /// Token time set to the fund's ⟹ `T-3.effectiveAt0` fails
    function test_gap_token_ts_wrong() public {
        Cfg memory c = cfg();
        c.tokenDeployTs = c.fundDeployTs;
        _expect("T-3.effectiveAt0");
        ver.checkT(c, man());
    }
}
