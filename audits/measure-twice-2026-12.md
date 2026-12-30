# Unrig Protocol v1.0.0 — Security Audit Report

**Auditor:** Measure Twice
**Date:** December 2026
**Commit:** tag `v1.0.0`
**Network:** Ethereum mainnet (deployed 14 December 2026)

## 1. Executive summary

Measure Twice reviewed the smart contracts of Unrig Protocol v1.0.0: the 18 contracts deployed on Ethereum mainnet
and `MarketMath`, which `MarketsSplit` deploys from its constructor. The review covered successive revisions of the
code from October to December 2026 and ended with a verification of the deployed bytecode.

| ID | Title | Severity | Status |
|---|---|---|---|
| MT-01 | Boost rewards not credited when an account is settled twice in the same second | High | Fixed |
| MT-02 | Global staking ledger cannot catch up after years without any staking-side transaction | Low | Acknowledged |
| MT-03 | Dust over-credit when a slow-path account is settled in the exact second its boost window ends | Low | Mitigated by deployment parameter |
| MT-04 | "Total entitlement" views under-report | Low (view only) | Acknowledged |
| MT-05 | Two display differences in the staking lens | Low (view only) | Acknowledged |
| O-1 | Clipped boost is re-injected at a time the account can choose | Observation | Documented |

- The only high-severity issue, MT-01, was fixed before release and the fix was re-reviewed.
- The remaining four low-severity findings do not put user funds at risk under realistic conditions; MT-04 and MT-05
  affect read-only views only. All are documented in [`docs/known-issues.md`](../docs/known-issues.md), section 9.
- No other unresolved security issue was identified.
- The runtime code at every deployed address is identical to the audited build (section 7).

Sections 5 and 6 set out the trust assumptions and the limits of this review and should be read with this summary.

### Review overview

| | |
|---|---|
| Review period | October – December 2026 |
| Revisions reviewed | every revision from October 2026 to the release, each with a differential review |
| Candidate issues | every candidate that could affect fund safety or function was investigated to a conclusion |
| Confirmed findings | 1 High (fixed), 4 Low, 1 Observation |
| Reproducing tests | MT-01 to MT-04 and O-1; MT-05 (view only) was derived from the code |
| Repository test suite at `v1.0.0` | 1,460 tests in 135 suites, all passing (Foundry 1.8.1) |
| Mainnet-fork scenarios | four end-to-end market flows against the real external contracts; five UMA dispute outcomes |
| Post-deployment checks | every one of the 32 checks passed; runtime code of all 19 contracts matches the audited build |
| Known-issues document | 118 documented behaviours, published with the source |

## 2. Scope

The contracts in `src/` that the README lists as deployed, with the libraries, interfaces and base contracts they
use, compiled with solc 0.8.26 (EVM version cancun):

Token, PriceOracle, Admin, Converter, MarketsSplit, MarketMath, MarketFactory, Settlement, Outcome, UmaAdapter,
SovereignVoting, StakeLedger, StakeFund, StakeVote, LensMarkets, LensStake, LensCore, EarlyRewards, EcosystemFund.

`MarketsSplit` and `MarketMath` are built with via-IR; the other 17 with the legacy pipeline. The audited build is
identified by the runtime-code hashes in Appendix A.

Out of scope:

- the single-contract layouts kept in `src/` for tests (`Markets`, `Staking`, `Lens`, `StakingSplit`) and the
  `_BuildCheck` contracts, which are not deployed;
- external protocols (UMA Optimistic Oracle V3 and its voting contract, Chainlink, Uniswap V3, the Maker LitePSM,
  WETH); the integration with them is in scope;
- economic and incentive design, gas optimisation and rounding dust that does not affect fund safety.

Between the audited build and `v1.0.0`, `src/` changed only in comments, formatting and internal names; the
bytecode, ABI and storage layout of all 19 contracts are identical.

## 3. Methodology

Areas reviewed:

- **Access control and privileged roles** — every owner entry point, immutable role addresses, the 168-hour minter
  delay and its revocation.
- **Fund flows and conservation** — buy-in, exit, settlement, claims, fees, referral and Early Rewards, checked for
  over-payment, stuck funds and rounding direction.
- **Oracle and external integrations** — UMA Optimistic Oracle V3 and voting, Chainlink, Uniswap V3 TWAP, Maker
  LitePSM, WETH, including stale, missing and disputed results.
- **Staking accounting** — global and per-account ledgers, boost, clipping and re-injection, vote escrow.
- **Timing and transaction ordering** — same-block and same-second interactions, period boundaries, front-running
  of settlement and voting.
- **Resource limits** — loops and catch-up work that could exceed the block gas limit, integer widths.
- **Deployment** — constructor parameters, contract wiring and on-chain bytecode.

Techniques:

- **Manual review** of the full code base against the whitepaper.
- **Proof of concept.** Candidate issues were confirmed or rejected with a test wherever a test could show the
  behaviour, and otherwise by derivation from the code, which this report states where it applies. Every confirmed
  finding and every fix was signed off by a second reviewer against the source.
- **Differential review** of every revision from October to December 2026, including the MT-01 fix (reviewed both as
  source and as the frozen build) and the final change before release, which removed the rule that a market's
  creator could not also be its promoter. The newly reachable path was tested for separate accounting, for
  conservation against the no-promoter case, and for the Early Rewards cap.
- **Mutation testing** of the test suite on a pre-release revision.
- **Staking reference model.** A per-account reference model of the staking ledger, with one key and with two
  overlapping keys, was compared with the contracts in 702 randomised scenarios; every account agreed within a
  tolerance of 1e-8.
- **Math library error bounds.** For `lnWad` and `expWad`, error bounds that hold for every input were derived with
  interval arithmetic at 800-bit precision and checked a second time: `lnWad` under-reports by less than 1.051676
  units of the last place and over-reports by at most 0.051652; `expWad` has a relative error of at most 2.7178e-20
  before its result is rounded down to a whole unit. The safety margins in the contracts (`EPS_LN = 2`; `EXP_REL_ERR
  = 1e6`, a relative margin of 1e-12) cover these bounds. The via-IR and legacy builds of these functions and of the
  exit-pricing step were compared on 11,000 inputs with identical results.
- **Mainnet fork integration** at block 26,627,092. The Optimistic Oracle address was confirmed through UMA's Finder;
  the minimum bond for WETH (0.11 WETH), the identifier `ASSERT_TRUTH2` and WETH as collateral were confirmed on
  UMA's whitelists; the Chainlink ETH/USD feed, the Uniswap V3 USDC/WETH 0.05% pool and the Maker LitePSM
  (`tin = tout = 0`) behaved as the contracts expect. All 18 contracts were deployed on the fork and four end-to-end
  flows were run against the real external contracts: a USDC market and a native-ETH market (creation, buy-in
  through the real PSM and WETH, report, settlement, claim and staking dividends), a market resolved through UMA, and
  a market whose UMA assertion was disputed.
- **UMA dispute resolution with the real contracts.** On the fork, disputed assertions were resolved by the real
  Optimistic Oracle and the real UMA voting contract in five scenarios: resolved true in time; resolved false;
  resolved true after the 120-hour deadline; no votes in two rounds, so the request stays pending; and resolved true
  in time but settled on UMA only after the deadline. The adapter handled each outcome as designed.
- **Deployment verification** of the mainnet deployment (section 7).

Severity is impact times likelihood. Impact is what an affected user can lose; likelihood takes into account who can
trigger the condition and what it requires.

## 4. Findings

### MT-01 — Boost rewards not credited when an account is settled twice in the same second

**Severity: High. Status: fixed.**

- **Where.** `StakingPersonal._settle`, on the slow path (`_slow`, `_points`).
- **Condition.** All three: an account has already been settled in the current second; a later write in the same
  second lowers the denominator (for example, someone else unstakes) so the accumulator jumps; the account's boost
  is in the overflow state and takes the slow path.
- **Effect.** The 99x part of the boost for that jump was neither credited to accounts that voted correctly nor
  recycled; it stayed in the contract permanently. The 1x part was credited as usual. Nobody could withdraw the
  amount, nothing was over-paid and nothing was blocked. A third party could cause it without the victim doing
  anything, in one transaction: call `classifyBallots` for the victim, unstake, call `classifyBallots` for the
  victim again. The third party gained nothing. Amounts are small in normal use and grow if a large staker unstakes
  almost everything in the same second.
- **Fix.** The slow path now credits boost over a zero-length span in the same second, using the same strict
  bounds as the fast path. When settlement stops on such a span, `_settle` reports that it stopped, and stake,
  unstake and new or raised vote commits revert with `ClassifyFirst` until the account's ballots are classified,
  by the call itself if its budget suffices or by anyone. Without this, the pending jump would later be credited
  against a changed stake.
- **Verification.** 26 test cases in four suites (18 new); 19 fail on the code before the fix and all pass after.
  A conservation test shows 19,800 wei stuck before the fix and 0 after. Removing any part of the fix makes tests
  fail. Storage layout and ABI are unchanged. The regression tests are in `test/audit/measure-twice-2026-12/`.

### MT-02 — Global staking ledger cannot catch up after years without any staking-side transaction

**Severity: Low. Status: acknowledged.**

- **What.** The tail of the global staking ledger is brought up to date in one transaction and cannot be split
  across several. If no staking-side transaction happens for a very long time while dividend records keep being
  written, the work to catch up grows by about 7,500 gas per idle day at first and by about 11,000 near the limit.
  After about 1,800 days (about five years) it no longer fits in one transaction.
- **Effect past that point.** Every entry that first synchronises the global ledger reverts: stake, unstake of
  principal, reward claims, ballot classification and new or raised Sovereign Voting commits.
- **Condition.** No staking-side transaction from anyone in this protocol version for about five years. `inject` is
  permissionless, so anyone can create one dividend record per asset per day with 1 wei; an attacker cannot speed
  this up (several injections of an asset in a day make one record) and cannot stop anyone else from resetting it.
- **Mitigation.** Before the limit is reached, anyone can bring the ledger up to date: first `advance` for the period
  boundaries that are waiting (33 at most), then one call to `classifyBallots` for an address without voting history (any
  count, including 0). With 33 boundaries waiting, one call alone no longer fits from about 1,280 idle days on, and earlier
  for an account with a long voting history (known issues, 5.6).
- **Why Low.** Impact critical, likelihood extremely low: it needs years in which nobody touches staking, and anyone can
  prevent it (see Mitigation).
- **Verification.** Reproduced by a gas test that advances the ledger day by day up to the limit.

### MT-03 — Dust over-credit when a slow-path account is settled in the exact second its boost window ends

**Severity: Low. Status: mitigated on Ethereum mainnet by a deployment parameter.**

- **Where.** `StakingPersonal._slow`, where the last segment uses the current accumulator when it ends at the
  current timestamp.
- **Condition.** An account on the slow path (boost plus locked amount above its stake) is settled in the exact
  second one of its keys' windows ends. `classifyBallots` is permissionless, so anyone can settle another account
  in that second.
- **Effect.** The accumulator step that follows the end of the window is credited with boost weight: 7e6 to about 1e11
  wei per occurrence in tests, at most about 1.5e16 wei (0.015 DAI or WETH) per day per asset for all accounts
  together. If the reward balance is drawn down to the last wei, the last claimant's claim reverts with
  `RewardExceedsCredited` until anyone adds the missing dust and calls `inject`. No way to profit was found.
- **Mitigation.** Period boundaries are `u0 + k * 86400`. Mainnet block timestamps are congruent to 11 modulo 12.
  With `u0` a multiple of 12, no mainnet block can carry a boundary timestamp. This still holds if the slot time
  is changed once, to 8, 6, 4, 3 or 2 seconds, but not at 1 second, and only on Ethereum mainnet; after several
  changes it depends on when they take effect. Neither the contracts nor the deployment verifier checks `u0` modulo
  12; the deployed `u0` is 0, a multiple of 12.
- **Verification.** A test settles in the window-end second and observes the over-credit; settling one second
  later removes it.

### MT-04 — "Total entitlement" views under-report

**Severity: Low, view only. Status: acknowledged.**

- **Where.** `Settlement.entitlementOf`, `LensMarkets.claimBreakdown` (which forwards it) and `referralItems`.
- **What.** Positions bought through a promoter are not counted: a winner holding only such positions is shown 0,
  and a winner holding both kinds is shown only the directly bought part. In a market with promoters, creator and
  promoter fees are shown as 0 until every option that was bought has been finalised.
- **Effect.** No funds are affected. `claim` does not read these views; among the deployed contracts only the read-only
  `LensMarkets` calls `entitlementOf`. `previewClaim` returns the correct amounts.
- **Recommendation.** Front ends and indexers should show claimable amounts from `previewClaim`, passing for each
  promoter address in the buy-in events its id (`Admin.promoterId`).
- **Verification.** Tests for `entitlementOf` and `claimBreakdown`; the `referralItems` case was derived from the
  code.

### MT-05 — Two display differences in the staking lens

**Severity: Low, view only. Status: acknowledged.**

- **Window width.** `LensStake` uses a width of 34 periods where `StakeVote` uses 35. For extreme accounts the
  preview can leave out one key that is still locked.
- **`used`.** `LensStake` takes `used` from a value that is reduced only once a key is ready, while `StakeVote`
  reduces the real allowance unconditionally. With a key not yet ready and a correct vote already cast, the
  displayed `used` is too high.
- **Effect.** Display only. The allowance that `StakeVote` enforces is correct. Both were derived from the code.

### O-1 — Clipped boost is re-injected at a time the account can choose

**Observation.**

When mis-voted or unrevealed amounts leave an account too little stake for its boost, the boost is clipped, and the
dividends of the clipped part are re-injected when the account stakes, unstakes, commits to a vote or raises a
commit, or, after the windows of all the keys it has voted under end (including keys whose ballots were withdrawn),
when anyone settles it; they are distributed again from the next period boundary. While windows are open they are
distributed at boosted weights, so a larger part goes to accounts with boost, and the account choosing the moment
can shift part of the dividends from stakers without boost to accounts with boost, itself included. The re-injected
amount is bounded by what the account had clipped, principal is never touched and the total is conserved. In
randomised tests (401 scenarios) and targeted tests, an account acting alone whose stake covered its boost and its
mis-voted amounts never received more by unstaking in order to trigger re-injection than by not unstaking. An
account whose boost is already clipped by its own mis-voted or unrevealed amounts can, acting alone, receive more
by staking or unstaking as little as 1 wei, once or repeatedly, while a window is open than by not doing so, and
stakers without boost then receive less; how much depends on the situation (in tests with one such transaction a
day the account received between 2% and 18% more, and in one constructed example a staker without boost received
about 16% less than if the clipped account had not triggered the re-injection; these figures are examples, not
limits). Together with a second account of the same person that holds an unused boost, and a boost that the person
holds while the re-injected amount is distributed, the person can receive more, and a staker without boost less,
than if the clipped account had not unstaked. The whitepaper does not describe this behaviour, so it is documented
in the known-issues list.

## 5. Trust assumptions

- **The token owner can register a new minter.** A registration takes effect after 168 hours. An effective minter
  can mint outside market settlement, up to the remaining market-mint allowance (42.5 billion in total), and can
  account Early Rewards without a market mint, up to the part of their 5 billion allowance not yet accounted. This
  is an administrative operation described in the whitepaper. Registrations are public, with events; a pending
  registration can be revoked, but only the most recent one.
- **The owners have three entry points in total:** `Admin.setNewMarketsStopped`, `UnrigMintLedger.registerMinter`
  and `revokePendingMinter`. Owner, treasury, team and the Ecosystem Fund operator are immutable. The contracts are
  not upgradeable.
- **Deployment parameters.** The contracts check little about their constructor arguments. Correct external
  addresses and parameters are established by the deployment check in section 7.
- **Sovereign Voting has no quorum,** and a closing challenge can prevent the local record from being frozen.
  Together these mean that in a market nobody else votes on, a single voter can decide the outcome. This is a
  documented design decision (known issues, section 2).

## 6. Limitations

- The staking reference model covers one key and two overlapping keys. Three or more overlapping keys, stop points
  during classification, and re-injection triggered by vote commits are not in the model.
- Of the math library, only `lnWad` and `expWad` have error bounds for all inputs. The other functions used are
  unmodified from Solady and were not reviewed line by line.
- The truncation points of two narrow integer types in the market ledger were derived analytically and not tested;
  reaching them needs a market lasting more than 30,000 years.
- The UMA tests show that the adapter handles every result the real contracts can return; they cannot show how UMA
  token holders will vote.
- Coexistence with a future second protocol version was tested only with local fixtures.
- Candidate issues in out-of-scope categories (economic design, gas, dust, deployment parameters) were classified
  from a summary of their attack steps and not investigated individually.
- No formal verification was performed.

## 7. Deployment verification

The 18 contracts were deployed on Ethereum mainnet on 14 December 2026 in blocks 26,628,439 to 26,628,460, in 18
transactions that all succeeded, using 44,345,113 gas. The deployment scripts had been rehearsed repeatedly on
mainnet forks beforehand, including with the final parameters and the deployer's real balance.

After deployment the check script was run against mainnet:

- the runtime code at each of the 19 addresses equals the audited build with `immutable` regions masked
  (Appendix A);
- the nine groups of the deployment verifier (`test/base/DeployCheck.sol`) pass: deployment batch; token; admin;
  markets and market factory; settlement, outcome and UMA adapter; Sovereign Voting and staking, including the period
  origins; Converter and price oracle; lens contracts; Early Rewards and Ecosystem Fund;
- every one of the 32 checks passed. The check was run twice: right after deployment, 31 passed and only the
  Converter seed check was pending, as the seeds had not yet been placed; after seeding, the seed check passed and
  the only failure was the deployer-nonce check, because the deployer had sent one further transaction (moving its
  remaining ETH) after the 18 deployments;
- read back from the chain: new-market creation is stopped, the market count is 0, the total supply is
  2.5 billion $UNRIG and all of it is held by the Ecosystem Fund contract.

Anyone can repeat the comparison: build the artifacts from the tagged source with solc 0.8.26 and compare them
with the code at the addresses in Appendix B.

## 8. Disclaimer

This report reflects the code at tag `v1.0.0` and the mainnet deployment listed in Appendix B as of December 2026.
It is not a guarantee that the contracts are free of defects, and it is not investment advice. Security review
reduces risk but cannot eliminate it; users should consider the trust assumptions in section 5 and the limitations
in section 6.

## Appendix A — Audited build artifacts

SHA-256 of the runtime code as it appears in the build artifact (with `immutable` regions zero). On-chain code has
these regions filled in, so it must be masked before hashing.

| Nonce | Contract | Build | Runtime bytes | Runtime SHA-256 |
|---|---|---|---|---|
| 0 | Token | legacy | 6281 | `8da69cef4702cd1f469ff4fc0fa14dbaf6b75967b4581fce7ecc27e2624ca69c` |
| 1 | PriceOracle | legacy | 2803 | `f41f68203e56dd090bc481d893f1b8e7fc7d3d49a0d20c7234fdcd1377c19c0e` |
| 2 | Admin | legacy | 1150 | `c88bd1b83764420d046cdd4be1811b60d5427b78b3a24e896d1a0569582c8843` |
| 3 | Converter | legacy | 8777 | `566bebb3fb2e80f045f4c417af72d90950b2abc30f56eaf7cecd6cdde1cb3a67` |
| 4 | MarketsSplit | via-IR | 21556 | `75afb2f42dcc85cd39d8ad8444a64dea3bc63dfb5bc197d50d006fa0a5e60f2f` |
| – | MarketMath | via-IR | 1141 | `48506106eb75f2567c1d7d480b1844caa8a165be33ff79567d844c06b13618bc` |
| 5 | MarketFactory | legacy | 5825 | `e03bbd6cacfb769613ccb098dc93e2e77f342ee737666f2db9d82d5e22ee477d` |
| 6 | Settlement | legacy | 20177 | `622cc5c9b577cfcf39bb499098c8c41d51ce2f5380b45c5f9170cad339ccf9e7` |
| 7 | Outcome | legacy | 9826 | `a99c5275398b3796344758b921ed8068febc19ef51e7396903cc60dc173b0d72` |
| 8 | UmaAdapter | legacy | 9506 | `0890d24bca77cf53df3c1e5b583f73ea066ab63289a622284b890c8e73cf1192` |
| 9 | SovereignVoting | legacy | 8749 | `1593416b519d067c8adbca22f3411099bb3bc5fcf80d8a1afdc81af3d4cc9cb2` |
| 10 | StakeLedger | legacy | 16743 | `baa80446d89b44b45f2f006987de94ed559859e7606df14582513a66c0ff9ac8` |
| 11 | StakeFund | legacy | 22050 | `7d5692b8d7fa2e23fcaaa70e6c3cf0cade1c7752843ee52a3e145ae6b570b390` |
| 12 | StakeVote | legacy | 6061 | `33ba205fa28972596b32a188a86f5e5f3a75740ef046b057261c5a39972d0e34` |
| 13 | LensMarkets | legacy | 19369 | `51c56e3e645453160c07a44cd8f51330c4c068116f4d823bfb2782c55923f3aa` |
| 14 | LensStake | legacy | 16539 | `ac132c6b807788e7936d17309d885359a0f06606d0433b54459e34c048227ff8` |
| 15 | LensCore | legacy | 12659 | `9356ecad700bc128b30f2fa830f479ef94aed5d6db5b1813796e0f1793bf551d` |
| 16 | EarlyRewards | legacy | 3569 | `4f2a5213b53d7b91e1aef5d14ae3a357bd4f66bfa77975b89cf40491e1518e52` |
| 17 | EcosystemFund | legacy | 5811 | `14b60bdc18e08bd0e96283d6b6ce48f06da82547d3c4a8a02b45ce0341895142` |

## Appendix B — Mainnet addresses

| Nonce | Contract | Address |
|---|---|---|
| 0 | Token | `0x5cD4a038d230889f90990f8ef0b3B73F29A1c522` |
| 1 | PriceOracle | `0xcD230C203bCe0Da722817dBe0477a5b6F0397146` |
| 2 | Admin | `0x754B78A2478DD1f963eF1906928ef2e4A612089e` |
| 3 | Converter | `0xC33dfE37C50d0B4dB7baD326523bF546EC8e9D02` |
| 4 | MarketsSplit | `0x7a795887c5E411f9E7b1AE5996AB2dbf6748b929` |
| – | MarketMath | `0xd0133338390799D826Eb320549C530188a7E1fdB` |
| 5 | MarketFactory | `0x280005994464EdACbf867f1379281f337981bcCC` |
| 6 | Settlement | `0xb7F5bE5D158A043Fd381fEd59046233210B05683` |
| 7 | Outcome | `0xbF4cA30782c15988df2ebe74D1c0DE8018555E24` |
| 8 | UmaAdapter | `0x30b24eC1B5B1A372d4dDe4CF594f2FF94063E214` |
| 9 | SovereignVoting | `0x83F5e47FdD8Ff26c3FA43bc88A8CeF631CcFff28` |
| 10 | StakeLedger | `0x06fd15514cE39fc20157aDd408A6fc05dF5000a2` |
| 11 | StakeFund | `0x54bF9e8D4BFE99cf68C3C0D3E596578e9CAb095F` |
| 12 | StakeVote | `0xeEE6A634646253Ed7f0Df8d90055469c9c99000D` |
| 13 | LensMarkets | `0x6f1aF202aA3c5041f78b2F9dc307059dcB013E47` |
| 14 | LensStake | `0x29a935436Bf916D0984e66A80A31ef834F451B99` |
| 15 | LensCore | `0xF003aBc2cb774F4211fdd5743bF44430da89862c` |
| 16 | EarlyRewards | `0xEFe2Cfe8BFf0168086BbdA97978126Bb2EB846b6` |
| 17 | EcosystemFund | `0xd55aD70908aDe7Bfb8Aa726f064f7FCde7E5aabC` |
