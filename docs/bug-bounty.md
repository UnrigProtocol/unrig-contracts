# Unrig Bug Bounty Program

These are the terms of the Unrig bug bounty. [SECURITY.md](../SECURITY.md) summarizes them; where the two differ,
this page applies. Reports are sent by email to security@unrig.io. Only reports sent to this address, with a
description of the issue, the impact claimed and a proof of concept, are eligible. We aim to acknowledge a report
within 48 hours and to give an initial assessment within 7 days.

## Overview

Unrig is a prediction market protocol on Ethereum. Its contracts are not upgradeable and cannot be paused; the only
switch stops the creation of new markets (known issues, 1.4). Market results are determined by local reporting, UMA
and Community Sovereign Voting. This program covers the v1.0.0 contracts deployed on Ethereum mainnet on
14 December 2026.

This page and the documents below are referred to as they stand at the last commit pushed to the `main` branch of
https://github.com/UnrigProtocol/unrig-contracts before the report time; the acknowledgement of a report names that
commit by its hash. A later change to this page or to these documents does not apply to that report.

- Whitepaper: `docs/whitepaper/whitepaper.md`. It is the design that the contracts implement.
- Known issues: `docs/known-issues.md`.
- Audit report: `audits/measure-twice-2026-12.md` (Measure Twice, December 2026).
- Source code: `src/` at tag `v1.0.0` (commit `f16914f6311b1834cca18139a1b1053eff6ec7e5`), unchanged on `main`.

The terms on this page decide what is eligible and at which level. Statements in the documents above about what is
a vulnerability, a bug or a finding, and the severity labels they use, do not decide whether a report is eligible
or at which level. Unrig may change or end this program by a commit to this page on `main`; reports received
earlier are judged under the page as it stood at their report time.

## Definitions

These terms have the following meanings throughout this page.

- **Report time**: the time at which the email that contains the PoC arrives at security@unrig.io; a report that is
  completed later counts from the email that completes it. Wherever this page says that a report is sent,
  submitted or received, or refers to the time of the report, it means the report time. A change to the
  whitepaper, the known issues or the audit report made after the first email that describes the issue arrived
  does not make that report ineligible if the report is completed within 14 days of that email.
- **User**: any address other than a deployed contract.
- **Theft**: an address obtains funds that a deployed contract held or was allowed to spend, or had credited or
  recorded for another address or for the protocol, and that the rules assign to that other address or to the
  protocol.
- **Freezing**: funds that a deployed contract holds, or has credited or recorded for an address, cannot be
  obtained by the address to which the rules assign them. An amount that no deployed contract holds and that was
  never credited, recorded or minted is not frozen; it falls under the Low impact. Freezing is permanent when no
  sequence of transactions by any address other than the attacker's releases the funds.
- **Normal operation** of a privileged role: the actions that section 1 of the known issues describes the role as
  taking for its purpose, such as lifting or setting the stop on new markets, registering a later version's
  minter, and the Ecosystem Fund operator's withdrawals, staking and voting.
- **Deployed contracts**: the 19 contracts listed under Assets in scope, at those addresses, as their runtime code
  executes on Ethereum mainnet.
- **Privileged roles**: the token owner, the Admin owner, the Ecosystem Fund operator, the treasury and team
  addresses (known issues, section 1), and any address that the token owner registers as a minter after deployment.
- **Ordinary user**: an address that holds none of the privileged roles and is not a deployed contract, such as an
  externally owned account or a contract that such an account deploys. It may call any function that any address
  may call, on the deployed contracts or on other contracts on Ethereum mainnet (for example UMA, Uniswap or a
  flash-loan provider), with inputs of its own choosing.
- **Rules**: the mechanisms that the whitepaper specifies (formulas, amounts, shares, time windows and conditions),
  as the known issues qualify them. The rules are not defined by what the deployed code does. Examples, approximate
  figures and summary statements in the whitepaper or the known issues describe the effect of the rules and are not
  rules themselves. Comments, NatSpec, errors, events, gas figures and the results of read-only functions do not
  state rules. A mechanism that the known issues give qualifies a rule only to the extent that the deployed code
  follows it. To the extent that the deployed code does not follow it, including where two statements in the known
  issues give different mechanisms for the same thing, the rule is as the whitepaper and the rest of the known
  issues give it, and the difference alone is excluded under item 4.
- **User funds**: DAI, USDC, ETH, WETH and $UNRIG that a user has paid into the deployed contracts through their
  functions or has allowed a deployed contract to spend, the $UNRIG balance that `Token` records for a user, and
  the following amounts that the rules assign to a user: position principal, refunds, winners' payouts in the
  market's asset, bonds and bond-pool payouts, and staked $UNRIG. Unclaimed rewards are not user funds, and assets
  sent to a contract in any other way are not user funds.
- **Unclaimed rewards**: only the following amounts that a user has earned under the rules and not yet claimed:
  staking dividends, Early Rewards, $UNRIG minting shares, and creator and promoter fee shares.
- **Protocol funds**: assets that the deployed contracts hold or pay out for the protocol as a whole: the $UNRIG
  that the Ecosystem Fund holds or has staked and the dividend assets that it holds or has earned, the dividend
  assets that `StakeLedger` holds before release, and the
  fees, forfeited bonds, minting shares and other amounts that the rules assign to the treasury and team addresses
  or to the staking pool, until they reach their recipients.
- **Funds**: user funds, unclaimed rewards and protocol funds.
- **Read-only function**: a `view` or `pure` function; every function of `LensMarkets`, `LensStake` and `LensCore`;
  `StakeVote.quotaOf`; and any other function that exists to report a preview, quote, status or snapshot rather
  than to carry out an action, including those that report by reverting, whether or not they write state when sent
  as a transaction. What such a function causes by calling a state-changing function, such as `classifyBallots`, is
  judged as the effect of that state-changing function, and state that it writes itself is judged by its effect in
  later state-changing functions.
- **State-changing function**: an external function of a deployed contract that is not a read-only function. Its
  return values are treated as results of a read-only function; its behavior is the transfers, mints, credits and
  other state changes that it makes.
- **Documented**: specified by the whitepaper, or described in the known issues or the audit report (see Known
  issues and previous audits).
- **Root cause**: the defect or design choice in the code, or the rule, that produces a behavior. A report has the
  same root cause as a documented issue, or as another report, when the smallest change to the code or to the rule
  that removes one also removes the other, even if the inputs, amounts, functions or order of calls differ; sharing
  a function, code path or rule is not enough. A report that only shows a documented description, figure, bound,
  example or list of cases to be inaccurate or incomplete has the same root cause as that issue. However, item 2
  and the exclusions under Known issues and previous audits do not exclude a report whose PoC shows that the
  documented code path or rule causes an impact listed under Impacts in scope if the documented issue does not
  describe that impact or states that it cannot occur, if the impact occurs under a condition that the documented
  issue states cannot occur, or if its amount exceeds a bound or maximum that the documented issue states by at
  least the amount in item 9; such a report is judged by that impact, and where it exceeds a documented bound or
  maximum only the part beyond it counts as its effect and as the funds affected. A bound given as approximate
  counts at the figure given.
- **Proof of concept (PoC)**: a runnable test that meets the requirements under Proof of concept.

## Rewards by threat level

Rewards are denominated in USD and paid in USDC on Ethereum, at 1 USDC per USD. Only the impacts listed under
Impacts in scope are eligible, and every exclusion under Out of scope and rules applies at every level.

| Level | Reward |
|---|---|
| Critical | 10% of the funds directly affected, at least USD 50,000 and at most USD 200,000 |
| High | USD 10,000 to USD 50,000 |
| Medium | USD 2,000 to USD 10,000 |
| Low | USD 500 to USD 2,000 |

- These amounts apply where the value of the effect reaches the minimum reward of the level, and to the Unbounded
  gas consumption impact whatever its value; for smaller effects see the rule on small effects below.
- A PoC is required at every level. A report without one is not eligible.
- Funds directly affected (Critical) are counted, except for unauthorized minting, only among the funds existing
  when the report is submitted, leaving out funds that the reporter or persons acting with the reporter paid in,
  staked or approved: for theft and freezing, those that the reported attack can take or freeze, each unit counted
  once; for protocol insolvency, the shortfall it creates in them; for manipulation of a market's result, the
  payouts from them that differ from those under the result that the rules give. For unauthorized minting they are
  the $UNRIG minted or credited beyond the rules. The deployed contracts cannot be paused or upgraded, so
  the amount includes what repeating the attack can reach, counting only executions whose effect exceeds their cost
  to the attacker (gas at the median price of the 30 days before the report, fees, and bonds and other funds that
  the attacker does not get back); the report is judged as Griefing only if no execution can have such an effect in
  any state that the deployed contracts can reach (item 17). Each asset is valued, here and wherever this page
  gives an amount in USD, at the average of its daily CoinGecko and CoinMarketCap USD prices over the 30 days
  before the report is submitted (over the days with a price, if fewer, and from the one source that has a price,
  if only one has); an asset with neither price is not counted in the funds directly affected, and the minimum
  reward still applies unless the rule on small effects below applies. Outside the funds directly affected,
  wherever this page values an effect or compares an effect or a loss with a cost or with an amount in USD, while
  $UNRIG has neither price, 50 $UNRIG count as USD 1, as in item 9.
- Within the High, Medium and Low ranges the reward depends on the funds affected, the likelihood and the quality
  of the report.
- Small effects. The value of an effect is the funds taken, frozen (also temporarily), lost or never delivered,
  for protocol insolvency the shortfall, for manipulation of a market's result the payouts that differ, for
  unauthorized minting the $UNRIG minted or credited beyond the rules, and for theft of gas the gas taken, counted
  as in item 9: across all affected users and the protocol, with every repetition that is realistic under
  Feasibility within 12 months of the report time, together with the affected users' transactions that the PoC
  executes, and assuming that the deployed contracts hold, or are allowed to spend, any amount up to each asset's
  supply on Ethereum mainnet. Where that value is below the minimum reward of the level, the report is assessed at
  its level, but the reward is that value. A report must show with its PoC how the effect reaches the value that
  it claims. This rule does not apply to the Unbounded gas consumption impact.
- Only the first report of an issue whose PoC meets the requirements under Proof of concept is rewarded, in the
  order in which they are received at security@unrig.io. Reports with the same root cause, from one researcher or
  several, are rewarded once, at the level of the most severe impact that the rewarded report demonstrates.
- Unrig decides validity, level and amount according to this page and gives its reasons in writing; its decision
  is final.
- With the reporter's consent, a report that is not rewarded may be credited in the known issues.

## Assets in scope

The following contracts on Ethereum mainnet, built from tag `v1.0.0`. The code of the
libraries, interfaces and base contracts compiled into them is in scope as part of these contracts; comments and
NatSpec in these files are documents for the purposes of item 4.

| Contract | Address |
|---|---|
| Token ($UNRIG) | `0x5cD4a038d230889f90990f8ef0b3B73F29A1c522` |
| PriceOracle | `0xcD230C203bCe0Da722817dBe0477a5b6F0397146` |
| Admin | `0x754B78A2478DD1f963eF1906928ef2e4A612089e` |
| Converter | `0xC33dfE37C50d0B4dB7baD326523bF546EC8e9D02` |
| MarketsSplit | `0x7a795887c5E411f9E7b1AE5996AB2dbf6748b929` |
| MarketMath | `0xd0133338390799D826Eb320549C530188a7E1fdB` |
| MarketFactory | `0x280005994464EdACbf867f1379281f337981bcCC` |
| Settlement | `0xb7F5bE5D158A043Fd381fEd59046233210B05683` |
| Outcome | `0xbF4cA30782c15988df2ebe74D1c0DE8018555E24` |
| UmaAdapter | `0x30b24eC1B5B1A372d4dDe4CF594f2FF94063E214` |
| SovereignVoting | `0x83F5e47FdD8Ff26c3FA43bc88A8CeF631CcFff28` |
| StakeLedger | `0x06fd15514cE39fc20157aDd408A6fc05dF5000a2` |
| StakeFund | `0x54bF9e8D4BFE99cf68C3C0D3E596578e9CAb095F` |
| StakeVote | `0xeEE6A634646253Ed7f0Df8d90055469c9c99000D` |
| LensMarkets | `0x6f1aF202aA3c5041f78b2F9dc307059dcB013E47` |
| LensStake | `0x29a935436Bf916D0984e66A80A31ef834F451B99` |
| LensCore | `0xF003aBc2cb774F4211fdd5743bF44430da89862c` |
| EarlyRewards | `0xEFe2Cfe8BFf0168086BbdA97978126Bb2EB846b6` |
| EcosystemFund | `0xd55aD70908aDe7Bfb8Aa726f064f7FCde7E5aabC` |

Not in scope: the contracts in `src/` that are not deployed (`Markets`, `Staking`, `Lens`, `StakingSplit` and the
`_BuildCheck` contracts), tests, scripts, mocks and configuration files, and any other deployment of this source
code, including later versions.

## Impacts in scope

Only the following impacts are accepted. Any other impact is out of scope, even on an asset in scope.

### Critical

- Direct theft of user funds or protocol funds, at rest or in motion, other than unclaimed rewards.
- Permanent freezing of user funds or protocol funds, including a market whose user funds can never be claimed.
- Protocol insolvency: a deployed contract holds less of an asset than the claims that the deployed contracts'
  accounting allows against it, so that such a claim cannot be paid in full.
- Manipulation of a market's result: a market locks or settles on a result, including Void or governance failure,
  other than the one that the rules give for the reports, challenges, UMA results and votes that the rules accept,
  each vote counted at no more than the allowance that the rules give it.
- Unauthorized minting of $UNRIG: $UNRIG is minted, or Early Rewards are credited, beyond what the rules give for
  the markets that settle and for Early Rewards. Minting, and crediting of Early Rewards, by an address that the
  token owner registers as a minter after deployment is an action of a privileged role (item 12).

### High

- Theft of unclaimed rewards.
- Permanent freezing of unclaimed rewards.
- Temporary freezing of funds: because of the reported issue, an ordinary user cannot exit, claim, receive a refund
  or unstake by any inputs, batch or payment route until at least 24 hours after the time at which the rules let
  that action succeed, a market cannot be settled, or protocol funds cannot be withdrawn or paid out, until at
  least 24 hours after the time at which the rules allow it. That time follows from the rules' mechanisms, such as
  the locks, windows, period alignment and classification that the known issues describe, not from an approximate
  duration in a document. A delay that the affected user can end with permissionless transactions, each within
  Ethereum mainnet's per-transaction gas limit, is not a freeze, unless another address can make the number of
  those transactions grow without a bound set by the code.

### Medium

- Griefing: an attacker, whether or not it profits, causes other users or the protocol a loss of funds that is
  larger than the attacker's own cost (gas, fees, and bonds and other funds that the attacker does not get back).
  Gas, delays, and fees or other income not earned are not a loss of funds.
- Unbounded gas consumption: an ordinary user, at a cost that is realistic under Feasibility, can make the gas that
  another user's exit, claim, refund, settlement, vote or unstake needs grow, without a bound set by the code,
  until that transaction no longer fits within Ethereum mainnet's per-transaction gas limit. The gas figures in the
  known issues are measurements, not limits. A report that also shows funds frozen is judged by that impact.
- Theft of gas: an attacker can make another user's transaction spend gas for the attacker's benefit, on work that
  the rules and the known issues do not assign to that transaction.

### Low

- Contract fails to deliver promised returns, but doesn't lose value: an amount that the rules give an ordinary
  user is never delivered to that user by any sequence of transactions, inputs or payment routes available to the
  user, for example because it is never credited or never minted.

For this impact only the rules are promises. A revert where another transaction, input, batch or payment route
delivers the amount, a delay within the rules, and an error, event, returned status or read-only result that
differs from a document are not a failure to deliver. Item 9 sets the minimum amount, and the rule on small
effects under Rewards by threat level sets the reward for small amounts.

## Out of scope and rules

The exclusions below apply at every level. A report that fits any of them is not eligible, unless an exclusion
names an exception that the report demonstrates with its PoC.

### General exclusions

General:

- Attacks that the reporter has already exploited, causing damage.
- Attacks that require leaked keys or credentials.
- Attacks that require access to a privileged address without any additional change to the privileges it was given
  (see item 12).
- Attacks that rely on an external stablecoin losing its peg, unless a bug in the code directly causes it.
- Secrets, access tokens, API keys or private keys found in the repository.
- Best-practice recommendations.
- Feature requests.
- Impacts on test files and configuration files.
- Attacks that require phishing or other social engineering against the team or users.

Smart contracts:

- Incorrect data supplied by third-party oracles. Oracle manipulation and flash-loan attacks are not excluded by
  this item.
- Impacts that require basic economic or governance attacks, such as a 51% attack, other than a report whose PoC
  shows code that departs from the rules (such as a vote counted at more than the allowance that the rules give
  it), a manipulation of the Chainlink or Uniswap prices that the contracts read, or a flash-loan attack.
- Lack of liquidity outside the deployed contracts, such as for selling $UNRIG.
- Sybil attacks, other than a report whose PoC shows several addresses together obtaining more than the rules allow
  for the same tokens, such as more than one vote per staked token in one market (known issues, 4.5), or several
  addresses causing an impact listed under Impacts in scope through code that departs from the rules.
- Centralization risks (see item 12).

### Program exclusions

Documented behavior:

1. Behavior that the whitepaper specifies as part of the design.
2. Issues described in the known issues or the audit report, and any report with the same root cause.
3. Outcomes of following the rules as designed: strategies, incentives and game-theoretic effects of the rules
   themselves (for example those in sections 2 and 4 of the known issues), including attacks that only require
   casting the most votes for an option in Community Sovereign Voting (whitepaper, Chapter 5, "Final
   Determination"). A report is not excluded by this item if its PoC shows code that departs from the rules and
   causes an impact listed under Impacts in scope.

Documents and read-only functions:

4. Any difference between the deployed contracts and a document, code comment or NatSpec, including the
   whitepaper's wording, the known issues and the audit report. The deployed code determines behavior; a
   difference alone is not a finding.
5. Results of read-only functions: values that are wrong, incomplete or out of date, results that differ from
   what a later state-changing call does, and reverts of read-only functions.
6. A state-changing call that reverts although a read-only function indicated it would succeed, or that succeeds
   although one indicated it would fail, and the choice of error that a revert reports.
7. Missing, incomplete or inaccurate events or event fields.

Items 4 to 7 exclude the difference, the read-only result or the event itself. They do not exclude a report whose
PoC shows that a state-changing function of a deployed contract causes an impact listed under Impacts in scope,
however the issue was found; such a report is judged by that impact. A transaction that fails, costs gas or pays
less than another transaction would while the remainder stays claimable, because a user, front end or integrator
relied on a document, a read-only function or an event, is not such an impact.

Users' own choices:

8. Outcomes of a user's own choices that affect only that user and that the deployed code carries out as the rules
   and the known issues describe, for example: sending tokens or ETH to a contract directly; receiving a payout in
   ETH or USDC at an address, including the caller's own, that cannot receive ETH or that a token issuer has
   blocked, while the amount stays claimable in another way, also when a read-only function did not predict the
   failure; losing or disclosing a commit salt or signature; voting incorrectly or not revealing; exiting a
   position and paying the penalty, including with a minimum net payout of zero; and splitting, batching, ordering
   or choosing the inputs of one's own transactions so that they pay less or revert while the remainder stays
   claimable with other transactions. A loss or freeze that departs from the rules is not excluded because the
   affected user sent the transaction.

Rounding, dust and resources:

9. Effects whose total value across all affected users and the protocol (for unauthorized minting, the value of
   the $UNRIG minted or credited beyond the rules) cannot reach USD 1, whatever their cause (for example
   rounding, precision, dust or gas), counting every repetition that is realistic under Feasibility and assuming
   that the deployed contracts hold, or are allowed to spend, any amount up to each asset's supply on Ethereum
   mainnet. Gas is valued at the median gas price of the 30 days before the report. While $UNRIG has neither a
   CoinGecko nor a CoinMarketCap price, 50 $UNRIG (one billionth of its 50 billion supply) takes the place of
   USD 1 for amounts in $UNRIG. A report must show with its PoC how the effect reaches the amount that it
   claims. This item does not apply to the Unbounded gas consumption impact.
10. Rounding and precision effects within the bounds that the known issues state (for example 5.2, 5.16 and 8.4),
    and positions or balances of negligible size, such as 1 wei, used as the known issues describe (for
    example 2.14 and 2.16).
11. Gas costs, gas estimates and gas limits, including the measured figures and limits in the known issues and
    changes to Ethereum's gas schedule or limits; and a user making their own transactions fail. This item does not
    exclude the Unbounded gas consumption and Theft of gas impacts as defined under Impacts in scope, or a freeze
    of funds caused when another address makes a user's transaction exceed Ethereum mainnet's per-transaction gas
    limit or makes the number of transactions that a user needs to end a delay grow without a bound set by the
    code.

Privileged roles, deployment and external systems:

12. Actions of privileged roles within the powers that the known issues describe (section 1), and any issue that
    requires a privileged key to be compromised or misused. This item and the general exclusions of attacks that
    require access to a privileged address and of centralization risks do not exclude a report whose PoC shows that
    a privileged role can cause an impact listed under Impacts in scope beyond those powers, or that an ordinary
    user can cause such an impact after a privileged role has acted within those powers in normal operation (see
    Definitions); such a report is judged by that impact.
13. Issues that require deployment parameters, external addresses or contract wiring other than those of the
    deployed contracts, or that occur only in contracts that have not been deployed. The behavior of the deployed
    contracts after the token owner registers a further minter, as the known issues describe (1.1, 1.17 and 6.4),
    remains in scope.
14. Behavior of external systems, both behavior that follows their own rules (for example blacklisting, pausing,
    fees, halts and governance changes) and behavior that departs from the guarantees they publish: UMA (the
    Optimistic Oracle, the DVM and UMA governance), Chainlink, Uniswap, Maker's LitePSM, and the DAI, USDC and WETH
    contracts. Results that UMA returns, including through disputes and votes, are UMA's behavior. Manipulation of
    the Chainlink and Uniswap prices that the contracts read remains in scope, as does the deployed contracts' own
    handling of what these systems can do, other than the consequences that the known issues describe (section 3).
15. Ethereum's own behavior: block timestamps within consensus rules, the order in which block producers include
    transactions, delayed inclusion and censorship, chain reorganizations, and changes made by network upgrades.
    This item does not exclude a report whose PoC shows that an ordinary user's transaction placed before or after
    another user's transaction causes an impact listed under Impacts in scope; the ordering effects that the known
    issues describe (section 4) remain excluded under item 2.

Code and reports:

16. Front ends, websites, APIs and other off-chain software.
17. Theoretical reports: reports that rely on a state that the deployed contracts cannot reach on Ethereum mainnet
    from their state at the report time, on a condition that the PoC does not reproduce, or on an impact
    that the PoC does not demonstrate. A state that only takes time, capital, many transactions or a privileged
    role's action in normal operation (see Definitions) to reach is assessed under Feasibility.

## Proof of concept

A PoC must:

- be a Foundry test that runs in this repository at the `main` commit defined in the second paragraph of Overview
  (a PoC that runs at tag `v1.0.0` is accepted while `src/` and `test/` are unchanged on `main`) with the build
  steps in the README, adding files only under `test/` (for example cheat-code declarations or a copy of
  forge-std); a fork test runs with `--fork-url` and `--fork-block-number` and states the block;
- either fork Ethereum mainnet and call the deployed contracts at their addresses, or deploy the contracts with the
  repository's split-layout fixture (`test/base/DeploySplit.sol`), whose contracts then stand for the deployed
  contracts. The fixture's mocks, addresses and parameters differ from the deployment (for example, its UMA
  liveness is 7,200 seconds, not 43,200); a fixture PoC is valid only if its result does not depend on these
  differences, and a fork is required otherwise and whenever the impact depends on the behavior of an external
  system;
- reach the impact through ordinary users' transactions. A privileged role's transactions may be used only to set
  up a state that the role creates in normal operation within the powers that the known issues describe (section
  1), such as lifting the stop on new markets, withdrawing released $UNRIG from the Ecosystem Fund or registering a
  minter for a later version, or to show that the role can cause an impact listed under Impacts in scope beyond
  those powers;
- use cheat codes and the fixture's mock contracts only to advance time and block numbers, to timestamps that an
  Ethereum mainnet block can carry (with 12-second slots, congruent to 11 modulo 12; see MT-03 in the known
  issues); to fund accounts with ETH, DAI, USDC and WETH in amounts that exist on Ethereum mainnet ($UNRIG only
  through transactions, such as a transfer from a holder or a withdrawal under the previous requirement); to
  impersonate accounts that are not deployed contracts, and privileged roles only as the previous requirement
  allows; and to make an
  external system return a result that it can produce under its own rules, such as a DVM vote or a token issuer's
  blocklist. A price that the attacker moves must be moved with real transactions on a fork. The PoC must not write
  the storage or code of a deployed contract, send a transaction as one, or mock a call to one. The fixture's own
  deployment steps may be used as they are, and so may cheat codes that only read or parse files or state, record,
  label, check or measure results, or take a state snapshot and return to it later in the same test;
- assert the impact, and for Critical and High state the funds affected and how they were calculated.

A report is judged by the impact its PoC demonstrates.

## Feasibility

An attack whose cost or conditions are not realistic on Ethereum mainnet may be downgraded to the listed impact
that its PoC demonstrates under realistic conditions, or closed; the reasons and the figures used are given in
writing. Cost and conditions are realistic when an attacker using capital that it can obtain on Ethereum mainnet at
the report time can meet them within 12 months, counting a privileged role's actions in normal operation as
available but no other help from a privileged role and no help from an external system's governance, and, except
for the Unbounded gas consumption impact, the effect exceeds the attacker's cost. Capital that can be borrowed
within one transaction, such as through a flash loan, counts as available.

## Known issues and previous audits

- Issues described in `docs/known-issues.md` at the report time are not eligible, nor are reports with the same
  root cause.
- Issues described in the Measure Twice audit report (December 2026), `audits/measure-twice-2026-12.md`, at the
  report time are not eligible, nor are reports with the same root cause.
- When Unrig closes a report as known, it gives the section of the document that describes it. When it closes a
  report as a duplicate, it gives the time at which the earlier report was received.

## Prohibited activities

A researcher who does any of the following, or who makes payment a condition of disclosing an issue, loses
eligibility for every reward.

- Any testing on Ethereum mainnet or on a public testnet, including against the deployed contracts. Test only on
  local forks or local test chains.
- Any testing with pricing oracles or third-party smart contracts on a live network.
- Phishing or other social engineering against the team or users.
- Any testing with third-party systems and applications, such as browser extensions, or their websites.
- Denial-of-service attacks against project assets.
- Automated testing of services that generates significant amounts of traffic.
- Public disclosure of a vulnerability without Unrig's written permission.
- Opening a public issue or pull request for a suspected vulnerability.

## Eligibility and KYC

- Researchers must pass identity verification (KYC), carried out by Unrig or a provider it names, before a reward
  is paid. A researcher who does not complete it within 30 days of Unrig's request, for reasons within the
  researcher's control, loses eligibility for that reward.
- Persons on a sanctions list of the United Nations Security Council or the United States (OFAC), and persons
  resident in a country or region under comprehensive sanctions of either, are not eligible.
- Current and former members of the Unrig team and its contractors, and anyone who wrote or audited the affected
  code, are not eligible.

## Reward payment

Rewards are paid by Unrig in USDC on Ethereum to an address the researcher controls, after the report is validated
and KYC is complete.

## Responsible publication

Researchers may publish details of a report only with Unrig's written permission.

## Safe harbor

We will not take legal action against anyone who researches and reports a vulnerability in good faith under these
terms: testing only on local forks or local test chains, never testing against or exploiting the contracts
deployed on Ethereum mainnet or any other live network, avoiding harm to users and their funds, and keeping the
issue confidential until publication is approved.
