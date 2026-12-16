// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Token} from "../../src/Token.sol";
import {Admin} from "../../src/Admin.sol";
import {PriceOracle} from "../../src/PriceOracle.sol";
import {Converter} from "../../src/Converter.sol";
import {Markets} from "../../src/Markets.sol";
import {MarketFactory} from "../../src/MarketFactory.sol";
import {Settlement} from "../../src/Settlement.sol";
import {Outcome} from "../../src/Outcome.sol";
import {UmaAdapter} from "../../src/UmaAdapter.sol";
import {SovereignVoting} from "../../src/SovereignVoting.sol";
import {Staking} from "../../src/Staking.sol";
import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakeLedger} from "../../src/split/StakeLedger.sol";
import {StakeVote} from "../../src/split/StakeVote.sol";
import {LensStake} from "../../src/split/LensStake.sol";
import {Lens} from "../../src/Lens.sol";
import {Entry} from "../../src/interfaces/UnrigTypes.sol";
import {EarlyRewards} from "../../src/EarlyRewards.sol";
import {EcosystemFund} from "../../src/EcosystemFund.sol";

interface IBal {
    function balanceOf(address) external view returns (uint256);
    function decimals() external view returns (uint8);
    function allowance(address, address) external view returns (uint256);
}

interface IPsmLike {
    function gem() external view returns (address);
    function dai() external view returns (address);
    function pocket() external view returns (address);
    function to18ConversionFactor() external view returns (uint256);
}

interface IPoolLike {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function observe(uint32[] calldata) external view returns (int56[] memory, uint160[] memory);
}

interface IOoLike {
    function getMinimumBond(address) external view returns (uint256);
}

/// Config inputs. Every assertion takes its expected value from here, never from the contract under test.
struct Cfg {
    address tokenOwner;
    address adminOwner;
    address treasury;
    address team;
    /// Ecosystem Fund operator (a dedicated multisig)
    address fundOperator;
    address stable;
    address ethlike;
    address usdc;
    address psm;
    address oo;
    address feed;
    address pool;
    address poolEthToken;
    /// UMA bond token = mainnet WETH. In the deployed configuration it happens to equal `ethlike`, but it is a
    /// separate config item, not an alias of `ethlike` (if the adapter is given the wrong token, a check that
    /// borrowed `ethlike` would be wrong along with it).
    address bondToken;
    // nativeWrap is not a config item: only true is allowed, and K-5 and V-2 check the literal
    bytes32 identifier;
    uint64 liveness;
    uint32 twapWindow;
    uint256 maxStaleness;
    uint256 u0;
    uint32 minterIndex;
    /// Timestamp of the block holding the Token deployment (nonce 0): genesis minter entry 0's effectiveAt
    /// must equal it (T-3)
    uint256 tokenDeployTs;
    /// Timestamp of the block holding the Ecosystem Fund deployment (the last one): the fund's START must equal
    /// it (E-4). A real deployment sends the transactions one at a time and the two are usually not in the
    /// same block, hence two separate items.
    uint256 fundDeployTs;
}

/// `@name` = the address of that name in the manifest.
struct Manifest {
    address token;
    address admin;
    address markets;
    address factory;
    address settlement;
    address claims;
    address outcome;
    address voting;
    address staking;
    address stakeLedger;
    address oracle;
    address converter;
    address umaAdapter0;
    address lens;
    address lensMarkets;
    address lensStake;
    address deployer;
    /// EarlyRewards and EcosystemFund (manifest entries 17 and 18; deploy nonces 16 and 17)
    address earlyRewards;
    address ecosystemFund;
}

/// Deployment checklist, written so that a broken manifest or config can be fed in to see whether it fails.
///
/// Why the assertions are not written straight into the tests: every check needs at least one negative
/// case ("breaking any single item must make a check fail"). Assertions hard-coded in a test give only
/// the positive half. Here each group is an external view that reverts with `CheckFailed(id)` on failure, so:
///   positive test = pass the real config, no revert;
///   negative test = break exactly one field and compare the full revert data.
/// The id is compared too, so a negative test proves that this particular check failed, not just that some
/// check did.
contract DeployVerifier {
    error CheckFailed(bytes32 id);

    function _req(bool ok, bytes32 id) private pure {
        if (!ok) revert CheckFailed(id);
    }

    // ===== Group D: deployment batch (address budget and opcode scan are in the tests) =====

    function checkD(Cfg memory c, Manifest memory man) external view {
        // The deployer owns no contract
        _req(Token(man.token).owner() != man.deployer, "D-1.tokenOwner");
        _req(Admin(man.admin).owner() != man.deployer, "D-1.adminOwner");
        // and holds no DAI, WETH, USDC or $UNRIG
        _req(IBal(c.stable).balanceOf(man.deployer) == 0, "D-1.dai");
        _req(IBal(c.ethlike).balanceOf(man.deployer) == 0, "D-1.weth");
        _req(IBal(c.usdc).balanceOf(man.deployer) == 0, "D-1.usdc");
        _req(IBal(man.token).balanceOf(man.deployer) == 0, "D-1.unrig");
    }

    // ===== Group T: Token =====

    function checkT(Cfg memory c, Manifest memory man) external view {
        Token t = Token(man.token);
        // owner is immutable, fixed at construction.
        _req(t.owner() == c.tokenOwner, "T-1.owner");
        // WP Ch.6, "Total Supply and Issuance": 50B = 42.5B market minting + 5B Early Rewards
        // + 2.5B Ecosystem Fund (expected values are literals)
        _req(t.HARD_CAP() == 50_000_000_000e18, "T-2.hardCap");
        _req(t.MARKET_MINT_CAP() == 42_500_000_000e18, "T-2.marketMintCap");
        _req(t.EARLY_REWARDS_CAP() == 5_000_000_000e18, "T-2.earlyRewardsCap");
        _req(t.ECOSYSTEM_FUND_SUPPLY() == 2_500_000_000e18, "T-2.ecosystemFundSupply");
        // The three getters each equal the deployed address
        _req(t.ecosystemFund() == man.ecosystemFund, "T-3.ecosystemFund");
        _req(t.earlyRewards() == man.earlyRewards, "T-3.earlyRewards");
        _req(t.genesisMinter() == man.markets, "T-3.genesisMinter");
        (address m0, uint40 e0) = t.minterAt(0);
        _req(m0 == t.genesisMinter(), "T-3.minter0");
        _req(uint256(e0) == c.tokenDeployTs, "T-3.effectiveAt0");
        // WP Ch.6, "Total Supply and Issuance" and "Ecosystem Fund": the only premint at deploy is the
        // Ecosystem Fund's 2.5B
        _req(t.balanceOf(man.ecosystemFund) == 2_500_000_000e18, "T-3.balFund");
        _req(t.balanceOf(c.treasury) == 0, "T-3.balTreasury");
        _req(t.balanceOf(c.team) == 0, "T-3.balTeam");
        _req(t.totalSupply() == 2_500_000_000e18, "T-3.totalSupply");
        _req(t.earlyRewardsMinted() == 0, "T-3.earlyRewardsMinted");
        _req(t.minted() == 0, "T-3.minted");
        _req(t.totalHeld() == 0, "T-3.totalHeld");
        // Version 1: the minter at minterAt(MINTER_INDEX) is @markets, and minterCount == INDEX + 1
        (address mi,) = t.minterAt(c.minterIndex);
        _req(mi == man.markets, "T-4.minter");
        _req(t.minterCount() == uint256(c.minterIndex) + 1, "T-4.count");
        // REG_DELAY == 168 hours.
        // `REG_DELAY()` reads a constant; this check pins its value.
        _req(t.REG_DELAY() == 168 hours, "T-5.regDelay");
        _req(t.decimals() == 18, "T-6.decimals");
    }

    // ===== Group A: Admin =====

    function checkA(Cfg memory c, Manifest memory man) external view {
        Admin a = Admin(man.admin);
        _req(a.owner() == c.adminOwner, "A-1.owner");
        // Non-zero and distinct
        _req(a.treasury() == c.treasury, "A-2.treasury");
        _req(a.team() == c.team, "A-2.team");
        _req(a.treasury() != address(0), "A-2.treasuryNonZero");
        _req(a.team() != address(0), "A-2.teamNonZero");
        _req(a.treasury() != a.team(), "A-2.distinct");
        // newMarketsStopped == true
        // Deployment order: Admin → the multisig turns on the stop switch → only then is the factory deployed
        // (see DeployOne.deployBatch). By the time the checklist runs the switch should already be on;
        // expecting `false` would make "the window is open" a condition for passing, and that is exactly the
        // window the order is meant to close.
        _req(a.newMarketsStopped(), "A-3.stopped");
        // This reads an immutable: once it matches it always matches, since no function can change it.
        _req(a.umaAdapter() == man.umaAdapter0, "A-4.current");
    }

    /// After release.
    /// The deployment order is "turn on the stop switch, then deploy the factory"; the multisig releases it only
    /// after the whole checklist passes.
    /// This pins the state at the moment of release: the switch is really off, and there are no markets yet.
    /// `marketCount != 0` means someone created a market between "checklist passed" and "release", which is
    /// exactly the window the whole order is meant to close, so it has to be checked, not assumed.
    function checkAfterRelease(Cfg memory, Manifest memory man) external view {
        Admin a = Admin(man.admin);
        _req(!a.newMarketsStopped(), "R-1.released");
        _req(Markets(payable(man.markets)).marketCount() == 0, "R-1.marketCount");
    }

    // ===== Group K: Markets, MarketFactory =====

    function checkK(Cfg memory c, Manifest memory man) external view {
        Markets k = Markets(payable(man.markets));
        // The seven neighbor getters (there is no MATH)
        _req(k.ADMIN() == man.admin, "K-1.admin");
        _req(k.FACTORY() == man.factory, "K-1.factory");
        _req(k.SETTLEMENT() == man.settlement, "K-1.settlement");
        _req(k.OUTCOME() == man.outcome, "K-1.outcome");
        _req(k.TOKEN() == man.token, "K-1.token");
        _req(k.ORACLE() == man.oracle, "K-1.oracle");
        _req(k.CONVERTER() == man.converter, "K-1.converter");
        // Unsplit, CLAIMS == @settlement
        _req(k.CLAIMS() == man.claims, "K-2.claims");
        _req(man.claims == man.settlement, "K-2.unsplit");
        _req(k.STAKING() == man.stakeLedger, "K-3.staking");
        _req(k.STABLE() == Staking(man.stakeLedger).ASSET(0), "K-4.asset0");
        _req(k.ETHLIKE() == Staking(man.stakeLedger).ASSET(1), "K-4.asset1");
        _req(Staking(man.stakeLedger).ASSET(0) != k.TOKEN(), "K-4.asset0NotToken");
        _req(Staking(man.stakeLedger).ASSET(1) != k.TOKEN(), "K-4.asset1NotToken");
        // Deployed configuration: STABLE == DAI, ETHLIKE == WETH, NATIVE_WRAP == true
        _req(k.STABLE() == c.stable, "K-5.stable");
        _req(k.ETHLIKE() == c.ethlike, "K-5.ethlike");
        _req(k.NATIVE_WRAP() == true, "K-5.nativeWrap"); // literal: must be true
        // All three tokens have decimals == 18
        _req(IBal(k.STABLE()).decimals() == 18, "K-6.stable");
        _req(IBal(k.ETHLIKE()).decimals() == 18, "K-6.ethlike");
        _req(IBal(k.TOKEN()).decimals() == 18, "K-6.token");
        // WP Ch.3: creation fee 50, bond 100 each; the settlement asset has 18 decimals (covered by the three
        // decimals checks above)
        _req(k.CREATE_FEE() == 50e18, "K-7.createFee");
        _req(k.BOND() == 100e18, "K-7.bond");
        // Freshly deployed: no markets yet
        _req(k.marketCount() == 0, "K-8.marketCount");
        _req(MarketFactory(man.factory).MARKETS() == man.markets, "K-9.markets");
        _req(MarketFactory(man.factory).ADMIN() == man.admin, "K-9.admin");
        _req(MarketFactory(man.factory).TOKEN() == man.token, "K-9.token");
    }

    // ===== Groups S / O / U =====

    function checkS(Cfg memory c, Manifest memory man) external view {
        Settlement s = Settlement(payable(man.settlement));
        _req(s.MARKETS() == man.markets, "S-1.markets");
        _req(s.OUTCOME() == man.outcome, "S-1.outcome");
        _req(s.ADMIN() == man.admin, "S-1.admin");
        // "@claims.MARKETS() == @markets": a separate call through the manifest's claims address.
        // Unsplit it reads the same slot as the line above, but the point is to ask by name.
        _req(Settlement(payable(man.claims)).MARKETS() == man.markets, "S-1.claimsMarkets");
        _req(Settlement(payable(man.claims)).CONVERTER() == Markets(payable(man.markets)).CONVERTER(), "S-2.converter");
        _req(Settlement(payable(man.claims)).CONVERTER() == man.converter, "S-2.manifest");
        _req(Outcome(man.outcome).MARKETS() == man.markets, "O-1.markets");
        _req(Outcome(man.outcome).ADMIN() == man.admin, "O-1.admin");
        _req(Outcome(man.outcome).VOTING() == man.voting, "O-1.voting");
        // OO / WETH against the config; OUTCOME / MARKETS against @names
        UmaAdapter ua = UmaAdapter(payable(man.umaAdapter0));
        _req(ua.OO() == c.oo, "U-1.oo");
        _req(ua.WETH() == c.bondToken, "U-1.weth");
        _req(ua.OUTCOME() == man.outcome, "U-1.outcome");
        _req(ua.MARKETS() == man.markets, "U-1.markets");
        // Identifier (the whitelist half needs the mainnet IdentifierWhitelist; not possible locally)
        _req(ua.IDENTIFIER() == c.identifier, "U-2.identifier");
        // Minimum bond > 0; on mainnet LIVENESS == 7200 (an external clock)
        // Uses the config value, not `ua.WETH()`: with the expected value taken from the contract under test,
        // an adapter given the wrong token would pass this check along with that token.
        _req(IOoLike(ua.OO()).getMinimumBond(c.bondToken) > 0, "U-3.minBond");
        _req(ua.LIVENESS() == c.liveness, "U-3.liveness");
        // Upper bound on `LIVENESS`. A check that only compares against the config value
        // still passes when the config itself is wrong.
        // `OO` and `LIVENESS` cannot be changed within this version; if `LIVENESS` ≥ 72h the whole UMA path is
        // dead with no way to recover. So one wrong constructor argument permanently loses an outcome
        // determination path.
        //
        // Only the upper bound is checked, not a lower bound.
        _req(ua.LIVENESS() < 72 hours, "U-3.livenessUnder72h");
    }

    // ===== Group C: SovereignVoting, Staking =====

    /// `stakeVote` is set only for the split layout (unsplit passes `address(0)`).
    /// Why it is not in `Manifest`: that struct mirrors the 18 names frozen in the on-chain `manifest()`, and
    /// `StakeVote` is not among them. What is frozen is the write entry points; both of its non-view external
    /// functions fix their caller (revert if `msg.sender != VOTING` / `!= FUND`), so they are outside the
    /// frozen surface.
    /// Adding a field for it would make this struct diverge from the on-chain list.
    function checkC(Cfg memory c, Manifest memory man, address stakeVote) external view {
        SovereignVoting ct = SovereignVoting(man.voting);
        Staking st = Staking(man.staking);
        // The layout is derived from the manifest itself, not taken from the caller: split means
        // the global ledger and the staking contract are two addresses.
        bool split = man.staking != man.stakeLedger;
        // The `stakeVote` the caller passes must match the derived layout. Without this check the failure
        // would not be a missed check but the wrong branch passing everything: with the layout wrong, every
        // check below tests the other layout.
        _req(split == (stakeVote != address(0)), "C-1.layoutArg");
        if (split) {
            // In the split layout `SovereignVoting.STAKING()` is the vote ledger, not the fund ledger.
            // SovereignVoting uses it for one thing, `setVoteEscrow`, which after the split is
            // `StakeVote.setVoteEscrow`.
            // Compares against the expected address supplied by the deployment side, not read back from
            // `StakeFund.VOTE()`: reading it back would pass when both sides are wrong together.
            _req(ct.STAKING() == stakeVote, "C-1.stakingIsVote");
            // Not a repeat of the check above: that one pins "is the vote ledger", this one pins "is not the
            // fund ledger". The likely miswiring is exactly "set to the fund ledger":
            // if `stakeVote` were ever passed the fund ledger's address, the check above would pass and this
            // one would fail.
            _req(ct.STAKING() != man.staking, "C-1.voteIsNotFund");
        } else {
            _req(ct.STAKING() == man.staking, "C-1.staking");
        }
        _req(ct.OUTCOME() == man.outcome, "C-1.outcome");
        // Second hop of the only vote-escrow chain `SovereignVoting -> StakeVote -> StakeFund`: the two
        // pointers authenticate each other.
        // Write access to the fund ledger rests entirely on the `VOTE` address
        // (`if (msg.sender != VOTE) revert OnlyVoting();` in `StakeFund._onlyEscrowCaller`),
        // and every read path of `StakeVote` uses `FUND` as its only data source (`extsloadMany`).
        // Both are constructor arguments with no check at construction. `C-1.stakingIsVote` pins only the end
        // pointing to the vote ledger; the end pointing out of it (`StakeVote.FUND()`) is checked by this group.
        //
        // Why this group comes before the start-time check: these checks overlap closely, and whichever comes
        // first fails first. Placing them here gives each of the two a positive control that fails it alone
        // (placed after the split cross-pointer group, `C-6.ledgerStaking` would fail first and this group
        // could never be exercised on its own check).
        if (split) {
            _req(StakeFund(man.staking).VOTE() == stakeVote, "C-7.fundVote");
            // -- The vote ledger's two scalars --
            // U0 must be equal in SovereignVoting, StakingBase and StakeVote; MINTER_INDEX in two places.
            // `C-2.origin` pins SovereignVoting against `man.staking`, `C-6.ledgerOrigin` the global ledger
            // against `man.staking`, `C-4.origin` SovereignVoting against the config, and `C-5.minter` uses only
            // `man.staking`'s. The vote ledger's copies are pinned by the two checks below.
            //
            // Why it matters: `StakeVote` itself only runs `Windows.checkPeriod(u0_)` (a range check) and does
            // not check that it agrees with the others. Aligned period boundaries are what make the 30-day
            // lock/boost windows hold; if the three disagree, the window derivation on the vote-ledger side
            // breaks and no check fails.
            //
            // Why before `voteFund`: same reason as for the split cross-pointer group below. The positive
            // control for each of these two is "swap in a fund-ledger clone that differs only in u0 (or
            // minterIndex)", and `voteFund` fails first on any replacement of `man.staking`, so placed after it
            // these two could never be exercised.
            _req(StakeVote(stakeVote).U0() == st.ORIGIN(), "C-7.voteOrigin");
            _req(uint256(StakeVote(stakeVote).MINTER_INDEX()) == uint256(st.MINTER_INDEX()), "C-7.voteMinterIndex");
            _req(StakeVote(stakeVote).FUND() == man.staking, "C-7.voteFund");
        }
        // SovereignVoting and Staking have the same start time.
        // `u0` is passed separately to each constructor and may disagree.
        _req(ct.ORIGIN() == st.ORIGIN(), "C-2.origin");
        _req(st.VOTING() == man.voting, "C-3.voting");
        _req(st.TOKEN() == man.token, "C-3.token");
        _req(Staking(man.stakeLedger).CONVERTER() == man.converter, "C-3.converter");
        // `u0` is a real parameter; the config value and the on-chain value may disagree.
        _req(ct.ORIGIN() == c.u0, "C-4.origin");
        (address mk,) = Token(man.token).minterAt(uint256(st.MINTER_INDEX()));
        _req(mk == man.markets, "C-5.minter");

        // Cross-pointers that exist only in the split layout. Unsplit they reduce to
        // `@stakeLedger == @staking`, which `checkQ` checks; not repeated here.
        if (split) {
            // Global ledger → fund ledger (one half of a cycle; the cycle is broken by two precomputed
            // addresses, and getting one wrong gives two contracts each pointing at a third address, each of
            // which looks right on its own)
            //
            // The order of these two checks is deliberate. `StakeVote.FUND()` and `StakeFund.LEDGER()` are both
            // immutable and both point at the real contracts, so replacing one manifest address breaks several
            // checks at once and whichever comes first fails. With `ledgerStaking` before `fundLedger`, each has
            // a test that fails it alone: the former via a cloned global ledger with the wrong `staking`, the
            // latter via a cloned global ledger with everything right (the clone passes the former, but the
            // fund ledger's `LEDGER` points at the original). In the opposite order the latter could never be
            // exercised.
            _req(StakeLedger(man.stakeLedger).STAKING() == man.staking, "C-6.ledgerStaking");
            // Fund ledger → global ledger. The `StakeFund.VOTE()` check is in the vote-escrow chain group above
            // (it pairs with `StakeVote.FUND()`; keeping them apart would put one fact in two places to update).
            _req(StakeFund(man.staking).LEDGER() == man.stakeLedger, "C-6.fundLedger");
            // The global ledger's own four constructor arguments (`STAKING` is checked above)
            _req(Staking(man.stakeLedger).VOTING() == man.voting, "C-6.ledgerVoting");
            _req(Staking(man.stakeLedger).TOKEN() == st.TOKEN(), "C-6.ledgerToken");
            _req(Staking(man.stakeLedger).ORIGIN() == st.ORIGIN(), "C-6.ledgerOrigin");
            // There is also `Markets.STAKING() == Converter.STAKING() == @stakeLedger`:
            // the former is checked in `checkK`, the latter by `V-1.staking`.
            // Not repeated a third time; that would put one fact in three places to update.
        }
    }

    // ===== Groups V / P: Converter, PriceOracle =====

    function checkV(Cfg memory c, Manifest memory man) external view {
        Converter cv = Converter(payable(man.converter));
        _req(cv.MARKETS() == man.markets, "V-1.markets");
        _req(cv.STAKING() == man.stakeLedger, "V-1.staking");
        // PSM variant. "PSM == MCD_LITE_PSM_USDC_A in Chainlog" needs the mainnet Chainlog; skipped locally.
        _req(cv.PSM() == c.psm, "V-2.psm");
        _req(IPsmLike(cv.PSM()).gem() == cv.USDC(), "V-2.gem");
        _req(IPsmLike(cv.PSM()).dai() == cv.DAI(), "V-2.dai");
        _req(cv.TO18() == IPsmLike(cv.PSM()).to18ConversionFactor(), "V-2.to18");
        _req(cv.POCKET() == IPsmLike(cv.PSM()).pocket(), "V-2.pocket");
        // Name mapping: Converter calls them DAI / WETH, Markets calls them STABLE / ETHLIKE
        // (so "read only the same-named getter" does not apply here)
        _req(cv.DAI() == Markets(payable(man.markets)).STABLE(), "V-2.daiIsStable");
        _req(cv.WETH() == Markets(payable(man.markets)).ETHLIKE(), "V-2.wethIsEthlike");
        _req(IBal(cv.DAI()).allowance(man.converter, cv.PSM()) == type(uint256).max, "V-2.daiAllowance");
        _req(IBal(cv.USDC()).allowance(man.converter, cv.PSM()) == type(uint256).max, "V-2.usdcAllowance");
        _req(Markets(payable(man.markets)).NATIVE_WRAP() == true, "V-2.nativeWrap"); // literal
        // Seed ≥ 1 wei. A missing seed counts as a failure:
        // in the local batch deploy the script transfers the seed itself, so a failed transfer is a script bug;
        // there is no "operations will top it up later".
        _req(IBal(cv.DAI()).balanceOf(man.converter) >= 1, "V-3.daiSeed");
        _req(IBal(cv.WETH()).balanceOf(man.converter) >= 1, "V-3.wethSeed");
        PriceOracle o = PriceOracle(man.oracle);
        _req(o.FEED() == c.feed, "P-1.feed");
        _req(o.POOL() == c.pool, "P-1.pool");
        _req(o.POOL_ETH_TOKEN() == c.poolEthToken, "P-1.poolEthToken");
        _req(uint256(o.TWAP_WINDOW()) == uint256(c.twapWindow), "P-1.twapWindow");
        _req(o.MAX_STALENESS() == c.maxStaleness, "P-1.maxStaleness");
        _req(Markets(payable(man.markets)).ORACLE() == man.oracle, "P-1.marketsOracle");
        // The constructor checks only the first two; it never touches observe, so a pool without enough
        // observations still deploys
        _req(
            o.POOL_ETH_TOKEN() == IPoolLike(o.POOL()).token0() || o.POOL_ETH_TOKEN() == IPoolLike(o.POOL()).token1(),
            "P-2.inPool"
        );
        _req(IBal(o.POOL_ETH_TOKEN()).decimals() == 18, "P-2.decimals");
        uint32[] memory secs = new uint32[](2);
        secs[0] = o.TWAP_WINDOW();
        secs[1] = 0;
        IPoolLike(o.POOL()).observe(secs);
        // At deploy both sources are OK(0)
        (uint8 su, uint8 sc,,) = o.sourceStatus();
        _req(su == 0, "P-3.uni");
        _req(sc == 0, "P-3.chainlink");
    }

    // ===== Group Q: Lens =====

    /// The expected name list is written as literals,
    /// not taken from the `NAME_*` constants in `UnrigTypes.sol`: those are the other half of what is under
    /// test, and using them as expected values would be self-confirming.
    function specNames() public pure returns (bytes32[18] memory n) {
        n[0] = "token";
        n[1] = "admin";
        n[2] = "markets";
        n[3] = "factory";
        n[4] = "settlement";
        n[5] = "claims";
        n[6] = "outcome";
        n[7] = "voting";
        n[8] = "staking";
        n[9] = "stakeLedger";
        n[10] = "oracle";
        n[11] = "converter";
        n[12] = "umaAdapter0";
        n[13] = "lens";
        n[14] = "lens.markets";
        n[15] = "lens.stake";
        n[16] = "earlyRewards";
        n[17] = "ecosystemFund";
    }

    function checkQ(Cfg memory c, Manifest memory man) external view {
        (uint32 mi, Entry[] memory es) = Lens(man.lens).manifest();
        bytes32[18] memory want = specNames();
        // Exactly 18 names, equal position by position, and no math
        _req(es.length == 18, "Q-1.length");
        _req(mi == c.minterIndex, "Q-1.minterIndex");
        for (uint256 i = 0; i < 18; ++i) {
            _req(es[i].name == want[i], "Q-1.name");
            _req(es[i].name != bytes32("math"), "Q-1.noMath");
            _req(es[i].a != address(0), "Q-1.nonZero");
        }
        // Each name's address equals the manifest's
        _req(es[0].a == man.token, "Q-2.token");
        _req(es[1].a == man.admin, "Q-2.admin");
        _req(es[2].a == man.markets, "Q-2.markets");
        _req(es[3].a == man.factory, "Q-2.factory");
        _req(es[4].a == man.settlement, "Q-2.settlement");
        _req(es[5].a == man.claims, "Q-2.claims");
        _req(es[6].a == man.outcome, "Q-2.outcome");
        _req(es[7].a == man.voting, "Q-2.voting");
        _req(es[8].a == man.staking, "Q-2.staking");
        _req(es[9].a == man.stakeLedger, "Q-2.stakeLedger");
        _req(es[10].a == man.oracle, "Q-2.oracle");
        _req(es[11].a == man.converter, "Q-2.converter");
        _req(es[12].a == man.umaAdapter0, "Q-2.umaAdapter0");
        _req(es[13].a == man.lens, "Q-2.lens");
        _req(es[14].a == man.lensMarkets, "Q-2.lensMarkets");
        _req(es[15].a == man.lensStake, "Q-2.lensStake");
        _req(es[16].a == man.earlyRewards, "Q-2.earlyRewards");
        _req(es[17].a == man.ecosystemFund, "Q-2.ecosystemFund");
        // Reverse direction: @markets is the minter at Token.minterAt(MINTER_INDEX)
        (address mk,) = Token(es[0].a).minterAt(uint256(mi));
        _req(mk == es[2].a, "Q-2.minterIsMarkets");
        // Layout-dependent checks. The layout is derived from the manifest itself (as in `checkC`):
        // staking is split iff the global ledger and the staking contract are two addresses; Lens is split iff
        // the sub-Lenses have their own addresses.
        bool splitStake = es[9].a != es[8].a;
        bool splitLens = es[14].a != es[13].a || es[15].a != es[13].a;
        // `claims == settlement` holds in both layouts: `Claims` is not split out, so this check has no layout
        // condition.
        _req(es[5].a == es[4].a, "Q-3.claimsIsSettlement");
        if (!splitStake) {
            _req(es[9].a == es[8].a, "Q-3.ledgerIsStaking");
        } else {
            // Split layout: both must have code. Checking only "not equal" is not enough:
            // an address with no code also satisfies it, and such a manifest only blows up on the first call.
            _req(es[8].a.code.length != 0, "Q-3.stakingHasCode");
            _req(es[9].a.code.length != 0, "Q-3.ledgerHasCode");
        }
        if (!splitLens) {
            _req(es[14].a == es[13].a, "Q-3.lensMarketsIsLens");
            _req(es[15].a == es[13].a, "Q-3.lensStakeIsLens");
        } else {
            // "Equals `@lens`, or is the LensMarkets / LensStake deployed in this batch".
            // The "deployed in this batch" half is already guaranteed by "each equals the manifest" plus "every
            // manifest address is precomputed from this batch's nonces"; what is left is "all three distinct and
            // with code".
            _req(es[14].a != es[13].a, "Q-3.lensMarketsSplit");
            _req(es[15].a != es[13].a, "Q-3.lensStakeSplit");
            _req(es[14].a != es[15].a, "Q-3.lensSubsDiffer");
            _req(es[14].a.code.length != 0, "Q-3.lensMarketsHasCode");
            _req(es[15].a.code.length != 0, "Q-3.lensStakeHasCode");
            // LensStake's four wiring addresses each equal the manifest. Its constructor only checks
            // `STAKING.VOTING() == voting_` and `vote_ != 0`, so addresses of the same type wired to the wrong
            // slot (say markets_ given admin) still deploy; only this check catches that.
            LensStake ls = LensStake(es[15].a);
            _req(ls.MARKETS() == man.markets, "Q-4.lensStakeMarkets");
            _req(ls.VOTING() == man.voting, "Q-4.lensStakeVoting");
            _req(ls.STAKING() == man.staking, "Q-4.lensStakeStaking");
            _req(ls.STAKE_LEDGER() == man.stakeLedger, "Q-4.lensStakeLedger");
        }
        _req(es[13].a == man.lens, "Q-3.lensIsSelf");
    }

    // ===== Group E: Early Rewards, Ecosystem Fund (expected values are literals or from the config) =====

    function checkE(Cfg memory c, Manifest memory man) external view {
        EarlyRewards er = EarlyRewards(man.earlyRewards);
        _req(man.earlyRewards.code.length != 0, "E-1.earlyHasCode");
        _req(er.TOKEN() == man.token, "E-1.earlyToken");
        _req(er.CAP() == 5_000_000_000e18, "E-2.cap");
        _req(er.STAGE_MINT() == 1_000_000_000e18, "E-2.stageMint");
        _req(er.MULTIPLIER_NUM() == 625 && er.MULTIPLIER_DEN() == 100, "E-2.multiplier");
        _req(er.UNLOCK_MONTHS() == 12, "E-2.unlockMonths");
        _req(er.MONTH() == 30 days, "E-2.month");
        _req(er.allocated() == 0 && er.credited() == 0 && er.claimedTotal() == 0, "E-3.earlyEmpty");
        _req(er.stageEndAt() == 0, "E-3.stageRunning");

        EcosystemFund f = EcosystemFund(payable(man.ecosystemFund));
        _req(man.ecosystemFund.code.length != 0, "E-4.fundHasCode");
        _req(f.TOKEN() == man.token, "E-4.fundToken");
        _req(f.OPERATOR() == c.fundOperator, "E-4.operator");
        _req(f.OPERATOR() != address(0), "E-4.operatorNonZero");
        // The fund operator is a dedicated multisig, distinct from every other role.
        // The other four were each checked equal to the chain in T-1 and group A; here the on-chain OPERATOR
        // is compared against them
        _req(f.OPERATOR() != c.tokenOwner, "E-4.opNotTokenOwner");
        _req(f.OPERATOR() != c.adminOwner, "E-4.opNotAdminOwner");
        _req(f.OPERATOR() != c.treasury, "E-4.opNotTreasury");
        _req(f.OPERATOR() != c.team, "E-4.opNotTeam");
        // The fund stakes into the fund ledger (stake / unstake are on it) and votes in SovereignVoting
        _req(f.STAKING() == man.staking, "E-4.staking");
        _req(f.VOTING() == man.voting, "E-4.voting");
        _req(uint256(f.START()) == c.fundDeployTs, "E-4.start");
        // On-chain against on-chain: the fund is deployed after Token (also fails if the two config items are
        // swapped)
        (, uint40 e0) = Token(man.token).minterAt(0);
        _req(uint256(f.START()) >= uint256(e0), "E-4.startAfterToken");
        _req(f.TOTAL() == 2_500_000_000e18, "E-5.total");
        _req(f.MONTHLY() == 100_000_000e18, "E-5.monthly");
        _req(f.MONTHS() == 25, "E-5.months");
        _req(f.MONTH() == 30 days, "E-5.month");
        // The first 100M tranche is released at deploy; none of it used yet
        _req(f.released() == 100_000_000e18, "E-6.releasedAtStart");
        _req(f.withdrawn() == 0 && f.staked() == 0, "E-6.unused");
        _req(Token(man.token).balanceOf(man.ecosystemFund) == 2_500_000_000e18, "E-6.balance");
        _req(man.ecosystemFund != man.earlyRewards, "E-7.distinct");
    }
}
