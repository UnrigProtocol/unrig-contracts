# Security Policy

## Reporting a vulnerability

Email security@unrig.io with a description of the issue, its impact and the steps to reproduce it.
Critical and High reports must include a proof of concept written as a Foundry test against this
repository, run locally (on a mainnet fork where needed).

- Do not open a public issue or pull request for a suspected vulnerability.
- Do not test against contracts deployed on mainnet or on a public testnet.
- Do not disclose the issue publicly without our written permission.

We aim to acknowledge reports within 48 hours and to give an initial assessment within 7 days.

## Scope

The contracts in `src/` that README lists as deployed, including `MarketMath`, together with the libraries,
interfaces and base contracts they use, at the `v1.0.0` tag, and their deployments on Ethereum mainnet. The
contracts README lists as not part of the deployment (`Markets`, `Staking`, `Lens`, `StakingSplit` and the
`_BuildCheck` contracts) are out of scope.

## Bug bounty

Rewards are paid in USDC on Ethereum according to the severity of the issue. The maximum reward is
USD 200,000.

| Severity | Examples | Reward |
|---|---|---|
| Critical | Direct theft or permanent freezing of user or protocol funds; manipulation of a market's settlement result | 10% of the funds directly affected, with a minimum of USD 50,000 and a maximum of USD 200,000 |
| High | Temporary freezing of funds; a market that cannot be settled; incorrect distribution of payouts or rewards | USD 10,000 – 50,000 |
| Medium | A contract does not work as designed, without putting funds at risk | USD 2,000 – 10,000 |
| Low | A view function returns, or an event records, an incorrect amount in normal use, without putting funds at risk | USD 500 – 2,000 |

- Severity is assessed by the Unrig team based on impact and likelihood.
- Reports assessed as Informational are not rewarded. With the reporter's consent they are credited in
  the known issues list.
- Only the first complete report of an issue is rewarded. Issues with the same root cause are
  rewarded once.
- Before a reward is paid, the researcher must pass identity verification. Rewards cannot be paid to
  persons on a sanctions list.
- Current and former members of the Unrig team, and anyone who wrote or audited the affected code,
  are not eligible.

## Not considered vulnerabilities

- Behavior that the [whitepaper](./docs/whitepaper/whitepaper.md) specifies as part of the design.
- Issues listed in [docs/known-issues.md](./docs/known-issues.md) or in published audit reports.
- Issues that require a compromised privileged key, such as the owner multisig, unless the key can
  do more than its documented role allows.
- Attacks that only require casting the most votes for an option in Community Sovereign Voting (see the
  whitepaper, Chapter 5, "Final Determination").
- Failures of external protocols the contracts depend on, such as UMA, Chainlink, Uniswap or the Maker
  PSM, outside their documented guarantees. Attacks that manipulate the data these protocols provide to
  the contracts, such as the Uniswap TWAP price, remain in scope.
- Differences between the code and its comments or documentation, where the code behaves as designed.
- A revert, panic or error code that differs from the documented one, where no funds and no stored
  state are affected.
- Behavior that requires inputs or states that cannot occur in normal use, such as amounts near the
  limit of the integer type.
- Issues that affect only tests or scripts.
- Gas optimizations and best-practice suggestions without a security impact.

## Safe harbor

We will not take legal action against anyone who researches and reports a vulnerability in good
faith: following this policy, avoiding harm to users and their funds, and not exploiting an issue
beyond what is needed to demonstrate it.
