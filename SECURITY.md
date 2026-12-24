# Security Policy

## Reporting a vulnerability

Report vulnerabilities in the deployed contracts by email to security@unrig.io, with a description of the issue,
its impact and a proof of concept. The [bug bounty terms](./docs/bug-bounty.md) are the binding version of the
bounty; this file summarizes them, and where the two differ the terms apply.

This policy replaces the earlier versions of this file from the time it is published on `main`. A report is
assessed under the version in force when it arrived at security@unrig.io.

- Do not open a public issue or pull request for a suspected vulnerability.
- Do not test against contracts deployed on mainnet or on a public testnet.
- Do not disclose the issue publicly without our written permission.

We aim to acknowledge reports within 48 hours and to give an initial assessment within 7 days.

## Scope

The contracts in `src/` that README lists as deployed, including `MarketMath`, together with the libraries,
interfaces and base contracts they use, at the `v1.0.0` tag, as deployed on Ethereum mainnet at the addresses
listed in the bug bounty terms. Other deployments of this code are out of scope, as are the contracts README
lists as not part of the deployment (`Markets`, `Staking`, `Lens`, `StakingSplit` and the `_BuildCheck` contracts).

## Bug bounty

Rewards are paid in USDC on Ethereum according to the severity of the issue. The maximum reward is USD 200,000.
Every report, at every level, must include a proof of concept written as a Foundry test against this repository
and run locally, as the bug bounty terms require (on a mainnet fork where the impact depends on an external
system or on a mock, address or parameter in which the repository's test fixture differs from the deployment).

| Severity | Impacts | Reward |
|---|---|---|
| Critical | Direct theft or permanent freezing of user funds or protocol funds; protocol insolvency; manipulation of a market's result; unauthorized minting of $UNRIG | 10% of the funds directly affected, with a minimum of USD 50,000 and a maximum of USD 200,000 |
| High | Theft or permanent freezing of unclaimed rewards; temporary freezing of funds for at least 24 hours beyond the time at which the rules let the user act | USD 10,000 – 50,000 |
| Medium | Griefing that causes other users or the protocol a larger loss of funds than it costs the attacker; unbounded gas consumption; theft of gas | USD 2,000 – 10,000 |
| Low | An amount that the rules give a user is never delivered to that user by any route | USD 500 – 2,000 |

- Only the impacts listed in the bug bounty terms are eligible; the terms define each of them and the words used
  in this table.
- Validity and severity are decided by the Unrig team according to the bug bounty terms.
- The amounts in the table apply where the value of the effect, counted as the bug bounty terms provide, reaches
  the minimum reward of its level. Where it is lower, the report is assessed at its level, but the reward is that
  value; this does not apply to unbounded gas consumption.
- A report that shows none of these impacts is not rewarded. With the reporter's consent it may be credited in the
  known issues.
- Only the first report of an issue whose proof of concept meets the requirements of the bug bounty terms is
  rewarded. Issues with the same root cause are rewarded once.
- Before a reward is paid, the researcher must pass identity verification. Rewards cannot be paid to persons on
  a United Nations or United States (OFAC) sanctions list or resident in a country or region under comprehensive
  sanctions of either.
- Current and former members of the Unrig team and its contractors, and anyone who wrote or audited the affected
  code, are not eligible.

## Not considered vulnerabilities

The bug bounty terms list every exclusion. In summary:

- Behavior that the [whitepaper](./docs/whitepaper/whitepaper.md) specifies as part of the design.
- Issues described in [docs/known-issues.md](./docs/known-issues.md) or in the
  [Measure Twice audit report](./audits/measure-twice-2026-12.md) when the report is sent, and issues with the
  same root cause, including reports that only show that a description there is inaccurate or incomplete. A report
  whose proof of concept shows that the described code path or rule causes an eligible impact that the description
  leaves out or states cannot occur, that occurs under a condition it states cannot occur, or that exceeds a bound
  it states by at least USD 1 is judged by that impact, counting only the part beyond the bound, as the bug bounty
  terms provide.
- Differences between the code and a document, code comment or NatSpec; results of read-only functions (views,
  previews, quotes and every function of the Lens contracts); missing or inaccurate events; the error that a
  revert reports. A report whose proof of concept shows that a state-changing function causes an eligible impact
  is judged by that impact.
- Outcomes of a user's own choices that affect only that user and that the code carries out as the rules and the
  known issues describe, such as sending tokens to a contract directly, or receiving a payout at an address that
  cannot receive ETH while the amount stays claimable in another way. A loss or freeze that departs from the rules
  is not excluded because the affected user sent the transaction.
- Effects that cannot reach USD 1 in total, rounding within the bounds stated in the known issues, and dust
  positions used as the known issues describe; gas costs and limits, except unbounded gas consumption, theft of
  gas, and freezes caused when another address pushes a user's transaction over the per-transaction gas limit
  or makes the number of transactions needed to end a delay grow without a bound set by the code, as the
  bug bounty terms define them.
- Actions of privileged roles, and issues that require a privileged key, such as the owner multisig, to be
  compromised or misused, unless the role can cause an eligible impact beyond the powers that the known issues
  describe, or an ordinary user can cause one after a role has acted within those powers in normal operation.
- Attacks that only require casting the most votes for an option in Community Sovereign Voting (see the
  whitepaper, Chapter 5, "Final Determination").
- Behavior of external protocols the contracts depend on, such as UMA, Chainlink, Uniswap or Maker's LitePSM,
  both outside the guarantees they publish and under their own rules, such as blacklisting, pausing or fees;
  results that UMA returns are UMA's behavior. Attacks that manipulate the Chainlink or Uniswap prices that the
  contracts read, and the contracts' own handling of what these protocols can do, remain in scope.
- Issues that affect only tests or scripts.
- Gas optimizations and best-practice suggestions without a security impact.

## Safe harbor

We will not take legal action against anyone who researches and reports a vulnerability in good faith under the
bug bounty terms: testing only on local forks or local test chains, never testing against or exploiting the
contracts deployed on Ethereum mainnet or any other live network, avoiding harm to users and their funds, and
keeping the issue confidential until publication is approved.
