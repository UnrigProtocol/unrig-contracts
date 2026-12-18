# Unrig Protocol

Smart contracts of the Unrig prediction market protocol, v1.0.0.

## Overview

Unrig is base-layer infrastructure for prediction markets, built on Ethereum. Anyone can create their own
prediction market on Unrig and earn from running it.

Existing prediction markets depend on liquidity provision to function, so the limits of liquidity set the limits of
where prediction markets can exist. Unrig's risk pricing does not depend on liquidity. Counterparties emerge
naturally from the incentives that risk pricing itself creates. Even if a market sees only a handful of
participants and barely any price movement from start to finish, it still works normally. At any time, on any
topic, a prediction market exists the moment someone is willing to take a position.

Manipulation has existed for as long as financial markets have, because manipulators can profit from it. Unrig's
mathematical structure eliminates the very possibility of such profit: each participant's return is calculated
strictly by formula from the real risk they bear; manipulators cannot create any return for themselves beyond what
the formula gives them; and the cost of carrying out manipulation is strictly positive. As a result, traders only
need to judge the event itself and no longer have to play against manipulators and a complex market.

Existing prediction markets generally have only one path for determining outcomes, so a failure on that path is a
systemic risk. On Unrig, market outcomes are decided through three independent, decentralized paths: local
reporting, UMA arbitration, and Community Sovereign Voting. Each path relies on a different group of participants
and a different economic system, so the failure of any single system does not halt outcome determination. When no
path can produce a conclusion, the system does not force a result, and position holders get their principal back in
full.

Unrig is committed to maximum decentralization: the contracts are non-upgradeable, and the rules are locked at
deployment and cannot be modified afterward; user funds are held only by the contracts, and no one can touch them.

The contracts are deployed on Ethereum mainnet at the addresses listed under [Deployments](#deployments). This
repository contains the contracts, their tests, the [whitepaper](docs/whitepaper/whitepaper.md), the
[audit report](audits/measure-twice-2026-12.md) and the list of [known issues](docs/known-issues.md). The
whitepaper is the protocol's design document and the contracts implement it; code comments cite it by chapter, as
`WP Ch.N`.

## Contracts

The deployer creates 18 contracts, in this order (the nonce is the deployer's). All are compiled with the legacy
pipeline except `MarketsSplit`, which only compiles with via-IR; the `MarketMath` contract it deploys is compiled
with it.

| Nonce | Contract | File | Role | Compiler |
|---|---|---|---|---|
| 0 | Token | `src/Token.sol` | The $UNRIG token and its minter ledger | legacy |
| 1 | PriceOracle | `src/PriceOracle.sol` | ETH/USD price: the lower of the Uniswap V3 TWAP and Chainlink | legacy |
| 2 | Admin | `src/Admin.sol` | Per-version administration (owner multisig, new-market switch) | legacy |
| 3 | Converter | `src/Converter.sol` | Moves funds in and out, converting USDC through the PSM | legacy |
| 4 | MarketsSplit | `src/split/MarketsSplit.sol` | Positions, buy-ins, early exits and payouts of every market | via-IR |
| 5 | MarketFactory | `src/MarketFactory.sol` | Market creation: checks parameters and stores the market text | legacy |
| 6 | Settlement | `src/Settlement.sol` | Settles markets and pays claims | legacy |
| 7 | Outcome | `src/Outcome.sol` | Reporting, challenges and the resolution status of each market | legacy |
| 8 | UmaAdapter | `src/UmaAdapter.sol` | UMA Optimistic Oracle assertions and callbacks for Outcome | legacy |
| 9 | SovereignVoting | `src/SovereignVoting.sol` | Community Sovereign Voting: commit-reveal and the per-market tally | legacy |
| 10 | StakeLedger | `src/split/StakeLedger.sol` | Global staking ledger and dividend assets | legacy |
| 11 | StakeFund | `src/split/StakeFund.sol` | Per-staker ledger: stake, unstake, rewards, vote escrow | legacy |
| 12 | StakeVote | `src/split/StakeVote.sol` | Voting allowance and vote escrow entry for SovereignVoting | legacy |
| 13 | LensMarkets | `src/split/LensMarkets.sol` | Read-only views of markets | legacy |
| 14 | LensStake | `src/split/LensStake.sol` | Read-only views of staking and voting | legacy |
| 15 | LensCore | `src/split/LensCore.sol` | Read-only views and the deployment manifest | legacy |
| 16 | EarlyRewards | `src/EarlyRewards.sol` | Early Rewards accounting | legacy |
| 17 | EcosystemFund | `src/EcosystemFund.sol` | The Ecosystem Fund account and its release schedule | legacy |

A 19th contract is created by `MarketsSplit` itself: its constructor deploys `MarketMath`
(`src/split/MarketMath.sol`), which computes exit pricing and is kept separate to reduce the bytecode size of
`MarketsSplit`. Its address is stored in the immutable `MATH` of `MarketsSplit`; it is not a constructor parameter
and is not in the deployer's nonce table.

These files in `src/` are not part of the deployment:

| Contract | File | Why it is not deployed |
|---|---|---|
| Markets | `src/Markets.sol` | Unsplit layout of MarketsSplit; exceeds the EIP-170 size limit. Used by tests. |
| Staking | `src/Staking.sol` | Single-contract layout of the staking ledgers. Used by tests. |
| Lens | `src/Lens.sol` | Single-contract layout of the three Lens contracts. Used by tests. |
| StakingSplit | `src/split/StakingSplit.sol` | Two-contract staking layout; the deployment uses the three-contract layout. Used by tests. |
| `_BuildCheck*` (7 contracts) | `src/_BuildCheck.sol` | Build and size checks only; not part of the protocol. |

## Deployments

Ethereum mainnet, v1.0.0, deployed on 14 December 2026 (blocks 26,628,439 to 26,628,460).

| Nonce | Contract | Address |
|---|---|---|
| 0 | Token ($UNRIG) | `0x5cD4a038d230889f90990f8ef0b3B73F29A1c522` |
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


## Security

To report a vulnerability, see [SECURITY.md](SECURITY.md). The bug bounty pays up to USD 200,000.

## Audits

The code at `v1.0.0` was audited by Measure Twice in December 2026. The report is in
[`audits/measure-twice-2026-12.md`](audits/measure-twice-2026-12.md); the regression tests for its finding MT-01
are in `test/audit/measure-twice-2026-12/`.

## Build & Test

Requires [Foundry](https://book.getfoundry.sh/) (tested with 1.8.1); the compiler version (solc 0.8.26) is pinned
in `foundry.toml`.

```sh
FOUNDRY_PROFILE=ir200 FOUNDRY_OUT=out-ir-chk forge build --skip 'test/**'
forge test --skip src/split/MarketsSplit.sol
```

`MarketsSplit` only compiles with via-IR, so it is built first into `out-ir-chk`; the tests, compiled with the
legacy pipeline, deploy it from that artifact.

## License

The contracts in `src/` are licensed under the Business Source License 1.1 (`BUSL-1.1`), except:

- `src/interfaces/`: MIT;
- `src/lib/FixedPointMathLib.sol`: MIT (from Solady, unmodified).

`test/` is licensed under MIT. Each file's SPDX header states its license; see [`LICENSE`](./LICENSE) and
[`licenses/`](./licenses).
