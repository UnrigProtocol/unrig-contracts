# Known Issues

This document lists behavior of the Unrig Protocol v1.0.0 contracts that is intentional: trust assumptions,
economic and game-theoretic edge cases, dependencies on external systems, known limitations, and the audit
findings that were acknowledged and not changed. Each item states what the contracts do and why they were
designed that way.

Items listed here, the findings in the [Measure Twice audit report](../audits/measure-twice-2026-12.md) and
behavior that the whitepaper specifies as part of the design are known; they are not eligible for the bug bounty
except as the [bug bounty terms](bug-bounty.md) provide, and the bounty's terms are set only by that page (see
also [SECURITY.md](../SECURITY.md)). Where a description here is inaccurate or incomplete, the deployed code
determines the behavior; such a difference is not eligible on its own, and a report is eligible only if its proof
of concept shows an impact that the terms list.

Conventions:

- `WP Ch.N` refers to chapter N of the [whitepaper](whitepaper/whitepaper.md).
- E is a market's `endTime`; "E+12h" means 12 hours after it.
- "Deployed layout" means the 19 deployed contracts listed in the README: the 18 that the deployer created, in that
  nonce order, and `MarketMath`, which `MarketsSplit` creates in its constructor. `Markets`, `Staking`, `Lens`,
  `StakingSplit` and the `_BuildCheck` contracts are not deployed. Where a function exists in both layouts, the
  deployed one is meant.
- The 50 creation fee and the 100 bonds are in the stablecoin in every market, ETH markets included (held in DAI,
  3.9); principal, penalties and profits given without a unit are in the market's settlement unit. The $UNRIG
  supply is 50 billion: 42.5 billion for market minting, 5 billion for Early Rewards and 2.5 billion for the
  Ecosystem Fund.

## 1. Trust Assumptions and Privileged Roles

The protocol has no upgrade path, no pause and no emergency withdrawal. The only owner entry points in the whole
codebase are `Admin.setNewMarketsStopped`, `UnrigMintLedger.registerMinter` and
`UnrigMintLedger.revokePendingMinter` (`Token` inherits `UnrigMintLedger`). The UMA adapter, the treasury and team
addresses, the token owner, every Admin owner and the Ecosystem Fund operator are fixed at deployment.

### 1.1 The token owner can register any address as a minter; after 168 hours it can mint outside market settlement

**Behavior.** The token owner registers an address with `registerMinter`; it becomes an effective minter 168 hours
later. The token does not check whether the address is a contract or a `MarketsSplit` of any version. Once
effective, it can reserve the whole remaining market-minting allowance (42.5 billion minus what has been minted
and what other minters hold in reservations) and mint it to any address without going through a market. An
effective minter cannot be removed. If the registered contract is a new `MarketsSplit`, its minting split
(traders 70%, creator 10%, treasury 15%, team 5%) and the 10x multiplier are set by its own code; the token does
not enforce them. Registration also grants Early Rewards accounting rights (see 1.17).

**Rationale.** WP Ch.9 lists "registering a new version's contracts to mint $UNRIG" as one of two administrative
actions, effective only after 7 days on-chain. The protocol has one token and one 42.5 billion market-minting cap;
a new version obtains minting rights within that cap through this entry point. Effective minters are not
revocable because revoking one would stop the markets of that version from settling. Until a version's minter is
effective its markets cannot be created: `MarketFactory.createMarket` reverts `NewMarketsStopped` while that
version's new-market switch is stopped (a version starts stopped, 1.4), otherwise `VersionNotEffective`.

**Impact.** All $UNRIG holders and stakers can be diluted up to the remaining market-minting allowance plus the
Early Rewards allowance not yet accounted (1.17). Newly minted tokens can be staked, earn the staking share of
protocol fees and vote in later markets. After the allowance is taken, every buy-in, in markets already open as
well as in new ones, reserves only from what is available at that moment, down to zero, and a smaller or zero
reservation can reduce the minting of winning traders, creators, promoters, treasury and team. While a minter holds
reservations without minting, total market minting cannot exceed 42.5 billion minus that holding; if this is below
1 billion, the early phase cannot end and Early Rewards stay locked (see 2.25). If the registration is the next
entry after a version, it also caps that version's voting allowance once effective (see 6.4).

**Mitigation.** The 168-hour public delay; `MinterRegistered` events; the registry is readable through
`minterAt`, `minterStatus` and `LensCore.mintersPage`; the owner can revoke the last pending entry (1.2);
reservations already held by existing markets are not affected.

### 1.2 The owner can revoke the last minter registration that has not yet taken effect

**Behavior.** `revokePendingMinter` removes the last registration, and only if it is not yet effective. To revoke
an earlier pending entry, every later entry must be revoked first. A revoked address can be registered again and
waits 168 hours again. A revoked entry never held any allowance and could not account Early Rewards (EarlyRewards
rejects minters that are not effective). WP Ch.9 mentions registration but not revocation: the owner can cancel
a registration that has already been made public.

**Rationale.** A wrong address, or a defect found in the registered contract during the 168 hours, should not be
forced into effect. Revocation can only remove: it cannot bring an entry forward, cannot remove an effective
minter and cannot touch anyone's funds.

**Impact.** After a revocation, a new version waits 168 hours from its new registration. A `MinterRevoked` event is emitted.

### 1.3 The token owner, each version's Admin owner and the Ecosystem Fund operator cannot be changed

**Behavior.** The token owner and the Admin owner are `immutable`; there is no transfer, accept or renounce
function. The token is deployed once, so every version shares the same token owner. The Ecosystem Fund operator
is also `immutable` (see 1.14).

- Lost token owner key: no new minter can be registered and a pending registration can no longer be revoked, so no
  version after the last registered one can create markets; the current version keeps working.
- Compromised token owner: the attacker can register a minter that mints after 168 hours and accounts Early
  Rewards (1.1, 1.17). The legitimate holder can only revoke the last pending entry; both sides hold the same
  permission and the owner cannot be replaced.
- Lost Admin owner key: that version's new-market switch stays in its last state, open or stopped, forever.
- Compromised Admin owner: can stop new markets in that version indefinitely.
- None of these stops buy-ins, exits, settlement or claims in existing markets, or takes reservations those markets
  already hold. A minter registered through a compromised token owner can still affect them: later buy-ins in
  existing markets can get a smaller or zero reservation (1.1); Early Rewards allowance that their settlements
  would otherwise account can be taken first (1.17); the remaining market-minting allowance can be held without
  minting, so that the early phase does not end and Early Rewards stay locked (1.1, 2.25), or it can be minted, so
  that the early phase ends early and markets settled afterwards book no Early Rewards (2.25); and voting
  allowances can be capped (6.4).

**Rationale.** The owners are multisigs. Signers are rotated inside the multisig without changing its address,
and a lost key could not call a transfer function anyway; a transfer entry point would only add a way to hand the
role to an arbitrary address. `immutable` makes "fixed after construction" a compiler guarantee.

**Mitigation.** The 168-hour delay on registrations and the small owner surface (1.5). That the owners are
multisigs with an appropriate threshold and independent signers is not checked on-chain.

### 1.4 The new-market switch has no timelock and no expiry and can be toggled repeatedly

**Behavior.** `Admin.setNewMarketsStopped` takes effect immediately, with no delay, expiry or limit on how often
it is used. Of the state-changing paths only `MarketFactory.createMarket` reads it; buy-ins, exits, reports, UMA,
voting, settlement and claims do not (`LensCore.versionStatus` reads it for display). Because the switch is
global, the owner could open it, create a market and stop it again, letting only chosen transactions create
markets. The Admin constructor sets the switch to stopped and emits `NewMarketsStoppedSet(true)`: a version
starts stopped and is opened by the owner multisig after all deployment checks pass.

**Rationale.** WP Ch.9 defines stopping new markets as the administrative action used for version migration.
Migration is done by the team stopping the old version after the new one is effective; it is not tied to the new
version's effective time on-chain, so the switch stays available if a systemic problem appears. Starting stopped
means nobody can create a market between deployment and the end of verification.

**Impact.** Market creators (cannot create markets, or only when the owner allows it) and protocol revenue.
Participants in existing markets are not affected. If the owner never opens the switch, the version never has
markets. Every change emits `NewMarketsStoppedSet`.

### 1.5 All privileges assume multisigs; this is not enforced on-chain

**Behavior.** Every role is a plain address parameter; a constructor only checks that it is non-zero and a few
pairs are distinct, so an externally owned account deploys just as well. The roles are: the token owner and the
genesis minter (`UnrigMintLedger` constructor); the Ecosystem Fund and Early Rewards addresses in `Token`; the
owner, treasury, team and UMA adapter in `Admin`; the operator of `EcosystemFund`. Distinctness is checked in
three places only: treasury ≠ team in `Admin`, Ecosystem Fund ≠ Early Rewards in `Token`, and the two staking
dividend assets differ from each other and from $UNRIG. Whether the fund operator differs from the token owner,
Admin owner, treasury and team is not checked, and nothing prevents one multisig from holding both owner roles.

**Rationale.** The argument for non-replaceable owners (1.3) relies on them being multisigs. Who holds which
address is a deployment matter and is not written into the contracts.

**Impact.** How concentrated the privileges are depends on who actually holds these addresses and with what
threshold. The owner surface is small: the three owner functions listed at the top of this section. The fund
operator can act only on the fund's own assets (1.14).

### 1.6 Treasury and team addresses are fixed, and their income is pushed at settlement

**Behavior.** The treasury and team addresses in `Admin` are `immutable` with no setter. The 50 creation fee goes
directly to the treasury when a market is created. At settlement the treasury's 20% of the protocol fee (the team
takes no share of protocol fees), the zero-winner remainder, the distributable profit when the winning weight is
zero, and forfeited bonds are pushed to the treasury, and the treasury's 15% and team's 5% of minting are minted
to them directly. Nothing is left as a claimable balance. The Ecosystem Fund and Early Rewards addresses in
`Token` are likewise `immutable`.

**Rationale.** Signers are rotated inside the multisig without changing its address; a switch would only matter
if the multisig failed completely. Keeping a switch would mean that a compromised owner key could redirect all
future protocol income. With fixed addresses, a completely failed multisig means existing markets keep sending
income to an address nobody controls; a new version protects only new markets. Neither failure touches user
principal.

**Impact.** Only the treasury's and team's own income. User principal and winners' payouts are not affected. The
constructor requires treasury ≠ team.

### 1.7 Contract wiring is fixed at construction; a wrong address hands that role's power to the address given

**Behavior.** Each contract's trusted callers are constructor parameters stored as `immutable`, with no setter.
Most constructors do not check the cross-references. Of the 12 `MarketsSplit` parameters, only the three token
addresses are constrained indirectly (18 decimals) and `token_` must expose `earlyRewards()`; the rest are not
checked. `MarketFactory` checks nothing; `Settlement`, `Outcome`, `SovereignVoting` and `UmaAdapter` check only for
non-zero values; `Converter` also checks that the PSM's `gem` and `dai` match the USDC and DAI it is given. Every
trusted-caller slot carries real power, for example:

- `MarketsSplit.payClaims` accepts only `Settlement` and can pay any user, up to each market's pools;
- `MarketsSplit.applySettlement` accepts only `Settlement`, once per market, pushes the buy-in and bond pools and
  mints the market's reservation;
- `registerMarket` accepts only the factory and `depositBond` only `Outcome`; both pull funds through the
  `Converter` from the address passed in, so users' approvals to the `Converter` are protected by this chain;
- `Converter.pull` accepts only this version's markets contract and can pull from any payer;
- `StakeLedger.payReward` accepts only `StakeFund` and can pay any address; `StakeVote.setVoteEscrow` accepts only
  `SovereignVoting` and can set the escrow of any voter;
- `Token.mintEarlyRewards` accepts only the Early Rewards address written at construction (1.13); the fund only
  stakes and votes on the `STAKING` and `VOTING` addresses it was constructed with.

Two other parameters must agree across contracts: the period origin `U0` must be equal in `SovereignVoting`,
`StakeLedger`, `StakeFund` and `StakeVote` (5.13), and `MINTER_INDEX` must equal this version's position in the
token's minter registry (6.4).

**Rationale.** Each version is a complete set of contracts; apart from the token, `EarlyRewards` and the
Ecosystem Fund, versions do not call each other. `immutable` makes the wiring unchangeable after construction.
Parameters with the same name must be filled per call site: `SovereignVoting`'s `staking` is `StakeVote`,
`LensStake`'s `staking` is `StakeFund`. `MarketMath`, which handles exit pricing, is created by the `MarketsSplit`
constructor itself and is not supplied by the deployer.

**Impact.** A wrong slot affects every user of that version (funds, approvals to the `Converter`, dividends and
votes); a wrong `Token` parameter affects all of $UNRIG (1.12, 1.13). The only remedy is to redeploy the whole
set. The wiring is verified after deployment by the deployment checklist (section 7), not by the contracts.

### 1.8 Deployment trust: 18 transactions, a restricted deployer, code comparison, an immediately effective genesis minter, and a stopped start

**Behavior.**

- The deployed layout is 18 transactions whose addresses are precomputed from the deployer's nonce (order in the
  README). Earlier contracts store the precomputed addresses of later ones. The constructors only take
  parameters; the contracts do not check the order, and they check only some of the parameters (1.5, 1.7, 3.1,
  5.13).
- At nonce 0 the `Token` constructor mints 2.5 billion to the precomputed nonce-17 address (the Ecosystem Fund,
  not yet deployed), writes the precomputed nonce-16 address as the only caller of `mintEarlyRewards`, and
  registers the precomputed nonce-4 address (`MarketsSplit`) as minter 0, effective immediately with no 168-hour
  delay. Until the right contracts occupy these addresses, whoever deploys code there obtains the corresponding
  power: the genesis minting right (up to the 42.5 billion market allowance), the Early Rewards minting right (up
  to 5 billion), and the 2.5 billion. The same holds for every other `immutable` written from a precomputed
  address. Mainnet deployment therefore uses a restricted deployer: either an externally owned account that sends
  the 18 transactions in order, or a deployer contract that accepts only its creator.
- After deployment the runtime code at each of the 18 addresses is compared byte by byte with the build
  artifacts (with `immutable` regions masked on both sides), and `immutable`s with a getter are read back through
  it (exceptions in 7.7). Contracts with identical code but different wiring pass the code comparison, so the
  getter check is required. `MarketsSplit` is deployed from the via-IR artifact; the other 17 contracts, including
  `Settlement`, from the legacy (optimizer 200 runs) artifacts. If any transaction is wrong, the whole set is
  discarded and redeployed at new addresses.
- `Admin` starts with new markets stopped. Although the genesis minter is effective immediately, nobody can
  create a market until the owner multisig opens the switch after all checks pass, and no extra transaction is
  needed during deployment (an extra transaction would consume a deployer nonce and shift every later address).
  Before opening, `newMarketsStopped()` should still be true and `marketCount()` zero.
- `EcosystemFund` is the last transaction; its `START` is that block's timestamp and its first 100 million is
  released at that moment.
- After deployment the deployer has no role: it is not the token or Admin owner and holds no protocol assets.

**Rationale.** Because every `immutable` is fixed at construction, correctness is established by post-deployment
verification instead of by self-checks in the contracts. Starting stopped means the "anyone can create a market"
window is never open before verification.

**Impact.** A deployment error cannot be corrected on-chain; the set must be redeployed. The `Token` constructor
checks that the Ecosystem Fund and Early Rewards addresses are non-zero and distinct.

### 1.9 At launch all $UNRIG is in the Ecosystem Fund; treasury and team receive a continuing share of minting; voting power may be concentrated

**Behavior.**

- At launch the only $UNRIG is the 2.5 billion in `EcosystemFund`; the treasury and team hold none. New $UNRIG
  comes only from market settlement minting (traders 70%, creator 10%, treasury 15%, team 5%, the last two minted
  to them directly), Early Rewards (accounted, then minted to the recipient after unlock), the fund's monthly
  releases transferred out by its operator, and the minting of any minter registered later (1.1).
- The treasury also receives the 50 creation fee; 20% of the protocol fee; the zero-winner remainder after the
  fee; the distributable profit when the winning weight is zero (no minting in that case); the whole bond pool
  when the winning option holds no bond shares (everyone backed a wrong option, or the creator's 100 when nobody
  reported); the creator's 100 on governance failure; and the whole pool when a market resolves Void and nobody
  supported Void locally.
- Nothing prevents the treasury, the team or the Ecosystem Fund from staking, voting or receiving dividends, and
  $UNRIG transfers are unrestricted.
- The voting allowance is computed per address: one tenth of (that address's stake balance at a single point 3 days
  before the commit, minus amounts in use), bounded by its current stake minus amounts in use (4.5). One address
  with a stake of 2.5 billion can commit at most about 250 million votes per market. The limit is per address, not
  per token: the same tokens can be staked in one address at its lookback point and in another address at a later
  lookback point, and count in both. Relayed across addresses in this way, the same tokens can back up to one vote
  per staked token in one market, and no more, because every committed vote must be covered by stake still in the
  committing address. The fund can stake only what has been released (100 million at deployment, then 100 million
  per 30 days). Correctly voted allowance earns a 100x dividend weight for 30 days.

**Rationale.** WP Ch.6: 5% of the supply is the Ecosystem Fund and there is no pre-mint for treasury or team; the
fund will stake part of its tokens and take part in Community Sovereign Voting early on. WP Ch.5: stakers'
returns are tied to the protocol's long-term health, and the 3-day lookback prevents buying tokens just before a
vote. In the code the lookback is one point in time: tokens staked after it do not enter the lookback balance, and
the allowance computed from the balance at that point only has to be covered, at the commit, by the address's stake
of any tokens less amounts in use (4.5). The treasury's receipts are
all stated in the whitepaper; it does not say whether the treasury or team stake or vote.

**Impact.** Traders and bond holders in markets that reach Community Sovereign Voting, and other stakers (whose
dividends are diluted by the 100x boost). Mitigated by the 3-day lookback (stake that reaches an address less than
72 hours before its commit does not enter that address's lookback balance; it can only cover an allowance that the
lookback balance gives, 4.5 and 8.2), the per-address cap of one tenth of the lookback balance per market (a
limit on each address, not on the tokens or their holder; 4.5), the fund's release schedule, commit-reveal voting,
voting being the last resort after local reporting and UMA (WP Ch.4), and public addresses.

### 1.10 Early Rewards are accounted, unlocked and minted by the `EarlyRewards` contract, with no manual distribution

**Behavior.** The 5 billion Early Rewards are not minted at deployment and no address distributes them by hand.
The early phase lasts from deployment until `Token.minted()` (market minting across all versions, including the
treasury and team shares, excluding Early Rewards) reaches 1 billion. For markets settled in the phase, traders,
creators and promoters accrue 6.25 Early Rewards per 1 $UNRIG minted to them; the market that crosses the line
counts only the part below it. Accounting has two steps: at settlement `MarketsSplit` registers the market's
amount (`allocate`); when a user claims the market's $UNRIG, the user's share is credited (`credit`) without
minting. After the phase ends, 1/12 unlocks every 30 days; anyone may call `claim(user)`, which mints only to
`user`. Credited, locked amounts are not tokens and cannot be transferred, staked or used to vote. If the phase
never reaches 1 billion, nothing ever unlocks (see 2.25). `EarlyRewards` has no owner and no admin function.

**Rationale.** WP Ch.6: 5 billion for Early Rewards; the early phase ends when cumulative minting reaches
1 billion, followed by 12 equal monthly unlocks. Accounting first and minting at unlock keeps
`Token.totalSupply()` equal to minted tokens and keeps lock logic out of the token. Traders, creators and
promoters receive 80% of minting, and 80% × 1 billion × 6.25 is exactly 5 billion, so the phase line and the cap
are reached together as long as only this version mints; the cap guards against rounding and misbehaving minters.

**Impact.** Whether early participants receive their rewards depends on the contract rules, on actual minting and
on what every effective minter accounts and reserves (1.1, 1.17). The 5 billion cap is enforced in both
`EarlyRewards` and `Token`.

### 1.11 The three $UNRIG allowances (42.5 / 5 / 2.5 billion) are counted separately and cannot be moved between each other

**Behavior.**

- Market minting, 42.5 billion: managed by the minter ledger in `Token`. Available = 42.5 billion − minted −
  reserved; only registered and effective minters can reserve and mint.
- Early Rewards, 5 billion: minted only through `Token.mintEarlyRewards` by the address written at construction,
  counted separately (`earlyRewardsMinted`), not part of the ledger's `minted`.
- Ecosystem Fund, 2.5 billion: minted once in the `Token` constructor; nothing can mint it again.

**Rationale.** The whitepaper splits the supply 85% / 10% / 5% with separate purposes. Separate counters mean
that unminted Early Rewards do not create market allowance, and that $UNRIG minted by markets is not counted
against the Early Rewards allowance (a settlement books its Early Rewards separately, 2.22). The early-phase line
looks only at market minting, so Early Rewards minting cannot end the phase; market minting ends it when it
reaches 1 billion, including the minting of a minter registered later (2.25).

**Impact.** `Token.totalSupply()` includes only minted tokens; Early Rewards that are credited but not yet minted
(still locked, or unlocked but not yet claimed) are `EarlyRewards.credited() − claimedTotal()`. Unused allowance
in one bucket never moves to another: Early Rewards that are credited but never claimed never exist, so the total
supply can stay below 50 billion. `HARD_CAP`, `MARKET_MINT_CAP`, `EARLY_REWARDS_CAP` and `ECOSYSTEM_FUND_SUPPLY`
are constants readable on-chain.

### 1.12 Swapping `Token`'s second and third constructor arguments (Ecosystem Fund, Early Rewards) does not revert and cannot be undone

**Behavior.** `Token(owner, ecosystemFund, earlyRewards, genesisMinter)` takes four addresses and checks only that
they are non-zero and that the two middle ones differ. If those two are swapped, construction succeeds: the
2.5 billion is minted to `EarlyRewards` (which has no way to transfer it out) and the only caller allowed to mint
Early Rewards becomes the fund (which never calls it). Both are `immutable`.

**Rationale.** Addresses fixed at construction are the basis of a system with no upgrades and no administrator
(1.7). `Token` is deployed at nonce 0 before the two contracts exist, so it cannot verify them.

**Impact.** The 2.5 billion would be locked permanently and no Early Rewards could ever be minted; the set would
have to be redeployed. After deployment, `ecosystemFund()` and `earlyRewards()` must equal the deployed
contracts, the fund's balance must be 2.5 billion and `earlyRewardsMinted()` must be zero (section 7).

### 1.13 The Early Rewards minting entry is fixed in the `Token` constructor

**Behavior.** `Token.mintEarlyRewards` accepts only the address given as the third constructor argument, up to a
cumulative 5 billion counted separately from market minting. The address is `immutable` and is checked only for
non-zero and for differing from the fund address, not for being an `EarlyRewards` contract. If it points
elsewhere, that address can mint up to 5 billion to anyone. `EarlyRewards.TOKEN` is also `immutable`; each side
is fixed at deployment.

**Rationale.** Separating this entry from minter registration means the 5 billion can only follow the
`EarlyRewards` accounting and unlock rules.

**Impact.** All $UNRIG holders and early participants. That the address is the deployed `EarlyRewards` is
verified after deployment.

### 1.14 The Ecosystem Fund operator: powers and limits

**Behavior.** `EcosystemFund` holds 2.5 billion $UNRIG. Its `OPERATOR` is `immutable`; there is no owner and no
upgrade. Only the operator can call the fund's state-changing functions, and it can:

- `withdraw(to, amount)` released and unused tokens to any address. Released = min(25, 1 + whole 30-day periods
  since deployment) × 100 million, with the first 100 million released at deployment; available = released −
  withdrawn − staked;
- `stake`, `unstake` and `claimReward` on this version's staking contract (`STAKING`); dividends are paid to the
  fund itself;
- `commit`, `commitMany`, `withdrawCommit` and `reveal` on this version's `SovereignVoting` (`VOTING`), using the
  fund's stake;
- `sweep(asset, to, amount)` dividend assets and any other asset (`address(0)` is native ETH). For $UNRIG it can
  only take the surplus, see 1.16.

The operator cannot touch unreleased tokens, any user funds, market pools or protocol fees, or any permission in
`Token`, `Admin` or any version. A lost operator key leaves released-but-unwithdrawn tokens, staked tokens and
dividends stuck in the fund; a compromised key lets the attacker withdraw the released tokens, vote with the
fund's stake and sweep its dividends.

**Rationale.** The fund is an address whose tokens are released monthly; released tokens behave like those of
any holder, unreleased tokens cannot be touched by anyone. It has no protocol permission and the rules treat it
like everyone else. WP Ch.6: the 2.5 billion is placed in a separate fund account at deployment and released over
25 months.

**Impact.** All $UNRIG holders, as withdrawn tokens enter circulation. Releases depend only on on-chain time;
withdrawals and stakes share one allowance; every withdrawal, stake and sweep emits an event. That the operator is
a separate multisig is not checked on-chain.

### 1.15 Ecosystem Fund releases: 25 tranches; the release is a ceiling shared by withdrawals and stakes

**Behavior.** Cumulative release after k tranches is k × 100 million, with k = 1 + whole 30-day periods since the
fund was deployed, at most 25. The 25th tranche arrives on day 720 (24 × 30 days). A "month" is a fixed 30 days,
not a calendar month. Available = released − withdrawn − staked (zero if negative); `withdraw` and `stake` revert
`ExceedsReleased` beyond it. `unstake` reduces "staked", so unstaked tokens can be staked or withdrawn again;
withdrawn tokens do not come back. Unreleased tokens cannot be moved by the operator in any way.

**Rationale.** The whitepaper says the fund is released over 25 months. Limiting by "released − used" rather than
by balance means tokens sent to the fund from outside (1.16) cannot change the allowance.

**Impact.** At any time only the released part can circulate or be staked; the rest stays in the fund and nobody
can take it early. `released()`, `withdrawn()`, `staked()`, `available()` and `START()` can be read at any time.

### 1.16 Surplus $UNRIG in the Ecosystem Fund leaves only through `sweep` and does not raise the allowance; dividend assets also leave only through `sweep`

**Behavior.** The fund's own 2.5 billion leaves only through `withdraw` and `stake` (both limited to released
tokens). Any balance above "2.5 billion − withdrawn − staked" (for example tokens returned by a partner or sent by
mistake) is surplus, readable through `surplus()`. Surplus can be taken only with `sweep(TOKEN, to, amount)`, up to
the surplus, and reverts `ExceedsSurplus` beyond it. Surplus cannot be staked, used for voting or withdrawn, and
sweeping it does not change "withdrawn" or "staked". Staking dividends (stablecoin, WETH, native ETH) paid to the
fund leave only through `sweep` with no cap; `claimReward` only brings them into the fund. The fund has
`receive()`.

**Rationale.** Tokens sent to the contract need an exit, and that exit must not raise the allowance; otherwise
anyone could change the release schedule by sending tokens to the fund.

**Impact.** Whoever sent tokens by mistake depends on the operator to return them. `sweep` cannot touch the
fund's unused allowance; `Swept` records asset, recipient and amount.

### 1.17 A minter registration also grants Early Rewards accounting rights

**Behavior.** `EarlyRewards.allocate` and `credit` require only that the caller is a registered and effective
minter in the token registry, not specifically the first version's `MarketsSplit`. `allocate` computes the amount
from the `participantMint` and `totalMint` passed in and uses `Token.minted()` only to locate the phase; it does
not check that the numbers correspond to a real mint. The phase is located by subtracting the `totalMint` passed
in from `Token.minted()`, so this also holds after the 1 billion line has been crossed: a minter that passes a
`totalMint` larger than everything minted so far is accounted as at the start of the early phase (the statement in
5.16 that later markets get 0 describes settlements by `MarketsSplit`, which passes the real figures). `credit`
assigns the caller's holding to any user, up to
what the caller holds. A new version's minter therefore decides by its own code whom to credit and how much;
`EarlyRewards` enforces only the 5 billion cap and the unlock rules. The genesis minter is effective from
deployment.

**Rationale.** Early Rewards belong to the protocol, not to one version; a new version accounts within the same
allowance through the same registration, and the public delay in WP Ch.9 covers this right as well.

**Impact.** A registered minter can take Early Rewards allowance not yet accounted, up to the cap; markets settled
afterwards, in any version, can then be accounted less or nothing. Mitigated by the 168-hour delay and revocation
of the last pending entry (1.1, 1.2), per-minter holdings, the cap enforced in two places, and the 12-month unlock
after the phase ends.

## 2. Economics and Game Theory

### 2.1 Local reporting relies on a fixed 100 bond and a 12-hour window; a result can lock at E+12h, before the UMA window opens

**Behavior.** For the first 12 hours after E only the creator can report, and cannot report Void. The creator's
100 bond was paid together with the 50 creation fee at market creation (150 in total); reporting only binds that
bond to the reported option. A report opens a 12-hour verification window; if nobody challenges, the result locks
locally. A creator who reports at E with no challenge locks the market at E+12h, while the UMA window opens at
E+48h. Each challenge costs 100, must name an option different from the current published result, and resets the
window to 12 hours, until E+108h. The 100 bond and the 50 fee are constants independent of market size, and the
creation fee and all local bonds are paid in the stablecoin, including in ETH-denominated markets. The winners
split the whole bond pool per share. The creator may also be a large buyer in the market.

**Rationale.** WP Ch.4: if the creator lies, anyone can post a bond to challenge, and a successful challenger
shares all bonds of the wrong side; most markets are decided at this layer, while UMA arbitration and Community
Sovereign Voting constrain the first layer by their existence, like courts.

**Impact.** If a wrong result is not challenged within 12 hours, the market settles on it, unless UMA has locked a
result before. Challengers must have 100 in the stablecoin and gas ready within the window. In very large markets
100 is small relative to the stakes, so both false reports and frivolous challenges are cheap. Mitigated by:
anyone except a creator who did not report (4.4) can challenge (including the traders who would lose); the creator
can be challenged with Void during the first 12 hours; challenges can go back and forth, each resetting the window
until E+108h; UMA runs in parallel from E+48h; `ResultReported` and `ResultChallenged` events.

### 2.2 The bond pool is split per share regardless of entry time; closing challenges can add shares without limit; if nobody backed the winner the pool goes to the treasury

**Behavior.** When a market settles to an option, as zero-winner or as Void, the bond pool is shares × 100
(including the creator's initial share), and every winning share receives the same amount regardless of who
entered first or took earlier risk. The creator's share counts as one share only if the creator's report is bound
to the winning option. If the winning option has no bond share at all, the whole pool goes to the treasury. During
the closing challenge (E+108h to E+120h) the same address can challenge the same option repeatedly, 100 and one
share each time; the option must differ from the current published result. If nobody submitted a result before
E+108h, closing challenges revert `NoReportBeforeClosingChallenge`. If the creator did not report and someone else
did, the creator's 100 stays in the pool for the winners. If nobody reports in the first 108 hours, no option has
a bond share and the creator's 100 goes to the treasury (also forfeited on governance failure, see 2.4).

A share costs 100 whatever is known when it is bought. While a UMA assertion is pending on an option other than
the published result, shares on that option can still be bought during the closing challenge. The deployed
liveness is 12 hours, so an assertion made in the 12 hours before E+108h passes its liveness, if undisputed,
during the closing challenge; from then on its result is certain, but it takes effect only when someone delivers
it (4.2). A share bought in between carries no outcome risk, and delivery and the claim are permissionless, so
one transaction can buy shares, deliver the result and claim, with borrowed funds. With W winning shares and
other bonds of L in the pool, k such shares gain k × L ÷ (W + k) in total, at the expense of the earlier winning
shares. Measured with the deployed layout and a test oracle: with one earlier winning share and 300 of other
bonds, that share received 400 without a late entry, 250 after one late share (which gained 150) and 115 after 19
late shares (which gained 285 together). This case was reported through the bug bounty program in December 2026.

The same holds before E+108h for an ordinary challenge. UMA requests open at E+48h, so an undisputed assertion can
pass its liveness from about E+60h, and while the market has not locked, a challenge that names the asserted option
buys a share on it. If no share was held on that option before, such a share takes the whole pool, which would
otherwise go to the treasury. Measured with the deployed layout and a test oracle, with 300 of bonds on other
options: the treasury received the pool of 300 without a late share and none of it after one late share, whose
buyer paid 100 and received 400. Shares can be added in this way on the published option too, while an assertion
on it has passed its liveness: an address challenges with another option and at once challenges back (2.3), which
costs 200 and adds one share each time. With L of bonds on other options and h winning shares before, k such pairs
gain k × (L − 100h) ÷ (h + k) in total. Measured with one earlier winning share and 200 of other bonds: that share
received 300 without pairs, 250 after one pair (which gained 50) and 205 after 19 pairs (which gained 95). Anyone
can end this window by delivering the result as soon as the liveness has passed. Both cases were reported through
the bug bounty program in December 2026 by agentjacker (agentjacker on GitHub).

**Rationale.** WP Ch.4: whatever stage they enter at, those on the correct side share equally per share; it also
specifies where bonds go when the creator does not report, when everyone reported wrongly and when nobody reported.

**Impact.** Early correct reporters and challengers are diluted by later ones, including by shares bought once
the result was certain; a share bought in that way on an option that nobody had backed takes the pool that the
treasury would have taken; the creator loses the 100 to the
winners when not reporting; the treasury takes the whole pool when everyone was wrong or nobody reported. Each
share is a real 100 payment.

### 2.3 One closing challenge of 100 prevents the local result from locking, and it is refunded on governance failure

**Behavior.** Reports and challenges must be made before E+108h, and the verification window expires before
E+120h at the latest. When the last report or challenge happens after E+96h, the window extends past E+108h. Any
market with a report that has not yet locked can be brought into this state: a challenge only has to name an option
different from the published result, nothing limits how often an address challenges, anyone may challenge (except
as 2.19 and 4.4 restrict the creator), and every challenge restarts the 12-hour window. One
address can challenge the published result R with another option and immediately challenge back with R (in one
transaction if it is a contract, so that nobody else can act in between); R is published before and after, and the
window has restarted. Repeated before each window ends, at most nine such pairs keep the market from locking until
E+108h. Then during [E+108h, E+120h) anyone (except a creator who did not report in the exclusive period; the
creator can never back Void) can make one closing challenge with an option different from the published result.
This sets a permanent "disputed" flag: the local result can no longer lock, and the market can only be decided by
UMA (delivered before E+120h) or by Community Sovereign Voting (E+168h). A closing challenge does not reset the
timer and does not change the published result. Because the bond pool is split per share (2.2), the address that
posted the pairs receives back, through its own shares on R, most of what it put on the other option: if R is
final, another address reported R and the only bonds posted after that report are this address's k pairs and its
closing challenge, it loses 100 in total whatever k when the creator reported R, and about 100/(k+1) when a backup
reporter did, because the creator's 100 then stays in the pool for the winners (2.2). On
governance failure non-creator bonds are refunded at face value, so the bonds that pushed the market into Community
Sovereign Voting cost nothing in that case.

**Rationale.** WP Ch.4 removes only two effects of a closing challenge: resetting the timer and triggering
settlement directly. The requirement that there be no valid challenge during the window still applies between
108 and 120 hours, so a running window cannot win locally once a closing challenge on a different option appears.
This removes the tactic of a last-moment report at hour 108 followed by a UMA dispute bond to pin a wrong result.
After E+120h closing challenges close and the local record is frozen.

**Impact.** When the published result was correct, winning traders wait until E+168h at the latest and carry the
risk of the vote; honest reporters' bonds are decided by UMA or the vote. Holders of losing positions can use this
path, in any market whose report has not yet locked, to try for governance failure and a full refund (2.5, 2.6).
Mitigated by:
UMA can still lock before E+120h (3.3); the closing-challenge window is only 12 hours, and a market that has
already locked cannot be challenged (`MarketLocked`), so the pairs have to be posted before each window ends; the
party needs up to 1,900 for the bonds, and if the final result equals the published option it loses at most 100 in
total, plus 100 for each of its challenges that another address answered before it did.

### 2.4 On governance failure the creator's 100 is forfeited even if the creator was honest, and all other bonds are refunded at face value

**Behavior.** Governance failure forfeits only the 100 the creator paid at creation, whether or not the creator was
honest. Every other bond is refunded at face value regardless of right or wrong: false reports, frivolous
challenges and delaying closing challenges lose nothing. Bonds the creator posted later through challenges or
closing challenges are also refunded at face value. Traders receive their full input (current principal plus
penalties paid); no protocol fee is taken and nothing is minted.

**Rationale.** WP Ch.5 (governance failure): the creator's 100 USDC bond is forfeited to the protocol treasury;
everyone else who posted 100 USDC in local reporting can claim it back in full; when all three paths fail the
system admits it cannot decide. Forfeiting only the creation-time 100 is the reading of that sentence.

**Impact.** The creator; the treasury (gains 100); wrong reporters and challengers (not penalized). This path is
reached only with zero votes or an exact tie, and not when UMA or the vote decides first.

### 2.5 The losing side's refund option: Void and governance failure turn a loss into a full refund

**Behavior.** On Void or governance failure every trader gets the full input back (including penalties paid), no
protocol fee is taken and nothing is minted, so winners get only their principal. A side that would lose money
on the result therefore turns its loss into a full refund if it can push the market to Void or governance failure.
Governance failure needs all three of: no local lock (nobody reported, or a closing challenge on a different
option, which paired challenges make possible in any market whose report has not yet locked, 2.3); no UMA lock (one
request per
option, 3.3; deliveries after E+120h are only recorded); and zero votes or an exact tie in Community Sovereign
Voting (2.6, 2.7). Local Void paths: the creator can never report, challenge or closing-challenge with Void; others
can challenge a published result with Void before E+108h (including the first 12 hours), closing-challenge with
Void in [E+108h, E+120h), or report Void as a backup reporter in [E+12h, E+108h) when nobody has reported; closing
challenges are not accepted if nobody reported before E+108h. UMA can assert Void and the vote can choose Void. If
nobody backed Void locally, the whole bond pool (including the creator's 100) goes to the treasury; if someone did,
the creator's share stays in the pool as a losing share and is split among those who backed Void.

**Rationale.** WP Ch.4: when no path produces a conclusion the system does not force a result and refunds in full.
Void means the market should have no winner; the two classes of conditions that require Void are fixed in the
contract (WP Ch.8), which also sets where the bonds go.

**Impact.** Winning traders lose their profit; the creator loses the bond and the fee share; stakers lose this
market's 40% fee share. Mitigated by: Void is correct only when its conditions hold; if the final result is another
option, the bonds on Void are lost and revealed votes for Void are locked (neither happens on governance failure,
2.4, 2.7); a tie requires exactly equal top counts; any path that decides first closes this one, although paired
challenges can keep the local path from deciding (2.3). The cost includes the bonds of the paired challenges and of
the closing challenge (up to 1,900 posted; all refunded on governance failure; if the published result is final, at
most 100 lost in total plus 100 for each challenge another address answered first, 2.3) and the UMA dispute bond.

### 2.6 Community Sovereign Voting has no quorum: plurality wins, and zero votes or a tie is governance failure

**Behavior.** At the end of the reveal period the option with the most votes wins, with no minimum participation.
Up to 255 options (including Void) can be voted on, and a plurality is enough, so any single non-zero revealed vote
can decide the result. A tie means the top counts are exactly equal (compared in the smallest unit). A case is
opened at the first commit; a case nobody commits to ends with zero votes and governance failure. Votes count at
the committed allowance, and the whole committed amount goes to the revealed option.

Combined with 2.3 this has the following consequence. In a market with a correct local report, paired challenges
followed by one closing challenge on a different option prevent local locking (2.3). If UMA does not lock a result
either, the market goes to the vote, and when very few votes are cast a single voter with any non-zero allowance
can make a losing option win. Settlement follows that result: the true winners' principal is paid out to the side
that actually lost. The challenger risks its bonds as described in 2.3 (normally 100, lost if the published result
wins in the end) and the voter risks only the lock in 2.8. Nothing in the contracts prevents this; it is countered
only by participation, since anyone with a voting allowance (4.5) can vote for the correct result in the same case.

**Rationale.** WP Ch.5: the option with the most votes when reveal ends wins; zero votes or a tie is governance
failure. A quorum would turn every thinly voted market into governance failure, which is itself the full-refund
outcome a losing side wants (2.5).

**Impact.** All traders and bond holders in markets that reach the vote, above all thinly traded and thinly
watched markets. Mitigated by: allowance from each address's stake balance at a single point 3 days before its
commit; at most one tenth of that balance per address per market (both are limits per address, not per token:
through several addresses the same tokens can back up to one vote per staked token in a market, 4.5); blind voting;
about 30 days of lock for wrong votes; a 100x dividend weight for correct votes, which rewards participation; cases
are public and every staker with a voting allowance (4.5) can vote.

### 2.7 Vote counts become public during reveal: commits from several addresses can be revealed selectively at the end, and exact ties can be arranged

**Behavior.** Committed amounts are public at commit time (`VoteCommitted` carries the allowance), and each
option's count is visible as soon as a vote is revealed; WP Ch.5 itself says the proportions gradually emerge. An
actor can commit from several addresses on different options and decide in the last block of the reveal period
which to reveal, in order to pick the winner or to arrange a tie. Ordering and censorship in the last block are in
the block producer's hands. Once a tie or zero votes (governance failure) results, all revealed votes go
unpunished whatever option they revealed; only the unrevealed part is locked. So arranging a tie has no voter-side
cost for the revealed votes beyond stake being in use and the stake having to be in each committing address at a
point 72 hours before its commit. On governance failure traders get principal and penalties back and non-creator
bonds are refunded, which gives holders of losing positions a motive. Because committed amounts are public, an
opponent can match any known large vote with an opposite commit of the same amount and decide at the end of reveal
whether to reveal it.

**Rationale.** For the voter, hedging across two addresses has the same expectation as a coin flip; revealing only
the leading side does not help, because losing and not revealing are penalized the same, so a rational hedger
reveals both and the margin is unchanged. Front ends and reveal services are expected to reveal all votes as soon
as the reveal period begins. The vote has no quorum; only zero votes or a tie are governance failure. The coin-flip
comparison holds for the boosts and locks themselves and, in dividends, for a holder with a small share of the
stake. Dividends are divided by relative weights (2.11), so for a larger holder one correct and one wrong vote pay
more than the average of two correct and two wrong votes, and the difference comes out of the other stakers'
shares, including those who voted correctly. Measured with 1,000,000 $UNRIG staked in total, 100,000 of dividends
released while the boosts were active and all other stake voting its whole allowance correctly: two addresses
with 100,000 staked each received 11,927 voting one each way, 20,000 both voting correctly and 2,062 both voting
wrongly (average 11,031); with 10,000 staked each, 1,092 against 2,000 and 168 (average 1,084). This was reported
through the bug bounty program in December 2026 by agentjacker (agentjacker on GitHub).

**Impact.** Winning traders and honest voters in markets that reach the vote: if a tie or zero votes is arranged,
the side that should win gets only its principal back. Mitigated by: the unrevealed part is locked until 30 to 31
days after the result and earns no dividends for 30 of them (2.8); the stake must be in each committing address at
a single point 72 hours before its commit (continuous holding is not required, 4.5); 10% per address per market,
which does not limit an actor using several addresses (the same tokens can count in each in turn, up to one vote
per staked token, 4.5); later honest reveals change the counts (a new top count clears the tie).

### 2.8 Voting penalties never slash principal: a wrong vote is locked for about 30 days without dividends

**Behavior.** A wrong or unrevealed allowance is locked until 30 days after the end of the 24-hour period in which
the result falls, that is 30 to 31 days after the result. During those 30 days it earns no dividends, and the
withheld dividends go back to the pool; until the end of the period in which the result falls it still earns the
1x base (4.7). The withheld dividends are not paid to the other stakers during those 30 periods: they are booked
back into the pool when the 30 periods end and, one period later, released over the following 30 periods to
everyone staked then, at their weights then, the penalized account included. An account therefore gets back,
later, a part of what was withheld that matches its share of the staking weight at that time, and a sole staker
gets back all of it. No code path confiscates staked principal. On governance failure revealed votes are not
penalized and earn only the 1x base dividend, without boost. The cost of attacking the vote is therefore mainly the
capital cost of holding and staking enough $UNRIG plus at most 30 days of dividends on the voted amount (less the
part that returns as above), independent of the size of the market being decided. A correct vote is one that
matches the final majority.

**Rationale.** WP Ch.5: stakers' returns are tied to the protocol's long-term health, so incentives point to the
correct outcome; when nobody can see how others vote, the only positive-expectation strategy is to vote for the
answer one believes is right; correct votes earn 100x, wrong votes are locked for 30 days.

**Impact.** Traders and bond holders in markets decided by the vote. Mitigated by the per-address cap of one tenth
of the lookback balance per market and the 3-day lookback (both apply per address and read a single point in time;
through several addresses the same tokens can back up to one vote per staked token in a market, 4.5), blind voting
and the boost for correct votes.

### 2.9 Blind votes can be proven to others and revealed by them: vote buying is verifiable

**Behavior.** Commit hashes are public (`commitHashOf`, `LensStake.votingBallot`). After the commit period a voter
can hand the salt to someone else to prove which option was voted, and anyone holding (option, salt) can reveal on
the voter's behalf. During the commit period a commit can be replaced or withdrawn; afterwards the hash is fixed.
Vote buying can therefore be verified and enforced; "nobody can see how others vote" holds only for voters who do
not disclose. If a salt is reused across a replaced and a replacing commit, the replaced vote can be recovered once
the new one is revealed.

**Rationale.** WP Ch.5: nobody can infer the vote from the encrypted commitment, and each vote can only be revealed
by its owner. Revealing for someone else is treated as a permissionless step: the option is inside the hash and a
reveal by someone else cannot change it. Every commit must use a fresh salt.

**Impact.** The outcome of Community Sovereign Voting. Mitigated by the per-address cap per market (one tenth of
the address's lookback balance; a limit per address, not per token, 4.5) and the lock for wrong votes.

### 2.10 Commit salts are derived off-chain; a salt that cannot be recomputed means the vote counts as unrevealed, and a leaked signature can reveal a voter's choices

**Behavior.** The contract stores only the hash, the option has at most 255 values, and secrecy and the ability to
reveal rest entirely on the off-chain salt. The reference front-end scheme signs a fixed EIP-712 message to derive
a base key and derives each salt from (market, counter, option). Consequences:

1. Wallets whose signatures are not deterministic (some hardware wallets, MPC, passkeys) and contract wallets
   cannot recompute the salt; if the backup code is also lost, the vote cannot be revealed and is penalized as
   unrevealed (locked until 30 to 31 days after the result, with no dividends on that allowance for 30 of them,
   2.8; unrevealed votes are penalized on governance failure too). The Ecosystem Fund votes through its operator
   and keeps its own salts.
2. Anyone who obtains that one signature (for example by getting the user to sign the same message on another
   site) can decode the user's options in every market of this deployment during the commit period.
3. Simulating a reveal with `eth_call` before sending it discloses the option and salt to the node operator.
4. Anyone holding the salt can reveal on the voter's behalf.

**Rationale.** The contract cannot check the salt's entropy; this is the client's responsibility. A public
derivation rule lets users reveal even if the official front end disappears; including the option in the
derivation means a miscounted counter does not leak the vote.

**Impact.** All voters, especially users of non-deterministic or contract wallets, voters tricked into signing,
and users of reveal services. Front ends are expected to sign twice and compare, fall back to a one-time backup
code if the signatures differ, check after each commit that it can be revealed, keep the derivation rule public
and versioned, never simulate reveals with `eth_call`, and leave reveal services off by default. Reveals can be
made at any time during the 24-hour reveal period and retried if they fail.

### 2.11 Voting boosts: 1+99n stacking, same-day correct votes merge, and self-created cases can farm boosts

**Behavior.** The 1x base counts once. When n correct-vote boosts apply to the same allowance at the same time the
weight is 1 + 99n: 199x for two (8.9); at most 30 whole-day keys can be active at once, for at most 2,971x.
Correct votes whose results fall in the same 24-hour period merge into one boost key with one 30-day countdown;
the boost is 99 × min(combined allowance, current stake − mis-voted amounts) (O-1), so two such votes are not two
independent boosts. Anyone can create a market with an obvious outcome, push it to the vote and vote correctly,
diluting the dividends of stakers who do not vote. A boost starts at the next period boundary after the result and
lasts 30 days.

**Rationale.** 100x describes the final weight of that allowance, including the 1x base. Boosts are relative
weights: the more people vote, the more they dilute each other, and every market is public, so anyone with a
voting allowance (4.5) can vote along. The only complete fix (paying voters only from the same case's losers)
would leave one-sided markets with no voters. Creating a case costs at least the 50 creation fee, plus gas. The
100 bond must also be posted: it goes to the treasury when nobody reports, and in a case decided by the vote the
bond pool that holds it is paid to the bond shares on the option the vote picks, all of which one party can hold
(to the treasury if there are none).

**Impact.** Stakers who do not vote see their dividend share diluted. Mitigated by the per-address cap per market
(one tenth of the address's lookback balance; through several addresses the same tokens can be committed, and
boosted, up to one vote per staked token in a single case, 4.5), public cases and the cost of creating one.

### 2.12 With zero opposing principal the exit penalty is zero, by the whitepaper's formula

**Behavior.** With opposing principal B = 0 the penalty B · ln(M ÷ (M − h)) from WP Ch.1 is zero. This is the
value the formula gives, not a separate rule; the code branch for it (`ExitMath.exitStep`) gives the same result
and avoids a division by zero. When only one option holds funds, exiting it is free; with B > 0 the penalty is at
least 1 smallest unit. The statements that net exit proceeds are strictly below input (WP Ch.1) and that
manipulation has a strictly positive cost (WP Introduction) are summaries; the formula is authoritative. Also,
when the market ends Void or in governance failure, penalties paid on exit are refunded in full (2.5), so the
first statement does not hold then either. While B = 0 the option's weight does not grow (apart from the rounding
effect in 2.18). This is one step of the same-block sandwich in 4.3.

**Rationale.** The formula gives zero when there is no counterparty; there is no counterparty and no weight
accrues.

**Impact.** Exits that are sandwiched using this step (4.3). Buy-ins by others can also be affected, through the
$UNRIG reservation (5.3): a buy-in on an option with no opposing principal can reserve up to the whole remaining
allowance and, while the opposing principal is still zero, exit in full in a later transaction at no penalty, which
releases its whole reservation; buy-ins ordered in between can get a truncated reservation or none.

### 2.13 When the majority is wrong, the cost of exiting approaches zero

**Behavior.** The total penalty for emptying an option, as a fraction of that option, is (B/W)·ln(1 + W/B), with B
the opposing principal and W the option's: 69.31% when equal, 4.65% when the option is 99 times the opposition,
0.69% at 999 times. Buying and exiting are open until `endTime`, which the creator sets, and the event may already
have happened before it. Example: 990 against 10; if the majority exits completely it pays about 46.05 in
penalties and the minority receives about 39.1 after the 15% fee, against about 841 had the majority stayed. The
narrative that losers cannot take the winners' money (WP Ch.1) largely fails when the majority is wrong.

**Rationale.** This is the mathematical consequence of continuous-integral pricing (WP Ch.1). At 0.69% the
statement that net proceeds are strictly below input still holds. WP Ch.1 addresses inflows, not exits.

**Impact.** Winners on the minority side get a smaller profit pool. The penalty rate rises as the exit proceeds.

### 2.14 1-wei dust positions: occupying empty options, taking the promoter ratio, and controlling whether zero winner applies

**Behavior.** The total weight an option emits per second is fixed by the formula: it is the other options' share of
the market's total principal (1 − p in WP Ch.1), so it does not rise with the option's own principal, and it is
shared by principal among those present. There is no minimum buy-in and up to 254 options. Hence:

- 1 wei in an empty option takes all of that option's weight while nobody else is there;
- 1 wei in each of 254 options makes the zero-winner rule (WP Ch.4) almost never apply; when an unpopular option
  wins, the dust holder takes all distributable profit, the traders' minted $UNRIG and the corresponding Early
  Rewards;
- buying with a second wallet that names the first wallet as promoter can push the promoter ratio close to 100%. A
  promoter equal to the buyer counts as no promoter (2.16), so the dust must come from another address; a creator
  acting as its own promoter is not restricted. None of this needs permission or much capital.

The principal that makes a dust position's option emit weight can be the dust holder's own. Measured: 0.01 on an
empty option and 10,000 of the same holder on the other option for 30 days; the 10,000 then exits at a penalty of
0.138, because the only opposing principal is the 0.01 (2.13); 100 is then bought on each option one day before
the end, and the dust's option wins. The 0.01 received 83.72 of the 85.12 distributable profit and the late 100
received 1.40; without the 10,000 they received 0.008 and 84.99. This was reported through the bug bounty program
in December 2026.

**Rationale.** The premium exists only while one holder is alone; as soon as others join it is diluted by
principal, which in equilibrium is just early entry. Taking everything with 1 wei only means nobody else was
willing to bear that option's risk at that time. Removing it would require changing "divided by the option's
principal" in the formula or adding a fixed minimum.

**Impact.** Later holders of the same option; creators (the promoter ratio is occupied, lowering the creator's
share to the 30% / 7.5% floor); the treasury (less zero-winner income). Everything is public and anyone can do it;
real capital takes nearly all of the option's weight from its entry on, but the weight the dust has already
collected stays with it.

### 2.15 Self-dealing in one's own market mints $UNRIG and Early Rewards; promoter ids do not stop a second wallet

**Behavior.** Create a market, buy F on both sides, report correctly in the first 12 hours with no challenge: the
cost is about 0.09F in protocol fees (0.06F to the staking pool, 0.03F to the treasury; the team takes no fee
share) plus the 50 creation fee, the 100 bond is recovered, and about 8F newly minted $UNRIG are received (traders
70% plus creator 10%, if the global allowance suffices). During the early phase each of these 8F also accrues 6.25
Early Rewards, about 50F more (capped at 5 billion, unlocked over 12 months afterward). The same capital can be
used repeatedly in one market: exiting the losing side in full and buying it again leaves each exit penalty
(F × ln 2 when both sides hold F) in the profit pool together with its reservation (5.3), so the minting grows
with the number of rounds at about the same fee cost per token, and nothing limits the rounds other than the
shared caps (reported through the bug bounty program in December 2026 by oni). $UNRIG is also voting power
in Community Sovereign Voting. Promoter registration is free and permissionless; a buyer's own address as promoter
counts as no promoter, but a second wallet registered as promoter is not stopped. A creator who uses its own
address as promoter is accounted normally: shares only move between the creator's two roles, the creator's share
falls by at most a quarter (40% to 30% and 10% to 7.5% are the floors), the total is unchanged, and the promoter
share also accrues Early Rewards. The statement in WP Ch.6 that only markets with real disagreement and real wins
and losses produce $UNRIG is not enforced by the contracts.

**Rationale.** It follows directly from the minting rules in WP Ch.6. Detecting the same person on both sides, or
two wallets of one person, is not possible. The cost is protocol fees actually paid, and the minted tokens use the
same 42.5 billion allowance (Early Rewards the same 5 billion).

**Impact.** Other $UNRIG holders are diluted; the distribution of Early Rewards, dividends and voting power;
creators (a promoter takes up to a quarter of their share). Mitigated by real fees, the shared hard caps, the early
phase ending at 1 billion of market minting, and the 12-month unlock.

### 2.16 Promoter economics: dust, exiting promoted positions first, and the self-promotion rule

**Behavior.** With a promoter, the creator's fee share is 40% minus the promoter's share (at least 30%), and its
minting share 10% minus the promoter's (at least 7.5%); the promoter's share is 10% of the fee (2.5% of minting)
times the promoter ratio. The ratio's denominator includes losing positions and the frozen weight of exited
positions. Registration is free and permissionless; an unregistered promoter address is booked as no promoter and
the buy does not revert. A promoter that is the buyer also counts as no promoter (pid 0): the buy goes through, and
no promoter record or `hasPromo` flag is set. This is by design: it stops buyers from promoting themselves to take
the creator's share. The whitepaper does not state it. The rule compares addresses only, so a second wallet
registered as promoter is not stopped (2.15). A promoter that is the market's creator is accounted as a
promoter: the creator claims in two roles, the creator share (40% minus the promoter deduction) and the promoter
share (10% within the promoter ratio), which together equal what the creator would get if the buy-ins naming it
had named no promoter, up to rounding (the creator deduction rounds up and the promoter share rounds down, so the
sum can be lower by up to one smallest unit per option it promoted, in the fee share and in the minting share);
the market then has a promoter, so the creator share also waits for finalization (5.4). Other promoters' shares
are deducted from the creator share either way, so with another promoter in the market the creator can get less
than if no buy-in had named a promoter.
Positions are keyed by (user, option, promoter id) and the user chooses which key to exit, so promoted keys can be
exited first; weight already accrued stays with the promoter, only later weight in the unpromoted key is affected.
Creators can also dilute promoters with unpromoted dust. In markets with promoters, promoters and creators can only
claim after every bought option has been finalized once, permissionlessly (up to 254 calls, 5.4);
without promoters the creator claims in full directly. In zero-winner and zero-weight settlements promoters get
only fee shares, no $UNRIG.
If the market's total allocation weight is zero, the promoter ratio is taken as zero: promoters receive no fee
share and the creator keeps the full 40%, even though a fee can exist. This is the case when no position in the
market gained weight (2.18), for example when only one option was ever bought and another option wins (zero
winner, the fee is 15% of the total pool), or when the only opposing position was bought and fully exited within
one second (the fee is 15% of its exit penalty). It is the limit of the weight rule: against a small opposing
position, the promoter of the larger side receives a correspondingly small share, because weight follows the risk
borne (WP Ch.7). Reported by cezo484 through the bug bounty program in December 2026.
The total allocation weight meant here is the weight that the contracts compute. Rounding of the accumulators can
make it positive where the exact value is zero (2.18). Measured: with 100,000 DAI on one option through a promoter
and an empty option winning, 1 wei added to the funded option 24 seconds before the end and 1 wei bought and
exited on the empty option 12 seconds before the end gave the funded option one unit; the ratio was then about 1,
and the promoter received 1,500 DAI minus 1 wei and the creator 4,500 DAI, instead of 0 and 6,000 DAI. The same
amounts result without any rounding when a second address holds 1 wei on another option naming the same promoter
(2.14).

**Rationale.** WP Ch.7: anyone can register as a promoter, without permission or fee. Allowing the creator as
promoter changes nothing in total (30% + 10% = 40% of the fee, 7.5% + 2.5% = 10% of minting). Money only moves
between creator and promoter; winners, stakers, treasury and team are unaffected, and dust competition is
symmetric.

**Impact.** Creators and promoters. Each share's ratio is fixed; finalization is permissionless; self-promotion by
the buyer is booked as no promoter, so it cannot make the creator wait for finalization.

### 2.17 Zero winner: the total pool goes to the treasury after the fee

**Behavior.** If nobody holds the winning option, the total pool (all remaining principal plus the penalty pool)
pays the 15% protocol fee as usual and the remaining 85% goes to the treasury. Nothing is minted and the
reservation is released in full, so promoters get only fee shares. As a share of the total pool: staking pool 6%,
creator 6%, treasury 3% plus the 85%, 88% in total, team 0. With a promoter at ratio 1, the promoter gets 1.5% and
the creator 4.5%; if the market's total allocation weight is zero, the ratio is zero and the creator gets the 6%
(2.16); rounding of the accumulators can make that weight positive (2.16, 2.18). The bond pool is distributed as
usual. The treasury has a direct interest in this outcome.

**Rationale.** WP Ch.4: in this case the total pool, after the protocol fee, goes to the protocol treasury, no
$UNRIG is minted and the reservation is released.

**Impact.** All buyers lose their principal and the treasury gains. Anyone can prevent it with 1 wei (2.14).

### 2.18 Zero total winning weight: treated as zero winner; winners get only principal, profit goes to the treasury, nothing is minted

**Behavior.** If the winning option has holders but their combined allocation weight is zero, the market is
treated as zero winner: winners get their principal back; the protocol fee (15% of the profit pool) is taken and
split among creator, staking pool, treasury and promoter as usual (the team takes no fee share); the profit after
the fee goes to the treasury; no $UNRIG is minted and the reservation is released (promoters get fee shares only,
and none if the market's total allocation weight is zero, 2.16).
It happens when no winning position gained weight while held: ignoring rounding, when no other option had any
principal during each holding period; with rounding, also when the opposition was so small that every weight
increment rounded to zero. The profit pool then consists essentially of earlier exit penalties. Rounding can also
work the other way: if other options held principal during those holding periods only within single seconds (bought
and fully exited in the same second), the whitepaper weight is exactly zero, but the market accumulator is rounded
down at every update, so the update in such a second can add up to one unit to the winning option's accumulator.
The winners who held across that second then have a small positive weight, and the market settles as an ordinary
win: they share the profit after the fee by that weight and $UNRIG is minted as usual, instead of the profit going
to the treasury and the reservation being released.

This rounding is not limited to that case, and its units add up. The market accumulator is updated, and rounded
down by less than one unit, at every buy-in, exit and finalization in the market that falls in a new second, on
any option. An option's own accumulator is updated only when that option is bought, exited or finalized, with one
rounding for the whole time since its last update. An option's accumulator can therefore end up to one unit higher
than the whitepaper's exact value for each update of the market accumulator in between, and up to one unit lower
for each of its own updates. A position's weight is its principal times the change of its option's accumulator
while it is held, so each unit counts in proportion to principal.

One unit is small. Against an option holding 100,000 DAI, 1 DAI on the other options makes that option's
accumulator grow by about 1e8 units per second, and 100 wei by about 1e-8 units per second. The rounding therefore
matters only while the principal on all other options is dust; any opposing position of real size outweighs it at
once. In that state it can decide how the profit, the minted $UNRIG and the Early Rewards are split between winners
of the same option, and anyone can drive it on purpose with 1-wei trades on another option, one per block. Measured
with the deployed layout:

- Two winners with 100,000 DAI each on the same option, a few million wei on the other option, and a profit pool
  from an exit penalty paid within one second. Exact weights give each winner about 50%. With 100 one-wei buys on
  the other option, 12 seconds apart, before the second winner entered, the first received 90.98% and the second
  9.01%. With a third party holding 1 DAI on the other option from the second winner's entry on, they received
  50.00% and 49.99%.
- 10,000 DAI held on the winning option for 28 days against 100 wei, then 990,000 DAI bought on it one hour before
  the end. Exact weights give the early holder almost all of the profit. The late buyer received 96.11% with no
  further trades (one unit at finalization) and 98.99% with 299 one-wei buys on the other option.

The same shifts result without any rounding from a small position held for a positive time (2.14). In the first
example, 1 DAI held on the other option before the second winner entered, and then exited at a penalty of 1 DAI,
gave the first winner 99.99%. In the second, 1 DAI held on the other option for the last hour gave the late buyer
98.99%.

The rounding also works downward, and that can be driven on purpose as well. An option's accumulator is updated
when that option is bought, and where the exact increment since its last update is below one unit, the update
adds either nothing or one unit, depending on the amounts. Buys of a few wei of an option, sized and timed so
that each update adds nothing, keep every position on that option from gaining weight, while weight gained
before stays. Measured: 1,000 wei on the other option and a profit pool from an earlier exit penalty; one winner
entered with 10 DAI and a second, 600 seconds later, with 1,390 DAI on the same option. With no further trades
they received 409.98 DAI and 414.86 DAI of the profit. With 58 buys of a few wei by the first winner (804 wei in
total), one every 1,500 seconds from the block after the second entered, they received about 824.8 DAI and
nothing. With the same buys, and 1e12 wei bought on the other option by the second winner in the last block
before the end, they received 5.90 DAI and 818.95 DAI. This case was reported through the bug bounty program in
December 2026 by dontfadegibran (@dontfadegibran on X).

A rounding unit can also make a market's total allocation weight positive where the exact value is zero, which
changes the promoter ratio (2.16).

A partial exit rounds within the same unit. The weight that is frozen with the exited part is rounded down, so
the remaining position keeps its exact pro-rata weight rounded up to the next unit; it never keeps more than it
had before the exit. Measured: two 1-wei positions on the winning option with a weight of one unit each, one of
which bought a second wei after the accumulator had moved and then exited 1 wei. Exact weights after that exit
are half a unit and one unit, one third and two thirds of the profit; the contracts kept one unit each, and each
position was paid half, the same amounts as when the second buy and the exit are not made. The reporter credited
as Chisiki! reported this through the bug bounty program in December 2026.

**Rationale.** $UNRIG goes to winners only, and the traders' 70% is split by allocation weight (WP Ch.6); with zero
total weight nobody can receive it, so nothing is minted and the reservation is released (WP Ch.4, Ch.6). Winners'
principal is returned before any fee (WP Ch.2). The alternative, splitting by principal among remaining winners,
would give the whole pool to the largest last-moment inflow, the opposite of WP Ch.1, where money cannot buy time
that has already passed.

**Impact.** Winners in such markets get principal only; the treasury takes the profit. The trigger is narrow and
the amounts come only from penalties. In the reverse case above, the winners who held across that second take the
profit instead of the treasury; under the whitepaper, any opposing position held for a positive time, even 1 wei
for one second, gives the same kind of settlement (2.14). Where the principal on all other options is dust, the
shares of winners of the same option, and the promoter ratio, can differ from the exact whitepaper values by any
proportion, in favor of the larger principal held across the rounded updates or, where an option's own updates
are made to add nothing, in favor of the weight gained before them. That the units add up over updates,
and what this does between winners and to the promoter ratio, was reported through the bug bounty program in
December 2026 by Sauqi Riyadi, Yoiioy, Rifqi Haikal (kudaliar), Zack and Dodik Wirahadi.

### 2.19 Void economics: the creator's address always loses its bond and the fee

**Behavior.** The creator's address can never report, challenge or closing-challenge with Void, so the creator's
own 100 is never on Void. Any Void outcome costs that address the 100 bond and the 50 fee with no fee share; since
only the creator can report in the first 12 hours, the creator has an incentive toward non-Void results. The
restriction is checked against the creator's address only: a second address controlled by the creator can back Void
like any other address, with a bond of 100 (a challenge of a published result before E+108h, including the
creator's own report; a backup report from E+12h if nobody has reported; a closing challenge). If Void is final,
that address is paid from the bond pool per share like any other Void backer; when it holds the only Void share it
receives the whole pool, 100 for each bond including the creator's: 200 if the creator's 100 is the only other bond
(so that the creator loses only the 50 fee and the fee share), and 100 more for each further bond. On Void no fee
is taken, nothing is minted and buy-ins are refunded at full input (including penalties paid); the bond pool is
split among those who backed Void, or goes entirely to the treasury (including the creator's 100) if nobody did.
Class A conditions (ambiguous, cannot be independently verified) involve judgment, and losing sides have a reason
to argue for Void. The Void terms are constants identical byte for byte to WP Ch.8.

**Rationale.** WP Ch.4 and Ch.8: the creator may not report Void at any local stage; the creator's bond stays in
the pool as a losing share, and if nobody backed Void locally all bonds go to the treasury.

**Impact.** Creators; winning buyers; the treasury. Mitigated by: between E+12h and E+108h anyone but the creator
can report Void if nobody has reported; the creator can be challenged with Void in the first 12 hours; UMA and the
vote can both choose Void; if the final result is another option, the bonds on Void are lost and revealed votes for
Void are locked (neither happens on governance failure, 2.4, 2.7).

### 2.20 Option names block only two ASCII spellings of Void; other spellings work as ordinary options

**Behavior.** Market creation checks that option names are non-empty valid UTF-8 and rejects names that, after
trimming leading and trailing spaces, horizontal tabs, line feeds and carriage returns, and after ASCII case
folding, equal "void" or "void (protocol option)". No other character is trimmed, so "void" with a form feed or
vertical tab at either end is accepted. Full-width characters, other Unicode look-alikes and spellings such as
"Void." are not blocked. The system Void is index n. If an ordinary option named like Void wins, it settles as an
ordinary option: fee taken, minting, losers not refunded. The creator is only barred from reporting index n, so
the creator can report such an option in the exclusive period.

**Rationale.** Names may repeat and may equal the title; the contract does not check meaning, and the creator's
text is the only authoritative text (WP Ch.3). A blacklist cannot list every look-alike; only the most common
collisions are blocked.

**Impact.** Buyers of such options who expect a refund; resolvers. Mitigated by: names that are exactly Void cannot
be created; UMA assertions use indices and state that only index n is Void, displayed as "Void (protocol option)";
local reporting and the vote both use indices.

### 2.21 The Ecosystem Fund stakes and votes like any holder

**Behavior.** The fund releases 100 million every 30 days (the first at deployment, 25 in all). The operator can
withdraw, stake and vote with released tokens like any holder; unreleased tokens cannot be moved by anyone. The
operator is a multisig fixed at deployment. The fund has no protocol permission: its voting allowance comes from
its released, staked tokens, with the 3-day lookback, the locked part deducted and at most 10% per market.
`stake`, `unstake`, `claimReward`, `commit`, `commitMany`, `withdrawCommit` and `reveal` are operator-only. Surplus
$UNRIG sent in by others can only leave through `sweep` and does not raise the allowance (1.16).

**Rationale.** WP Ch.6: the 2.5 billion is placed in a separate fund account at deployment and released over 25
months; apart from the monthly release the fund is an ordinary address.

**Impact.** Other stakers and voters in the same pool and cases; the same rules apply to all.

### 2.22 Early Rewards: the early phase, who receives them, and how much

**Behavior.**

- The phase runs from the deployment of `EarlyRewards` until `Token.minted()` (all versions' market minting,
  including treasury and team shares, excluding Early Rewards) reaches 1 billion.
- Only traders, creators and promoters receive them (the `mintVault` part of minting). Treasury and team shares do
  not, but count toward the 1 billion line.
- 6.25 Early Rewards per 1 $UNRIG minted (625 / 100).
- What counts is that the market settles within the phase, not that positions were bought within it; settlement
  order decides who uses the room below the line.
- The market that crosses the line counts only the part below it (`eligible = min(total minting, remaining below
  the line)`).
- At each settlement that mints, `MarketsSplit` calls `allocate` right after minting and records the market's
  total (`earlyIn`) once.
- While only this version mints, the 5 billion and the 1 billion line are reached together (80% × 1 billion × 6.25 = 5
  billion); the cap guards against rounding and misbehaving minters (2.23).

**Rationale.** WP Ch.6.

**Impact.** Traders, creators and promoters in markets settled within the phase; losers, treasury and team get no
Early Rewards. `quoteAllocate` is a pure function front ends can use; `stageEndAt()` and `allocated()` show the
phase and the accounted total. `quoteAllocate` caps `participantMint` at `totalMint` before applying the formula
given in `IEarlyRewards`; this version always passes `participantMint <= totalMint`, so the two agree, and a direct
caller passing a larger value gets the capped result.

### 2.23 The 5 billion Early Rewards cap limits the accounted total; accounted and minted amounts may differ

**Behavior.**

- `allocate` first books Early Rewards to the minter (`held[minter]`); the cap applies to the total booked
  (`allocated ≤ 5 billion`), and settlements after it is full get zero.
- When a user claims $UNRIG, the matching amount moves from the minter to the user (`credit`). If a credit exceeds
  what the minter still holds, it is truncated to the remainder and `CreditTruncated` is emitted, without
  reverting; on the normal path this does not happen (each claim is proportional and rounded down).
- Early Rewards matching $UNRIG that nobody claims (for example winners who never claim) stay with the minter,
  never reach a user and are never minted; the cap room they use is not returned.
- `Token` enforces a second 5 billion cap; `mintEarlyRewards` reverts beyond it.

**Rationale.** Booking, crediting and minting at unlock are separate steps, with an independent cap in `Token` at
the last step.

**Impact.** Total minted Early Rewards may be below 5 billion; reaching it requires every entitled user to claim.
`allocated()`, `credited()`, `claimedTotal()` and `heldOf(minter)` show the differences at any time.

### 2.24 Early Rewards are minted at unlock: 1/12 every 30 days after the phase ends; anyone can trigger a claim, which mints only to the user

**Behavior.**

- When a user claims a market's $UNRIG, the same transaction credits that market's Early Rewards proportionally
  (`earlyTotal` in the receipt), without minting.
- The phase end `endAt` is recorded once: when an `allocate` sees `minted() ≥ 1 billion`, or when anyone calls
  `markStageEnd()`.
- From `endAt`, 1/12 of the total credited unlocks every full 30 days, all after 12 periods, rounded down in
  between.
- Unlocking applies to the cumulative credited total, not per credit: amounts credited after the phase ends unlock
  the share for periods already passed at once; no new 12-month schedule starts.
- `claim(user)` can be called by anyone and mints only to `user`; it returns 0 without reverting when nothing is
  claimable.
- Unminted Early Rewards are not an ERC-20 balance: before unlock they cannot be transferred, staked or used to vote,
  and exchanges and wallets do not see them.

**Rationale.** Minting at unlock keeps lock logic out of the token and keeps locked amounts out of on-chain supply
and circulation.

**Impact.** Holders of Early Rewards; exchanges and data sites, which must also read `EarlyRewards` for supply.
`accountOf(user)` returns credited, unlocked, claimed and claimable amounts.

### 2.25 The early phase may never reach 1 billion, and then nothing ever unlocks; there is no time fallback

**Behavior.** The unlock schedule starts at the end of the phase, which ends only when market minting reaches
1 billion. If minting never reaches it, for example because markets stay quiet or because a minter holds the
remaining allowance in reservation without minting (1.1), credited Early Rewards stay locked and the unlocked
amount stays 0. There is no date-based fallback and no function that ends the phase before that. Market
minting includes what a minter registered later mints outside market settlement (1.1), so such a minter can
end the phase early; markets settled afterwards book no Early Rewards (4.10).

**Rationale.** WP Ch.6 defines the phase as ending when cumulative market minting reaches 1 billion; no time
fallback was added, which keeps Early Rewards tied to market activity.

**Impact.** Holders of Early Rewards. `stageEndAt()` is 0 while the phase is running; `minted()` shows the distance
to the line.

### 2.26 The protocol fee is 15% of the profit pool; the team takes no share; Void and governance failure pay none

**Behavior.**

- Normal settlement: fee = 15% of the profit pool, winners' distributable profit = 85%. Zero winner takes 15% of
  the total pool (2.17); zero winning weight takes 15% of the profit pool and the rest of the profit goes to the
  treasury (2.18).
- The fee is split: creator 40%, staking pool 40%, treasury 20%. The team takes no fee share and never appears as
  a stablecoin or ETH payee in `Paid`; it receives only 5% of minting. A promoter takes part of the creator's share
  (2.16).
- Each share is rounded down; the three can be a few wei short of the total, and the remainder stays in the
  contract (5.2).
- Void and governance failure take no fee and mint nothing (2.19, 2.4).

**Rationale.** WP Ch.2.

**Impact.** Winners, creators, stakers, treasury. The ratios are constants in `Settlement` and cannot be changed;
`previewClaim` uses 15%.

### 2.27 Market creation costs a 50 creation fee and a 100 bond; every bond is 100; both are constants

**Behavior.**

- Creating a market costs 150: the 50 fee goes to the treasury in the same transaction and is never refunded
  (whatever the outcome: normal, Void, governance failure or nobody reporting); the 100 is the creator's bond share
  in the market's bond pool.
- Each backup report, challenge and closing challenge is also 100; the bond pool is shares × 100.
- Fees and bonds are charged in the stablecoin (actually DAI, 3.9) as constants that do not change with market
  size, ETH price or gas.
- Governance failure forfeits the creator's 100; other bonds are refunded at face value.

**Rationale.** WP Ch.3.

**Impact.** In small markets the 150 creation cost can exceed the market's funds; in large markets a 100 challenge
is small relative to the profit pool. Each bond is 100; except on governance failure (2.4), a bond on an option that
is not final is lost to the shares on the final option or to the treasury (2.2); a
party that also holds shares on the final option receives part of it back (2.3). `CREATE_FEE() == 50e18` and
`BOND() == 100e18` are checked at deployment.

### 2.28 Bond claims are two items: posted bonds (`BOND`) and the creator bond (`CREATOR_BOND`) are claimed separately

**Behavior.**

- Claim kinds 0 to 4 are valid; 5 and above revert `InvalidClaimItem`. `BOND` (kind 1) pays only bonds the claimant
  posted (role `BOND_HOLDER` in `Paid`); `CREATOR_BOND` (kind 4) pays only the creator's bond share (role
  `CREATOR_BOND`). Their claimed bits are bit 1 (value 2) and bit 3 (value 8); they are independent and can be
  claimed separately or in one batch.
- An address that is both creator and a bond poster (for example challenging in its own market) must claim both
  items; claiming `BOND` does not include the creator share.
- Each is rounded down separately.
- `CREATOR_BOND` returns `NOTHING_OWED` when the claimant is not the creator, the creator's report is not on the
  final result, the whole bond pool went to the treasury at settlement, or on governance failure (the creator's 100
  is forfeited).
- On governance failure `BOND` refunds the claimant's own bonds at face value.

**Rationale.** Splitting one payment of two amounts gives each its own claimed state, so a partial claim cannot
block or double-pay the other.

**Impact.** Addresses with overlapping roles; front ends must send two claim items for them. `claimBreakdown` and
`entitlementOf` return the parts separately (`bondPart`, `creatorBondPart`); `claim` returns each item's status
(`ItemResult`), and a `NOTHING_OWED` item does not revert a batch in which another item pays, but if every item
in the batch is `NOTHING_OWED` or `ALREADY_CLAIMED`, the whole call reverts `NothingToClaim`.

## 3. External Dependencies

### 3.1 External addresses and parameters are fixed at deployment; a wrong value cannot be corrected, and a wrong Optimistic Oracle address is the most serious

**Behavior.** Every external address and parameter is `immutable` with no setter:

- `UmaAdapter`: the Optimistic Oracle V3 (OO), the bond currency WETH, `IDENTIFIER`, `LIVENESS`; the UMA adapter
  address in `Admin`;
- `Converter`: USDC, DAI, WETH and the PSM (its pocket and conversion factor are read from the PSM at
  construction);
- `PriceOracle`: the Chainlink feed, the Uniswap pool, the ETH token in the pool, the averaging window and the
  staleness limit;
- `MarketsSplit`: `STABLE`, `ETHLIKE`, `NATIVE_WRAP`;
- the `EcosystemFund` operator; the token owner, Ecosystem Fund, Early Rewards and genesis minter in `Token`; the
  owner, treasury and team in `Admin`.

The constructors check only locally: `UmaAdapter` that its four addresses are non-zero; `PriceOracle` decimals and
that the pool contains the ETH token, but not that the feed is ETH/USD or that the pool's other side is a dollar
stablecoin; `Converter` that the PSM's `gem`, `dai` and conversion factor match USDC and DAI; `MarketsSplit` that
`STABLE`, `ETHLIKE` and the token have 18 decimals; `EcosystemFund` only non-zero. Whether `STABLE` is DAI,
`ETHLIKE` is WETH9 or the operator is the intended multisig is not checked on-chain, and a consistent but wrong
set of contracts passes every constructor.

The OO matters most: the UMA result callback accepts only the OO. If the OO is a working contract controlled by an
attacker, it can, during [E+48h, E+120h), open and confirm its own assertions for options not yet requested in
markets not yet locked (choosing the bond it charges itself), and confirm requests still pending. If the OO is an
unusable address, requests revert and the UMA path of the version is unavailable.

**Rationale.** WP Ch.9: contract logic is fixed at deployment. A switchable PSM slot would let an owner route
payments to a fake PSM, a privilege outside the whitepaper's list. With a fixed UMA adapter the team has no way to
replace the arbitration source (it can stake and vote like any holder, 1.9, 2.21); a different one can only apply
to new markets in a later version. Fixed treasury, team and operator addresses protect against changing payees
after a key is stolen.

**Impact.** Depends on which value is wrong: wrong OO, the version's UMA results are decided by that address;
wrong DAI, USDC or PSM, funds move through the wrong contracts; wrong adapter WETH, UMA requests revert; wrong
feed or pool, $UNRIG reservations and ETH conversion are wrong; wrong operator, the wrong party controls the
fund's 2.5 billion. The only remedy is a full redeployment. Every external address is checked at deployment
(section 7), with the OO first, together with PSM consistency, Uniswap `observe`, both price sources and a UMA minimum
bond above zero; these checks cannot catch a consistent but wrong configuration.

### 3.2 A UMA result is final once delivered; a wrong result cannot be corrected within the version

**Behavior.** If the market is not locked locally and a UMA result is delivered before E+120h, the option UMA gives
becomes the result irreversibly. After that local reports, challenges, closing challenges and new UMA requests
revert, and Community Sovereign Voting does not start. This holds for an undisputed wrong assertion and for a wrong
result from UMA's DVM vote alike. The adapter checks only that the caller is the OO and forwards UMA's decision
unchanged. The version has no pause, liquidation, override or adapter replacement. An assertion is secured only by
UMA's minimum bond at the time and by whether someone disputes it during liveness. The whitepaper's idea that the
failure of a single system never ends truth discovery holds for UMA producing no result, not for UMA producing a
wrong one.

**Rationale.** WP Ch.4: the three paths depend on different participants and economic systems, and the first to
reach finality locks the result irreversibly; WP Ch.9: logic is fixed at deployment. Using UMA's minimum bond avoids
deterring disputers with large bonds; WETH instead of USDC avoids a freezable bond. A different arbitration source
can only be used by a later version for new markets.

**Impact.** Traders who backed the true outcome and bond holders on the correct option in a market UMA locks
wrongly. Mitigated by: anyone can dispute on UMA with an equal bond during liveness (unless UMA governance has made
disputes impossible, see 3.5); DVM results after a dispute usually arrive after E+120h and are only recorded; the
UMA window opens at E+48h, so when the creator reports honestly and nobody challenges, the market is already locked
locally between E+12h and E+24h and UMA requests revert; the assertion text includes the Void terms and the full
market text.

### 3.3 Each option can be sent to UMA only once; with DVM timing, about half a minimum bond can disable UMA for an option

**Behavior.** Each (market, option) can be requested from UMA only once, permanently, whether the earlier request
was resolved false, late or ignored. A disputed assertion goes to the DVM vote, and the dispute itself is not
reported to this protocol (`assertionDisputedCallback` only emits an event). A confirming DVM result delivered at
or after E+120h is recorded as late, a rejecting one as rejected at any time; either way that option's UMA slot is
spent. A DVM round is 48 hours and new requests are voted in the next round, so a disputed assertion resolves about
48 to 96 hours later; anyone can dispute, not only the asserter; rounds without quorum roll over, and a request
that rolls too often is deleted and never calls back; the bonds of both sides then stay at UMA. Tactic: be the
first to assert an option after about E+72h and dispute it oneself during liveness; even the fastest DVM result
then lands after E+120h. Under UMA's rules the winner of a dispute gets back twice the bond minus a 50% burn, so
asserting and disputing oneself costs about half a bond plus gas whatever the DVM decides. If the correct option
was already asserted by someone else, the attacker can only dispute that assertion and loses a full bond if the DVM
upholds it. Early assertions disputed early can still be delivered before E+120h. The order of requests at exactly
E+48h is set by the block producer. WP Ch.4 says the creator can neither control nor prevent this path; see 8.3.

**Rationale.** WP Ch.4 forbids repeated requests for the same option. Allowing them would only reduce the cost of
the attack to one bond per liveness period; honest parties still have local reporting, closing challenges (for
markets with a report before E+108h) and the vote. Timing is judged by when the result reaches this protocol,
because judging by UMA's internal times would need another layer of external reads and could conflict with a
local lock.

**Impact.** The side that wants a quick UMA decision in a disputed market. The market is then decided by the vote
(or refunded on governance failure) and settles after E+168h. No funds change hands as a direct result. Other
options (including Void) can still be requested once each; self-disputers lose money; UMA settles its own bonds
normally when this protocol records a late result.

### 3.4 UMA liveness is fixed; the deployed value is 43,200 seconds (12 hours). Too long makes every undisputed assertion late, too short leaves honest parties no time

**Behavior.** `LIVENESS` is a constructor parameter without range checks and cannot change. Requests open at E+48h
at the earliest, so with a liveness of 72 hours or more an undisputed assertion settles at E+120h or
later and is always recorded as late, in every market of the version; an assertion disputed early can
still be resolved by the DVM and delivered before E+120h (3.3). In general, with liveness L an undisputed
assertion can lock a result only if it is made before E+120h − L and someone settles it before E+120h.
The shorter L, the sooner an undisputed assertion, right or wrong, can be settled by anyone and lock the market,
possibly ahead of a running 12-hour local verification window; honest parties must watch and dispute every
assertion in every market within L. The deployed value is a configuration value, 43,200 seconds (12 hours),
aligned with the 12-hour local verification window; it does not appear in the source.

- The unit is seconds: a configuration of 12 means 12 seconds, and the constructor does not check it.
- OOv3 does not check liveness either: with 0 an assertion cannot be disputed and settles as true in the same
  block. The lower bound rests on configuration and deployment checks only.
- The upper bound must include the settlement delay s: with L + s ≥ 72 hours no undisputed assertion is delivered
  before E+120h.
- A wrong assertion must be disputed even if it expires after the local deadline. If an honest local result is
  published in [E+96h, E+108h) so that its deadline D falls in [E+108h, E+120h), an attacker can assert a wrong
  option before E+108h (expiring after D and before E+120h), then make a closing challenge on some other option in
  [E+108h, D), which marks the report disputed so it can no longer lock locally; the assertion then locks the
  market once settled. A closing challenge on the published option by the honest side is rejected
  (`SameOptionAsCurrent`), so disputing on OOv3 is the only remedy.
- An honest assertion must be made before E+108h − s, or it is only recorded as late and the slot is spent.

**Rationale.** The whitepaper does not specify liveness. The 72-hour upper bound follows from the window
arithmetic; the lower bound trades the speed of the UMA path against the time left for disputes.

**Impact.** Every market in the version. Operationally, UMA assertions for this protocol are monitored with alerts,
a person decides whether to dispute (there is no automatic disputing), wrong assertions are disputed even when they
expire after the local deadline, and assertions are settled on OOv3 after liveness so that the result is delivered.
At deployment `LIVENESS` must equal the configured value and be below 72 hours.

### 3.5 Decisions of UMA governance affect this version; if UMA removes the identifier, assertions can no longer be disputed

**Behavior.** The minimum bond, the WETH collateral whitelist, the identifier whitelist and DVM migrations are
decided by UMA governance; OOv3 itself is not upgradeable, and this version stays with the deployed one. The
adapter reads the minimum bond for every request: it reverts when it reads 0, and payment must match exactly, so a
request signed before UMA changes the minimum must be resent. Disputes use UMA's default DVM. Bonds are returned or
forfeited by UMA directly in WETH, not through this protocol, and are not part of protocol claims. A UMA result
reaches this protocol only when someone calls OOv3's settlement function, and its time is that transaction's block
time. The callback path has no try/catch; when this protocol receives a false, late, already-locked or repeated
result it only records it and does not revert (the adapter only emits an event for unknown assertions). Whether the
identifier is whitelisted can only be checked on mainnet: at the time of the pre-release mainnet-fork check,
`ASSERT_TRUTH2` was whitelisted and OOv3's default `ASSERT_TRUTH` was not.

OOv3 works with its own copies of the identifier whitelist, the collateral whitelist, the final fee and the address
of UMA's voting contract. If UMA governance removes an entry, changes the fee or moves to a new voting contract,
OOv3 goes on using its copies until its `syncUmaParams` runs for the entry concerned. Anyone can call it. UMA
governance also runs it when it changes OOv3's own settings, but not necessarily for the entries this protocol uses.
If a removed entry is listed again, the next request renews that copy by itself. A dispute is also checked by the
voting contract itself. If UMA governance removes the identifier:

- until someone syncs, new assertions are still accepted, but nobody can dispute them;
- assertions already in liveness can no longer be disputed, with or without a sync;
- an assertion that nobody could dispute is settled as true after liveness, so a wrong one can lock the market to a
  wrong option (3.2);
- after a sync, new requests revert;
- a dispute made before the removal is still decided by the vote.

If UMA's voting contract stops accepting requests from OOv3, assertions are still accepted but cannot be disputed,
and a sync does not change that. After a move to a new voting contract, disputes revert only until someone syncs,
which the disputer can do in the same transaction. Removing WETH only stops new requests, once synced; assertions
in liveness stay disputable. Statements in this document that anyone can dispute an assertion assume that none of
these cases applies.

Measured on a mainnet fork against UMA's contracts in December 2026. With the whitelist's owner removing
`ASSERT_TRUTH2`: an assertion made before the removal and one made after it could not be disputed ("Unsupported
identifier") and both settled as true after 12 hours; after `syncUmaParams`, a new assertion reverted. After UMA's
voting contract was marked as migrated, disputes reverted ("Contract migrated") for a pending assertion and for a
new one, and the pending assertion settled as true after 12 hours; once UMA's Finder pointed at a new voting
contract and `syncUmaParams` had been called, the pending assertion could be disputed again. After WETH was removed
from the collateral whitelist, assertions were still accepted and could be disputed until `syncUmaParams` was
called; from then on requests reverted ("Unsupported currency") while the minimum bond still read above zero.
After a change of the final fee, the minimum bond that OOv3 reports, which is what the adapter reads, changed only
at that call. That assertions cannot be disputed after the identifier is removed was reported through the bug
bounty program in December 2026 by agentjacker (agentjacker on GitHub).

**Rationale.** WP Ch.4: the requester posts an arbitration bond as UMA requires, returned if correct and forfeited
if overturned, and the funds never pass through Unrig's pools. The bond is UMA's current minimum and cannot be
overpaid. A reverting callback would lock the bond on UMA's side and make a wrong assertion impossible to dispute,
so "rejecting" a result is implemented as "not applying it, without reverting". There is no try/catch because with
one, too little gas could be swallowed as "delivered" and a result could be lost cheaply.

**Impact.** UMA requesters pay ETH at the current minimum and get WETH back. If UMA governance removes WETH or the
identifier and OOv3 has been synced, new UMA requests revert in all markets, which then rely on local reporting or
the vote; assertions already in liveness still settle and can lock their markets. If UMA governance makes disputes
impossible as described above, a wrong assertion in a market that is not yet locked is confirmed without opposition,
and traders who backed the true outcome and bond holders on the correct option lose as in 3.2; markets already
locked are not affected. No user can cause this: it takes a decision of UMA governance, which is visible on-chain
before it is executed. Mitigated by: wrong assertions can be disputed before the decision is executed; anyone can
call `syncUmaParams` right after it; a local report made before the assertion and not challenged locks the market
first. Local reporting and the vote do not depend on UMA; front ends can read the minimum bond; settlement on OOv3
cannot be blocked by this protocol. At deployment the minimum bond must be above zero and the identifier
whitelisted (checked once).

### 3.6 UMA assertions include the full market text: request gas grows with text length

**Behavior.** A UMA request reads all text chunks of the market and sends OOv3 a protocol header, the Void terms
(1,021 bytes) and, after a marker line and with no end marker, the creator's full text (title, description, all
option names). Market text has no maximum length other than the gas limit of the creation transaction; the title,
the description and each option name must be non-empty (`EmptyTitle`, `EmptyDescription`, `EmptyOptionLabel`) and
valid UTF-8 (`InvalidUtf8`); apart from the option names that 2.20 blocks, any such text, including bidirectional
control characters, is accepted and appears unchanged in the assertion UMA voters see. The gas of a UMA request is
therefore set by the creator's text (its length and the number of options), an exception to the principle that a
user's gas does not depend on quantities outside the user's control (another is the staking catch-up, 5.6).
Measured on a mainnet fork with the deployed contracts and UMA's Optimistic Oracle V3, a request costs about 0.5
million gas for two options and a 100-byte description, about 0.8 million for a 20,000-byte description and about
0.95 million for the longest description that can be created (about 29 KB); with 254 options it costs about 2.0 to
2.25 million (about 6,200 gas per option). The largest request measured is about 2.25 million gas, within the
design target of at most 12.5 million. The quality of UMA's decision depends on how voters read the text and the
Void terms.

The assertion does not state the market's opening time or `endTime`, and its notice on verifying the text does not
mention them; they are read with `brief(mid)` for the market id that the assertion gives. For a market whose text
refers to its own expiry without stating a time, or states a time that differs from `endTime`, the text in the
assertion alone does not give the time that decides the answer, and two markets with the same text and different
`endTime` produce assertions that differ only in the market id. This was reported through the bug bounty program
in December 2026 by koyop.

**Rationale.** With the full text in the assertion, UMA voters need not look elsewhere; with only a hash, if such
assertions were systematically resolved false, every assertion would become a positive-expectation target for
disputers. Because the creator writes the text and the assertion must carry it, this is an exception. Interfaces and
indexers escape bidirectional controls when displaying; UMA assertions carry the original text.

**Impact.** UMA requesters pay gas that grows with the text and with the number of options. Creation is bounded by
the per-transaction gas limit at a much higher cost per byte (the text is stored as contract code): measured, about
570 gas per byte of ASCII text and about 1,080 per byte of non-ASCII text. This bounds text size: with two short
options the longest description that can be created is about 29 KB of ASCII text or about 15 KB of non-ASCII text,
and with 254 options about 4.7 KB when each option name is one byte, less with longer names; a longer text reverts
at creation. Under current gas rules no text that can be
created brings a request near the per-transaction gas limit; if a request ever exceeded it, the market's UMA path
would be unavailable and it would rely on local reporting or the vote; the assertion includes an anti-injection
notice, the text hash and where to read the text on-chain. The notice refers to "the final LABEL line", which is
the protocol's line followed by the asserted option's creator-supplied label; a label containing line breaks can
therefore put further lines that look like LABEL lines after it. The contracts never parse the text (an assertion
is bound to its market and option index by typed fields), and the notice already states that creator text may
imitate such lines.

### 3.7 The ETH price takes the lower of two sources, and an unavailable source gives 0; sources and forwarded gas are fixed, so external changes can silently stop $UNRIG reservations for ETH markets

**Behavior.** The $UNRIG reservation for an ETH buy-in uses the lower of the Chainlink price and the Uniswap
time-weighted price. If either source is unavailable (call fails, malformed return, non-positive price, a round
without a timestamp or with `answeredInRound` below `roundId`, timestamp in the future, older than the staleness
limit, multiplication overflow, a time-weighted tick outside the valid range), the price is 0: the buy succeeds but
reserves nothing, without notice to the user; who receives less $UNRIG as a result is described in 5.3. Reads
forward a fixed amount of gas (300,000 to Uniswap, 150,000 to Chainlink); if too little gas remains to forward it
in full, the whole transaction reverts. Sources and parameters are fixed. External changes that could disable a
source for a long time: Chainlink retiring or migrating the feed (readings go stale); Chainlink replacing the
aggregator behind it with different gas use or return format; the pool's observations not covering the averaging
window; a future hard fork raising opcode prices beyond the forwarded gas. The constructor checks neither that the
feed is ETH/USD nor that the pool's other side is a dollar stablecoin. The feed's number of decimals (8) is read
once, at deployment: if a later aggregator behind the feed used fewer, the price would read too low by powers of
ten and reservations would shrink accordingly; if it used more, only the Uniswap price would count.

**Rationale.** WP Ch.6: take the lower price, because a low quote only mints less while a high one could exhaust
the minting allowance in one buy-in; if either quote is unavailable, trading continues without a reservation.
Reverting the buy-in would contradict "trading continues", and a stale price could mint too much. A longer window
is harder to push up and slower to follow real price rises; minting less is acceptable. A user who supplies too
little gas gets a revert, which does not count as "unavailable".

**Impact.** $UNRIG minting in ETH markets for traders (70%), creators (10%, of which a promoter can take up to
2.5%), treasury (15%) and team (5%), and the Early Rewards that follow it. Funds are not affected. Pushing the price
up requires both sources to read high; pushing it down or disabling a source only reduces minting. Mitigated by:
lower of two; the contract's own rounding and exponent bounds on the Uniswap side lean low, by at most about 0.01%,
while the pool's rounding of its tick can raise the price by less than one tick (0.01%); the time-weighted window;
anyone can call the pool's function to extend its observations; both sources' status is readable through the lens;
both must be available at deployment (checked once).

### 3.8 `PriceOracle`'s gas limits and error margin are compile-time constants

**Behavior.** `G_UNI = 300,000` and `G_CL = 150,000` were set with margin over estimated cold-read costs; a larger
value only raises the minimum gas limit of ETH buy-ins, which pay only for gas actually used. `EXP_REL_ERR = 1e6`
(a relative margin of 1e-12) is subtracted from the `expWad` result. All three are constants and cannot change
after deployment. If a gas limit were too small, that source would fail on mainnet every time and no ETH buy-in in
the version would reserve $UNRIG.

**Rationale.** The error direction follows the lower-price rule of WP Ch.6. During the audit an error bound for
`expWad` valid for all inputs was established (a relative error below 2.72e-20 before the result is rounded down to a
whole unit, far below the 1e-12 margin), and a mainnet-fork check before release read both sources successfully with
these gas limits.

**Impact.** As in 3.7: $UNRIG reservations in ETH markets. Both sources must be available at deployment, which
catches gas limits that are clearly too small but not marginal cases or later changes; changing a constant
requires a new version (6.2).

### 3.9 "USDC-denominated" markets, and creation fees and bonds in all markets, are held and paid in DAI

**Behavior.** USDC-denominated markets account and settle in DAI internally: principal, penalties, protocol fees
and staking dividends are held and paid in DAI. In all markets, including ETH markets, the 50 creation fee, the
creator's 100 bond and every 100 backup-report, challenge or closing-challenge bond are collected and held in DAI,
and forfeits and claims are paid in DAI. Users may enter and exit with USDC, converted 1:1 to and from DAI through
Maker's LitePSM; when the PSM is unavailable only DAI works. DAI cannot be frozen, but that addresses freezing, not
value: a DAI depeg, Maker / Sky governance changes or an emergency shutdown are borne by users, and the protocol
has no way to switch currency. Sky has launched USDS; this protocol uses only DAI and the DAI LitePSM. That the DAI
contract has no freeze function and is not upgradeable is an external fact to be checked on mainnet.

**Rationale.** WP Ch.9: if the settlement asset could be frozen by an outside entity, the protocol's funds would
depend on a central authority's goodwill; DAI is the longest-running decentralized stablecoin on Ethereum and
nobody can freeze it. The USDC route is strictly 1:1 and the DAI route always works.

**Impact.** Everyone in USDC-denominated markets; creators, reporters and challengers in all markets; the stablecoin
part of staking dividends; the treasury. Amounts in DAI do not change, their dollar value moves with DAI. On the
DAI route, incoming payments go through `Converter.pull`, which for DAI is a single `transferFrom` from the payer
to `Markets` (the payer's DAI allowance is therefore given to the `Converter`) and calls neither the PSM nor USDC;
DAI payouts are sent directly by the contract that holds the funds. The DAI route is unaffected by the PSM or
Circle; USDC entry and exit are exactly 1:1 and remainders below 1e-6 USDC are paid in DAI to the user; the
protocol keeps no USDC. `STABLE` must be DAI at deployment.

### 3.10 The USDC route depends on Maker's LitePSM and on Circle; the PSM address is fixed

**Behavior.** USDC entry requires a whole number of USDC units and a PSM with entry fee 0, not halted and with
enough DAI buffer; exit requires exit fee 0, not halted, and enough USDC balance and allowance in the pocket. If
any condition fails (even a 1 bp fee), the transaction reverts. Circle freezes or pauses: a frozen payer only
affects the payer's own entry; a frozen recipient only affects that recipient's USDC payout; a frozen `Converter`
stops USDC entry for everyone; a frozen PSM or pocket, or a global USDC pause, stops the USDC route entirely. If a
USDC upgrade makes received amounts mismatch, the call reverts. If an upgraded USDC called the recipient during a
transfer, a staker claiming dividends in USDC and ETH together could call `inject` from inside that transfer:
`StakeLedger` has by then booked both parts as paid but still holds the ETH part, so that part would be credited to
the dividend pool a second time and later ETH dividend claims would fall short by the same amount in total. The
current USDC implementation makes no such call; DAI and WETH9 make none and cannot be upgraded. Market funds and
staked $UNRIG are held by other contracts and are not affected. The PSM and pocket addresses are fixed, and the
`Converter` grants the PSM maximum DAI and USDC allowances at construction. Deadlines (for example challenges
before E+108h) are not extended when the USDC route is unavailable; DAI must be used instead.

**Rationale.** Any design that satisfies WP Ch.9 has this external dependency; a switchable PSM slot would be a new
privilege; fee changes are far more common than halts. Funds not getting stuck comes first: the protocol does not
switch currencies for users, and previews match payouts to the smallest unit. Anyone other than Maker, Circle or
the holder of the pocket's key can close the USDC route only by draining one side of the PSM (tying up a large
amount of idle USDC or DAI) or, once Maker has cut the PSM's debt limit, by burning its DAI buffer, and that only
closes a convenience route; nobody can close the DAI route.

**Impact.** Users entering or exiting with USDC; reporters and challengers paying bonds with USDC near a deadline.
If the PSM is permanently halted or retired, existing USDC-denominated positions of the version can only be
claimed in DAI. The DAI route is always available; query functions predict each failure reason; failures revert
entirely, with no partial fills and no USDC left behind.

### 3.11 ETH markets hold WETH internally; a payout to a recipient that rejects ETH reverts

**Behavior.** Native ETH buy-ins are wrapped into WETH; protocol fees to the treasury and the staking pool are paid
in WETH. When a user chooses native ETH on exit, the contract unwraps and forwards all remaining gas to the
recipient; if the recipient rejects ETH or gas runs out, the transaction reverts and the user must choose WETH.
UMA bonds are also wrapped into WETH. That WETH9 is not upgradeable, has no admin and cannot freeze is an external
fact checked on mainnet. WP Ch.9 says ETH-denominated markets settle directly in ETH; internally they hold WETH.

**Rationale.** WETH cannot be upgraded or frozen, so the freezing risk WP Ch.9 guards against does not arise.
Settlement never sends native ETH, so a protocol address that rejects ETH cannot block settlement. Native ETH is paid
only in the user's own transaction and a failure affects only that user; the protocol does not silently switch to
WETH or record a pending payment.

**Impact.** Contract-wallet users that cannot receive ETH; the treasury and stakers receive WETH. Exits can choose
WETH; the two failures report distinct errors.

### 3.12 The fixed-point math library is an unmodified upstream file

**Behavior.** `src/lib/FixedPointMathLib.sol` is the unmodified file from Solady tag v0.1.26 (commit
acd959aa4bd04720d640bf4e6a5c71037510cc4b), sha256
bb0c06fe117d69df9bff7baf442255aa114e1c01d1ebe077213e2eb4e06ae2d6. Deployable contracts call seven of its
functions: `fullMulDiv`, `mulDivUp`, `mulDiv`, `lnWad`, `fullMulDivUp`, `log2` and `expWad`, at 16 call sites in
`ExitMath`, `PriceOracle`, `Settlement`, `Markets`, `MarketsSplit`, `EarlyRewards` and `StakingGlobal` (calls in
`_BuildCheck.sol` are for size measurement only and are not deployed). Exit penalties use `lnWad`, ETH price
conversion `expWad`, Early Rewards `fullMulDiv`, and bitmap lookups `log2`. Which upstream commit earlier audits of
the library covered, and whether they covered these functions, has not been checked.

**Rationale.** The file's origin is verifiable (its sha256 matches the upstream tag), so an unmodified upstream file
replaced a self-written library.

**Impact.** Numerical correctness of exit penalties, settlement distribution, Early Rewards and ETH price
conversion. The file is unmodified and its hash can be checked. For the two functions whose errors matter in one
direction, bounds valid for all inputs were established during the audit: `lnWad` under-reports by less than
1.0517 smallest units, covered by the margin `EPS_LN = 2` added in `ExitMath` so that penalties are never below the
exact value (8.4); `expWad`'s relative error before its result is rounded down to a whole unit is below 2.72e-20,
covered by `PriceOracle`'s 1e-12 margin. Other functions were not reviewed line by line.

### 3.13 Ethereum's Glamsterdam upgrade (mainnet date not set): deployment and state writes become more expensive; the 2^24 per-transaction execution gas limit stays

**Behavior.** As proposed, Glamsterdam (meta EIP-7773) with EIP-8037 prices code deposits, new accounts and new
storage slots as state gas at much higher rates (per byte about 200 → 1,530; new account about 32,000 → 183,600;
new slot about 20,000 → 97,920; final parameters are those activated on mainnet). The 2^24 execution gas limit per
transaction stays; beyond it only state gas can be paid, with a total cap of 2^32 − 1 per transaction, subject to
the block's remaining state capacity. EIP-7954 raises the contract size limit from 24 KB to 64 KB. Estimated from
these figures: the 18-transaction deployment, including the `MarketMath` created by the `MarketsSplit` constructor,
costs several times more; a market's first buy-in and other writes become more expensive in proportion to new
slots; lens previews run the write path and revert, so they become more expensive too. Measured under a test
implementation of these rules (a local EVM build, not mainnet), for a market with two options: `createMarket`
stores text as contract code, so 1 KB of ASCII text costs about 3.3 times as much (about 0.59 → 1.95 million gas),
and above about 8 KB of stored text (title, description and option names as encoded, at least 96 bytes per option),
or less if the text is not ASCII (3.6), total gas exceeds 16,777,216, requiring wallets, RPCs and front ends to
support transactions above 2^24 (UMA assertions include the full text, 3.6). The 150 creation cost of WP Ch.3 is
unaffected; only gas changes. Gas figures elsewhere in this document, and the limits in days, tickets and text size
derived from them (3.6, 5.5, 5.6, MT-02), are for the rules before this upgrade, and some limits are reached
earlier after it: under the same test implementation, which charges 3,000 gas instead of 2,100 for a cold storage
read, the limit of about 1,800 days in MT-02 becomes about 1,550. There too, the catch-up of the global staking
ledger with 33 boundaries waiting (5.6) costs about 3.3 times as much in total (5.4 → 17.8 million gas), so in a
single transaction it also needs support for transactions above 2^24; `advance(n)` still splits the boundary part
into transactions below 2^24. Contract logic is not expected to be affected (the tests in this repository pass
under the same test implementation, apart from one gas test with a fixed gas limit): the source has no `transfer`
or `send` of ETH (the only `.transfer(` is an ERC-20 transfer in `StakingPersonal`; `PayoutLib.send` is a library
function using a low-level call), no `call{gas:}`, `CREATE2`, `DELEGATECALL` or `SELFDESTRUCT`; `Converter.payEth`
forwards all remaining gas to the recipient, but first unwraps through WETH9's `withdraw`, which pays
`Converter.receive` by `transfer` with the 2,300 stipend (`receive` is a single sender check, which fits today; if
it ever did not, payouts in native ETH would revert and payouts in WETH would not, 3.11); there are only two
`CREATE`s (`MarketFactory._store` for text and `new MarketMath()` in the `MarketsSplit` constructor); the only
fixed gas amounts are `PriceOracle`'s static calls to Uniswap and Chainlink (3.7), which need less than half of
them under the test implementation; `gasleft` is used only in `PriceOracle` and `Converter`. The contracts rely on
Cancun transient storage (`tload`/`tstore` reentrancy locks); the target chain must support it.

**Rationale.** This is a change to the Ethereum protocol, not a design choice of this protocol; the contracts are
not upgradeable (WP Ch.9) and pay gas according to mainnet rules at and after deployment.

**Impact.** The deployer (several times the cost, some transactions above 2^24, tools must support the new rules);
market creators, traders and stakers (higher gas; creation of long-text markets, and a catch-up over 33 waiting
boundaries in one transaction, above 2^24); front ends, wallets, RPCs and indexers (transactions above 2^24, EIP-7708
ETH transfer logs). Contract logic makes no fixed-gas transfers of its own; payouts in native ETH rely on WETH9's
`withdraw` reaching `Converter.receive` within the 2,300 gas stipend.

### 3.14 The `nativeWrap` deployment parameter must be `true`; the `false` branch in `PayoutLib` remains but must not be used

**Behavior.** The markets constructor takes `nativeWrap` (`MarketsSplit.NATIVE_WRAP`, `immutable`). The release must
pass `true`: only then do ETH buy-ins wrap native ETH into WETH. The `false` branch in
`PayoutLib.collect` (pulling `ETHLIKE` through the `Converter`) is still in the code. With `false`, ETH markets
collect through that branch instead of "pay native ETH, wrap into WETH" and cannot be used as designed, and the
parameter cannot be changed afterward. Stablecoin paths (creation fee, bonds, USDC-denominated buy-ins) do not
depend on it, and `UmaAdapter` wraps UMA bonds into WETH whatever its value.

**Rationale.** The parameter has only one valid value in the release; the `false` branch was kept so that the
finalized `PayoutLib` bytecode and call paths did not change. The release has no pass-through `Converter`, so
`false` has no legitimate use.

**Impact.** The deployer (a wrong value cannot be undone; the version must be redeployed) and everyone in ETH
markets. At deployment `NATIVE_WRAP` must read as the literal `true`, not merely equal a configuration value.

## 4. Timing and Transaction Ordering

### 4.1 All windows run on wall-clock time with no pause or extension; the protocol depends on Ethereum including transactions in time

**Behavior.** The 12-hour verification window, the E+48h / 108h / 120h / 168h deadlines, the 24-hour commit and
reveal periods, the 3-day lookback and the UMA liveness are all judged by block timestamp. If a transaction does
not land before a deadline (prolonged congestion or censorship on Ethereum, a front-end or RPC outage, a gas
estimate that is too low), the action is lost, and the consequences (a wrong local result locking, an unrevealed
vote being locked, governance failure) cannot be undone. The protocol's own shortest window is 12 hours; UMA
liveness can be shorter (3.4). The order of actions in the same block is set by the block producer.

**Rationale.** WP Ch.9: the protocol keeps only two administrative actions (stopping new markets and registering a
new version's minting rights, which can be revoked while pending, 1.2), with no pause and no emergency settlement.
Local and vote results lock at the rule time without anyone sending a transaction (a UMA result needs its delivery,
4.2), and the design assumes that nobody can control how Ethereum runs.

**Impact.** Participants who challenge, closing-challenge, commit, reveal, dispute on UMA or settle UMA assertions
close to a deadline. Mitigated by 12- or 24-hour windows, challenges open to everyone except a creator who did not
report (4.4), disputes on UMA open to everyone (3.5), reveals that others can send (`revealFor`), and a public salt
derivation rule so users do not depend on one front end.

### 4.2 Local results lock automatically on time, while a UMA result needs a delivery transaction; at the boundary, block ordering decides

**Behavior.** Local locking is a pure time condition (a report, no dispute, the verification deadline reached): it
needs no transaction and writes no storage. UMA locking happens only when, after liveness, someone calls OOv3's
settlement function and the callback reaches this protocol. Near the end of a local verification window, the
outcome therefore depends on whether that delivery lands before the deadline, and the block producer can order or
delay it. If delivery and local expiry fall in the same second, the local result wins (the UMA lock is checked
first, then the local lock; a local result that has reached its time counts as locked, and the UMA delivery is
recorded as "locked by another path"). Of two true assertions for different options in the same block, the first
executed locks and the second is only recorded. Challenges sent in the last blocks of a window, or before E+108h,
are equally exposed to ordering and censorship.

**Rationale.** WP Ch.4 is read as "the result holds once the rule time arrives; transactions only claim".
Distinguishing by whether someone sent a transaction would give different results for markets that expired
identically and would invite exploitation of gaps nobody pays gas for. Time-based locks look only at the rule time;
transaction-based events follow the whitepaper's "first" rule.

**Impact.** A side whose correct local report is pending and a side asserting a different option on UMA (or the
reverse); challengers in boundary blocks. Mitigated by the 12-hour local window reset by each valid challenge,
disputes on UMA during liveness, closing challenges in [E+108h, E+120h) that mark a report disputed and prevent
local locking, and settlement and the lens reading the same result function.

### 4.3 Buy-ins and exits are priced at the moment they execute: same-block sandwiches, an optional minimum net payout, exit order within a block, and no deadline parameter

**Behavior.** The exit penalty uses the option's and the market's principal at the moment the transaction executes.
Someone can buy a large amount on the opposing side just before a victim's exit, raising opposing principal, and
withdraw after the exit; if no other option then holds principal, that withdrawal is free and its reservation fully
released (2.12). Example: 100 on each side; the attacker adds 10,000 to the other side, and A's exit of 100 costs
about 99.5 instead of about 69.3. Exits take an optional minimum net payout (`minNet`, 0 disables the check);
buy-ins take no slippage parameter. Neither takes a deadline, so a pending transaction can execute much later
against whatever state exists then. When several users exit the same option in one block, the earlier of two equal
exits normally costs less than the later one (example: 990 against 10, ten exits of 99 each; the first pays 1.05%,
the tenth 24.13%), and the block producer decides the order. Rushes to enter or exit when news breaks before
`endTime` are exposed to ordering in the same way. Overpaid penalties go to the penalty pool and follow the final
result. A partial exit takes the same fraction out of every purchase made under the position key; it does not take
the latest or the earliest purchase first.

A buy-in names its market only by id. Ids are assigned in the order in which creation transactions are included,
and any address can create a market with the same text, options and times as another, also by copying a creation
transaction that is still pending; that market has its own id and its own creator. A buy-in prepared for an id
before the creation is included can therefore execute in another creator's market with the same text. Its volume
then counts for that market, whose creator receives the creator's fee share and minting share for it; the first
creator's own market receives nothing from that buy-in. A sender who reads the id from the creation receipt, or a
contract that creates and buys in one transaction with the id that `createMarket` returns, is not exposed.

The market that takes the id need not be a copy. Its text, the order of its options and its times can differ, and
the buy-in then holds the option with the index it names in that market, under that market's times and result.
If that market's `endTime` falls shortly after the buy-in is included (4.8), the position cannot be exited, and
it is paid or lost by that market's result, which its creator is the first to report (2.1).

**Rationale.** WP Ch.1 fixes penalty pricing at "this moment". An optional floor on the exit side lets the user
reject a changed price without changing the formula. On the buy side the time increment within a block is zero and
the entry reading locked at entry cannot be changed by others, so a floor would have nothing to protect there. The
$UNRIG reservation of a buy-in is a separate matter: it depends on transaction order when the allowance is short,
and buy-ins take no parameter for it (5.3). WP Ch.1 guarantees
path independence for one person splitting an exit, not equal cost for different people exiting in the same
block; removing the difference would require changing the formula.

**Impact.** Early exiters, especially with `minNet` 0, and later exiters in the same block. Front ends set
`minNet` to the quoted net payout by default; penalties round up, so splitting an exit saves at most dust (8.4). A
buy-in sent for an id before that market exists can lose its principal in whatever market takes the id.

### 4.4 Local reporting is first come, first served: racing for the report at hour 12, colliding challenges and copied reports

**Behavior.** The report slot goes to the first transaction; once a report exists, further reports revert. For the
first 12 hours only the creator can report; from E+12h until E+108h the creator cannot report, and anyone else can,
as a backup reporter. A creator who did not report in the exclusive period cannot later challenge or
closing-challenge. A challenge changes the published option, so if two honest users challenge with the same option
at the same time only the first succeeds and the second reverts as "same as current". Closing challenges do not
change the published option, so several users can closing-challenge with the same (different from published)
option. Copying a pending correct report takes the report slot; the original sender can later only challenge or
closing-challenge with that option if the published option changes. Being the reporter carries no extra share; each
bond is one share.

**Rationale.** WP Ch.4's mutual-exclusion rule: no bond can be posted on the answer published at that moment, to
prevent resetting the timer or inflating counts. The creator's exclusion after the exclusive period follows the
whitepaper's "anyone except the creator". Back-and-forth challenges are allowed as written.

**Impact.** Honest reporters who want a bond share on the correct option; creators who come online after 12
hours. A front-run reporter loses only gas; wrong reporters' bonds go to the correct side (to the treasury if
nobody backed the result, 2.2; refunded on governance failure, except the 100 the creator paid at creation, 2.4);
shares are split equally per 100 bond regardless of order.

### 4.5 Voting eligibility: the 3-day lookback point moves with every increase; after a new version takes effect there is an additional cap

**Behavior.** The voting allowance uses the stake balance at a single point 72 hours before the transaction (no
continuous holding required; strictly before the lookback point). The maximum per market is (lookback balance −
parts still locked by votes or penalties) ÷ 10, rounded down, and no more than the current stake minus the same
amount in use. These limits are per address, and the current stake only has to cover the amount committed, not the
lookback balance. Tokens that were in an address at its lookback point can therefore be unstaked in a later block,
staked in another address and counted again at that address's later lookback point. Relayed across addresses in
this way, the same tokens can back up to one vote per staked token in one market instead of one tenth; not more,
because every committed vote must be covered by stake still in the committing address. A stake and an unstake in
the same second, including within one transaction, record only the balance left at the end of that second, so
tokens count only if they stay in the address across at least one block boundary. A first commit must be made in
[E+120h, E+144h), so the lookback point falls between E+48h and E+72h: stake added before E+48h and kept until the
lookback point is always in the lookback balance, stake added between E+48h and E+72h depends on when the commit is
made, and stake added later is never in it for that case; it can only cover an allowance that the lookback balance
gives. Replacing a commit with a larger amount recomputes the lookback point at that moment; same or smaller
replacements and withdrawals do not check the allowance. After the next minter takes effect, allowances in markets
of the older version are further capped by the balance before that effective time or the market's opening time,
whichever is later (6.4).

**Rationale.** WP Ch.5: attackers cannot buy a large amount of tokens just before voting to sway the result. The
lookback is strictly earlier, erring early. The version-migration cap limits the balance that allowances are taken
from, in markets opened before the next minter takes effect, to the address's balance just before that time, so
stake added later cannot raise it above that; it limits each address's allowance, not which tokens back its votes
(6.4). Falling back to the opening time avoids frozen votes for markets opened after a switch back to the old
version.

**Impact.** Stakers who want to vote must stake in advance; stake added after a market reaches the vote does not
enter the lookback balance for that vote and can only cover an allowance that the address already has from it;
once the next minter takes effect, an allowance computed in an old market opened before it is at most one tenth of
the address's balance in the old pool just before that time, whatever is staked afterwards (6.4). The Ecosystem
Fund follows the same rule. In `LensStake.previewQuota`, the `q` field is the real allowance; `hist` is always 0
and `used` follows a different basis, for display only (MT-05).

### 4.6 Staking dividends are injected when the first settlement transaction happens and released linearly over 30 days to whoever is staked during release

**Behavior.** The 40% fee share enters the staking pool only at the first settlement after the result locks (anyone
calling `settle`, or a claim that settles along the way), which may never happen. Each injection is released per
second over 30 days from the next period boundary. New stake counts in the denominator immediately and unstaking
has no cooldown, so dividends go to those staked during release, not to those staked when the fee arose. Someone
who sees a large locked but unsettled market can stake first and then trigger settlement. The Ecosystem Fund, as a
staker, shares the same dividends. Injection is permissionless: DAI or WETH transferred directly to the staking
ledger (`StakeLedger`) is credited as dividends for everyone at the next injection (5.2). Releases while nobody is
staked are re-scheduled for later stakers as one entry, plus at most one more for each flagged period boundary in
that time.

**Rationale.** WP Ch.5: 40% of protocol fees flows continuously to the staking pool, implemented as linear
release. Linear release pays only for the time staked during the release and prevents a flash loan from taking an
injection in one transaction; staking and claiming in the same transaction yields at most dust; releases while
nobody is staked are spread over another 30 days instead of going at once to the first staker to return.

**Impact.** Long-term stakers share dividends that have arisen but are not yet injected, or are being released,
with newcomers. Mitigated by the 30-day linear release, and because staking and claiming within a single
transaction yields at most dust.

### 4.7 Rewards, penalties, locks and dividend releases are aligned to 24-hour period boundaries

**Behavior.** The whitepaper says "30 days"; the implementation aligns to whole-day boundaries counted from the
period origin `U0`:

- boosts and zero-dividend penalties start at the first boundary after the result and last exactly 30 periods;
- a wrong vote's lock runs from the commit to the same end point, 30 to 31 days after the result and 31 to 33 days
  after the commit;
- between the result and the first boundary a losing vote cannot be unstaked but still earns the 1x dividend;
- several correct votes in the same period merge into one boost key with one countdown;
- when several votes resolve on the same day, unstaking releases a correctly voted amount once all of the account's
  votes in that period are classified, up to 24 hours later, while the voting allowance stops counting it as in
  use as soon as its own ballot is classified (MT-05); a commit that was withdrawn still counts as one of these
  votes until the reveal phase of its market has ended and its empty ballot is classified;
- early termination of scans is correct only because the period length is a constant 24 hours.

**Rationale.** Second-precise alignment would make processing unbounded; whole-day alignment limits catch-up to the
days since the last staking-side transaction (5.6) without shortening the 30 days. Starting the zero-dividend
penalty at an earlier boundary would deduct before the verdict, which could not be recovered later. Global boosts
are summarized per day so that personal and global accounts match once a whole day is in.

**Impact.** Voters: a wrong vote's lock lasts 31 to 33 days from the commit and ends 30 to 31 days after the
result, and boosts or penalties start up to 24 hours after the result. On governance failure revealed voters are
unlocked right after classification, without day alignment.

### 4.8 The creator sets `endTime` freely; the resolution timeline is not linked on-chain to when the event actually happens

**Behavior.** The whole 12 / 48 / 108 / 120 / 168-hour timeline starts at the creator's `endTime`. Creation only
requires the opening time to be no earlier than now and `endTime` to be after opening, with no minimum or maximum
duration (times are 40 bits); once created, text, options and times cannot be changed and the market cannot be
canceled. If `endTime` is before the outcome can be known, the exclusive period, the backup period and even the
vote may finish before the result exists; if it is after the event, buy-ins stay open after the result is known.
From `endTime` buy-ins and exits close and the creator can report. A market can last decades, with the 100 bond
locked until resolution, and every buy-in too unless it is exited before `endTime`, normally at the exit penalty
(the 50 fee goes to the treasury at creation).

`Outcome` and `SovereignVoting` read the clock as a 40-bit value and store deadlines in 40 bits, so the timeline
does not work as described for a market whose `endTime` lies within 168 hours of 2^40 seconds (about the year
36,800). Measured with `endTime` = 2^40 − 5: a creator report in the block at `endTime` locks in the same second
and cannot be challenged; with no report in that block, reports revert from the next block (past 2^40), and 200
hours later the market is still unresolved and cannot be settled. Before `endTime` such a market is open like any
other and positions can be exited. An `endTime` above 2^40 − 1 cannot be passed (the creation call reverts). For
the markets described in this paragraph the timeline of WP Ch.4, including the 12-hour verification window, is not
followed.

**Rationale.** Buy-in close, exit close and event expiry are the same moment; requiring `endTime` after opening
excludes a market without a trading period (one shorter than 12 seconds may contain no block). The whitepaper sets no
duration limit, so none is imposed. WP Ch.1 handles late money with "money cannot buy past seconds".

**Impact.** Buyers and reporters (a market may enter reporting before the result can be known); the creator's own
100 bond. Mitigated by Class A Void terms, which apply on all three paths (WP Ch.8); challenges and the vote can
switch to Void; governance failure refunds all buy-ins in full and all local bonds except the creator's 100 (2.4).

### 4.9 All windows are half-open; an endpoint second belongs to the next phase or to the locked side

**Behavior.** Reports within 12 hours of E are creator-only, backup from hour 12, closed from hour 108;
challenges close at hour 108; closing challenges run in [E+108h, E+120h) and require a report before E+108h (a
precondition the whitepaper does not state; see 8.1); UMA requests run in [E+48h, E+120h); confirming UMA results
delivered at or after hour 120 are late; a local verification window locks at its deadline second, so a challenge
must land strictly before it; from E+168h the vote result is read; commits run in [E+120h, E+144h) and reveals in
[E+144h, E+168h); buy-ins run in [opening, `endTime`) and exits require a time before `endTime`. Weight does not
grow within one timestamp, and buy-ins in the same block get the same entry reading regardless of order. Stake
checkpoints in the same second overwrite the last entry; the lookback is strictly earlier, so the exact lookback
second does not count. Early Rewards unlock in whole 30-day periods from the second the phase ends, with no partial
periods; the Ecosystem Fund's first tranche is released in the deployment second and one more every full 30 days.

**Rationale.** All intervals are half-open with endpoints on the locked side, so each rule is implemented in one
place and a lock, once true, is never reversed. The time unit is the block timestamp's second.

**Impact.** Participants transacting in boundary seconds. Duration constants are in `lib/Windows.sol`;
`Outcome.phase` returns the next boundary for front-end countdowns.

### 4.10 The early-phase 1 billion line is allocated in settlement order: markets settled first take the Early Rewards below the line

**Behavior.** Early Rewards are booked to a market at settlement (`MarketsSplit.applySettlement`, right after
minting) by `EarlyRewards.allocate` (`earlyIn`), not at claim time. `allocate` derives the amount already used below
the line as "cumulative market minting (including this one) − this minting"; the eligible part is min(this
minting, 1 billion − used), and the Early Rewards are floor(traders' + creator's + promoters' minting × eligible ÷
this minting × 6.25). The line is therefore queued by execution order of `applySettlement`, not by market end,
buy-in or lock time: the room below it goes to markets settled first; the market that crosses the line counts only
the part below; markets settled after the line (the phase has ended) get 0. Settlement is permissionless (anyone
calling `settle`, or a claim settling along the way; a batch claim settles unsettled markets in order of first
appearance), and same-block order is set by the block producer. Cumulative minting includes treasury and team
shares, but only the 80% for traders, creators and promoters accrues Early Rewards. The phase ends in the
settlement that brings cumulative minting to 1 billion (if a minter registered later reaches it without calling
`allocate`, at the next `allocate` or `markStageEnd`, 2.24), and unlocking counts from that second; without it
nothing unlocks. Markets with no reservation, or with zero winning weight and therefore no minting, do not call
`allocate`.

**Rationale.** WP Ch.6 defines the early phase as ending when cumulative market minting reaches 1 billion, so
booking must happen at the moment of minting to know where the line is. Early Rewards depend only on cumulative
minting, with no time fallback.

**Impact.** Traders, creators and promoters in the few markets near the line: whoever's market settles first gets
more; anyone willing to pay gas can trigger settlement. `EarlyRewards.quoteAllocate`, `allocated()` and
`stageEndAt()` are public; `Settlement.previewClaim` simulates `allocate` in the same order within a batch, but it
reads current state and another settlement first changes the result.

## 5. Accounting, Rounding and Resource Limits

### 5.1 Per-market principal cap of 2^124; narrow storage widths with explicit downcasts; no maximum duration and no minimum buy-in

**Behavior.** A buy-in reverts when a market's current total principal plus the buy-in reaches 2^124. Amounts and
accumulators are stored in narrower widths (principal 128 bits, the weight accumulator 160 bits, total market
weight 168 bits, reservations 96 bits, and so on) and written back with explicit downcasts, which in Solidity do not
check for overflow and truncate silently. From 40-bit timestamps and the weight formula, the accumulator is bounded
by about 1.10e48 (< 2^160) and total market weight by about 2.78e50 (< 2^168), so these downcasts cannot truncate in
range; reservations are bounded by the 42.5 billion market-minting allowance (about 4.25e28 < 2^96). Not bounded by
2^124 are the penalty pool and per-user input records (which grow with repeated buy-ins and exits) and, at
settlement, the total pool and distributable profit; these are bounded only by the real supply of the assets.
Several products (for example principal × weight accumulator) are checked multiplications that revert on overflow;
2^124 with 40-bit time does not by itself rule this out (about 2.3e85 > 2^256), and what keeps them in range is the
asset supply (with total DAI supply around 2^92, the product is at most about 5.4e75). There is no maximum market
duration and no minimum buy-in.

**Rationale.** Amounts are stored in 128 bits and the capacity check prevents overflow; 2^124 is unreachable in
practice, and raising it to 2^128 would require redoing the overflow proofs for no benefit. The scale factor 1e36
lets even 1 wei accrue weight; the constraint is scale × duration (seconds) × maximum market principal < 2^256. The
whitepaper sets no duration limit, so none is imposed.

**Impact.** Only beyond these bounds: a checked multiplication would make buy-ins, exits, finalization or
settlement views revert for that market, and a downcast would write a wrong value silently. Bounded by the capacity
check, 40-bit timestamps, the real asset supply and the minting allowance.

### 5.2 Payouts in the markets round down; remainders and tokens sent by mistake stay in the contracts, except that DAI and WETH sent to the staking ledger become dividends and tokens sent to the Ecosystem Fund can be swept

**Behavior.** Every division of a payout rounds down: each fee share, the four minting shares, winners' profit and
$UNRIG, bond shares, promoter shares and Early Rewards (5.16); the exit penalty rounds up (8.4); the fee remainder
joins distributable profit; the creator's promoter deduction rounds up and is then capped, so the creator receives
a few smallest units less. Unminted reservations are released to the global allowance at settlement. Each market
pool has a cap "cumulative payouts ≤ this market's pool", beyond which payouts revert. Division remainders stay in
`MarketsSplit`; there is no sweep function. For $UNRIG these remainders are minted tokens: settlement mints the
traders' 70% and the creator's 10% (the `mintVault` part, which includes what promoters receive) to `MarketsSplit`,
and the remainders of the $UNRIG claims paid from that part stay there. The only remainder of market minting that
is not minted is the one left when the mint is split into the four shares; it is released to the global allowance
with the rest of the reservation. The source comments on the `Paid` event and the `Role` enum say that remainders
are not minted, which for $UNRIG holds only for that remainder. The `mint` field of the `Settled` event is the
amount before the four minting shares are rounded down, so the amount actually minted is 0 to 3 wei lower;
`Token.minted()` and the sum of the `MarketMinted` events give the exact figure.

- Tokens transferred directly to any deployed contract other than `StakeLedger` and `EcosystemFund`, and tokens
  other than DAI and WETH transferred to `StakeLedger`, belong to no pool and cannot be recovered. This also
  applies to `UmaAdapter`, `MarketFactory`, `LensCore`, `LensMarkets` and `LensStake`, although their source
  comments say they hold no funds or tokens and that the adapter's WETH balance is back to 0 at the end of every
  transaction. ETH can also be forced into a contract, for example as the beneficiary of `SELFDESTRUCT`, even where
  a plain transfer reverts; outside `EcosystemFund`, it then stays there in the same way.
- The staking pool is different: `StakeLedger` books dividends from its balance, not from a ledger of what was
  received. `StakingGlobal.inject` credits "balance − (injected − paid out)", so DAI or WETH transferred directly to
  `StakeLedger` is credited, at the next permissionless injection, as dividends to all stakers.
- The Ecosystem Fund is also an exception: surplus $UNRIG on its balance can be taken out only by the operator
  through `sweep`, up to the surplus (1.16); dividend assets in the fund leave through `sweep` without a cap.
- On the staking side, remainders carry over to the next division or stay in the user's entitlement; a dividend claim reverts
  with `NothingToClaim` while less than one smallest unit of each asset is owed.

**Rationale.** A remainder is what is left after every entitlement has been assigned; nobody is entitled to it, so
the whitepaper's promise that entitlements stay claimable (WP Ch.2) is kept. Adding a sweep entry, a remainder
ledger and a role for these per-item remainders (a market's total grows with its number of claim items), plus extra
gas for every claim item, is not worth it.
In the markets, every division of a payout rounds down from the weights that the contracts have computed, so nobody
receives more than the share of the distributable amount that those weights give, and entitlements do not depend on
claim order. The weights themselves come from accumulators that are rounded at every update, so a share can differ
from the one computed with exact weights. In tests with USDC-denominated markets the profit of a position differed
by a few hundred thousand smallest units in a market of 1,000,000 and by about 1.2e11 smallest units (1.2e-7) in a
market of 1,000,000,000, and its $UNRIG by about eight times as many units (its Early Rewards, 6.25 per $UNRIG, by
about fifty times as many). The difference is larger in larger markets and with many more trades, and where the
principal on the other options is dust the weights can differ from the whitepaper's exact weights by any
proportion (2.18). A partial exit also rounds: the weight that leaves with the exited part is rounded down, so the
remaining position keeps up to one unit more than its exact pro-rata weight, and never more than it had (2.18). On
the staking side the remainder of each division among stakers is carried forward and divided again at the weights
in force at that time, so a single account can receive a dust amount more than its exact share (from this
carry-over, in tests at most about 8e7 wei, i.e. 8e-11 DAI or WETH, with stakes of up to 10 million per account,
and about 3.5e10 wei, i.e. 3.5e-8, with nearly the whole supply staked); the total paid never exceeds what was
credited. Market pools are derived from the ledger, not from contract balances, so outside balances cannot make a
market pool pay more; a sweep would need a configurable destination, a new mechanism and a new privilege. The
staking pool, by contrast, distributes whatever its balance holds beyond outstanding entitlements, so anyone can
add to the dividends; this cannot make it pay more than its balance.

**Impact.** In the markets, each item falls short of the share that the computed weights give by less than three
smallest units (its Early Rewards, which are at most 6.25 times a $UNRIG amount that is itself rounded down, by
less than fifteen); how computed weights can differ from exact weights is described in 2.18; remainders and tokens
sent by mistake to the contracts above stay there forever; DAI or WETH sent by mistake to `StakeLedger` goes to
stakers; $UNRIG sent to the fund can only be returned by its operator. Each market's three pools have cumulative
payout caps; the staking side checks that payouts do not exceed credits.

### 5.3 $UNRIG reservations are a global, first-come resource held for the life of a market

**Behavior.** Each buy-in reserves 10 times its USDC-equivalent value from the token. The allowance is the single
42.5 billion market-minting allowance (Early Rewards and the Ecosystem Fund are separate); when it is short, the
reservation is truncated without reverting, in transaction order (decided by the block producer). There is no cap
per buy-in, per market or by duration. A reservation stays with the market until an exit releases the part matching
the net payout, or settlement releases all of it (actual minting never exceeds the reservation); if a market never
settles, it is never released. Large, long-lived positions (including self-dealing) can hold the global allowance
for a long time, truncating the reservations of later buyers. The same allowance is shared by every version and
every effective minter (1.1, 6.2). For ETH markets the reservation also depends on both price sources being
available at the moment of the buy-in (3.7). The amount minted at settlement is the reservations of the options
that did not win plus those kept for exit penalties; the winning option's own reservations are released unminted.
A buy-in whose reservation was truncated or zero therefore gets the same $UNRIG, if its option wins, as with a full
reservation, and if its option loses, the winners of the market and the other recipients of its minting get less.

**Rationale.** WP Ch.6: when the global allowance is short, new buy-ins proceed with a smaller reservation, and
with no allowance at all they proceed without one; actual minting is never more than 10 times the profit pool,
valued at the price the contract used at each buy-in (for ETH the lower of two sources, 3.7). Exits release only
the reservation matching the net payout; the part matching the penalty stays in the market.

**Impact.** The winning traders, creator, promoters, treasury and team of a market receive less or no $UNRIG when
buy-ins on its losing options were made while the allowance was exhausted or, in an ETH market, while a price
source was unavailable (3.7). Funds are not affected. Exits release their part and settlement releases everything;
holdings are public (`heldOf`, `available`); settlement is permissionless and claims settle along the way.

### 5.4 Promoter accounting requires finalizing each option (up to 254 calls); claims are made per position key

**Behavior.** In a market with a real promoter (the promoter is not the buyer; a creator acting as promoter counts),
every option that was bought must be finalized once, permissionlessly (`finalizeOption`), after the market ends.
Until all are finalized, creator and promoter fees cannot be claimed: a `claim` containing either reverts as a
whole, and `previewClaim` reports them as not ready. Options never bought need no finalization. A market where the
only promoter was the buyer itself is not marked as promoted, and the creator claims in full once the result locks.
When the creator promotes its own market, the market is marked as promoted and the creator share also waits for
finalization. The mark is set by the first buy-in that names a registered promoter other than the buyer and is
never cleared, also when that position is fully exited, even in the same second with zero promoter weight; the
creator then gets the full share but still has to wait for finalization. Promoters claim per (promoter, option);
winners claim per promoter id on the winning option, one item per promoter id used. Each finalization costs
constant gas regardless of the number of options; promoters with many items can claim in several transactions.

**Rationale.** Using the closed-form integral as denominator would not equal, as an integer, the sum of promoter
weights computed with the same rounding, so the shares could sum to more than 1 and the last claimant would be
short. Folding finalization into settlement would loop over options, so dust in many options would make the
settlement of a normal market much more expensive (measured with 254 options: about 6.8 million gas for both in one
transaction, against about 0.5 million for the settlement alone). Claims are per item so that users who bought in
many small pieces are not pushed past the block gas limit.

**Impact.** Creators (for the promoter deduction) and promoters in promoted markets wait until every bought option
is finalized; whoever sends finalizations first pays the gas. Each call finalizes one option. Measured as separate
transactions, the first finalization of a market costs about 104,000 gas and each later one about 64,000 (at most
about 122,000 for a single finalization), so finalizing all 254 options of a dusted market in separate transactions
costs about 16.3 million gas in total; a contract can make all the calls in one transaction. The highest figures
measured are for options that received no reservation and were last bought in the second of the market's first
buy-in: about 81,000 for each later finalization and about 20.6 million in total over 254 transactions. Other
claims are unaffected; `previewClaim` shows "not ready"; claims can be batched or split.

### 5.5 Ballot classification on the staking side has a budget and stop points, and some operations revert until classification catches up; the worst-case classification cost is not bounded

**Behavior.** The staking side classifies expired voting tickets in batches, with a per-transaction budget; when
the budget runs out it stops at a stop point. While stopped, staking, unstaking and new or increased commits first
classify with their own budget; if that does not clear the stop, they revert with `ClassifyFirst` and a separate
classification transaction is needed; dividend claims pay only up to the stop point. Classification is
permissionless. Within one period key, each classified ticket rescans the unexpired tickets of that key without
consuming budget, so the worst case within a key is on the order of "expired × unexpired". The number of tickets
under a key is unbounded (one per market whose result falls in that period). The `LensStake` pending count pages
over keys but walks all tickets within a key. While some tickets of a key have expired and others have not (at most
24 hours, because all tickets of one key expire within the same period), each unexpired ticket adds about 5,000 gas
(two cold storage reads) to a call that classifies that account's tickets (`stake` classifies only while stopped)
and walks past it, even with a budget of 0; a call stops earlier only at an expired ticket for which it has no
budget left, and once the expired tickets are classified every such call walks past all the unexpired ones. An
`unstake` that walks past 1,000 such tickets costs about 5.2 million gas, and from about 3,320 tickets a call that
walks past all of them without classifying any does not fit in the 2^24 limit until those tickets expire. A call
that classifies an expired ticket lying behind them costs about 6,100 gas for each of them and no longer fits from
about 2,800. A new or raised vote commit, which reaches the staking side through nested calls, stops fitting
somewhat earlier than an `unstake` with the same budget. Such tickets come only from the account's own votes; once
all of them have expired, classification proceeds in batches.

**Rationale.** Otherwise the contract would need stake history, or would have to pay in advance amounts that might
later need to be returned; stopping guarantees that classification only adds and never overpays. Nothing is lost,
only delayed. The entry is permissionless, but the design does not depend on others paying. Front ends can read the
exact count from `LensStake` for free.

**Impact.** Stakers with many votes and a backlog of tickets may need a separate classification transaction before
staking, unstaking, committing to a vote or increasing a commit (the commit window is 24 hours), and dividend claims are
delayed while stopped. Classification can be split across transactions; previews do not revert with `ClassifyFirst` but
report the stop point; there is a pending-count view.

### 5.6 Catch-up of the global staking ledger: boundary advancement and the release-schedule cursor

**Behavior.** Every staking-side write (stake, unstake, claim, classify, new or increased commit) processes all
pending period boundaries in the same transaction. Boundaries are marked only by votes; each step reads
`SovereignVoting`'s per-period totals and writes the global ledger. When boundaries exist, anyone can advance them
in pieces with the permissionless `advance(n)`, which also moves the release-schedule cursor to that boundary. The
stretch after the last boundary (or the whole time when there are no boundaries because nobody voted) cannot be
split: the next staking-side transaction must scan every period in it that has an injection or re-injection entry,
at least one cold storage read (about 2,100 gas) per entry, for each of the two assets. The scan therefore grows
with the number of periods with entries since the last staking-side transaction, faster than linearly because every
entry read stays in memory for the rest of the call. Boundary catch-up is at most 33 boundaries. Measured with all
storage cold, `advance` alone over 32 pending boundaries costs about 5.2 million gas. The most expensive single
transaction measured after 41 days without any staking-side transaction is a `SovereignVoting` commit by an account
that had cast a right and a wrong vote on each of 37 days and then unstaked everything not locked: about 12.2
million gas, 72.8% of the 2^24 per-transaction limit. After 400 such days, with one injection of each of the two
assets on every day, the first transaction of that account costs about 15 million gas if nobody has brought the
global ledger up to date before it; in tests a commit by it no longer fits after about 540 such days, and its
claims and unstakes no longer fit after about 630. Anyone can take the work over beforehand: `advance` for the
period boundaries, a staking-side transaction for an address without voting history for the rest of the global
ledger, and `classifyBallots` for the account's own ballots, one or a few per call (measured: about 5.9 million gas
for the most expensive call, which cannot be split further); after that the account's own transactions cost at
most about 0.6 million gas in tests, also after 700 days. With 33 boundaries waiting, one call alone no longer fits
from about 1,280 such days on, even for an address without voting history; the point at which no transaction fits
after `advance` is given in MT-02. Withdrawing and reducing commits do not go through this synchronization. If the
scan exceeds the transaction gas limit, the staking side stops permanently; see MT-02.

**Rationale.** Each non-empty boundary must write the accumulator at least once and re-inject in time order;
postponing would make results depend on processing progress. 33 = 30 days + 48 hours of governance + 1. Advancing in
pieces and in one step gives identical results to the smallest unit. Within one period, other people's numbers of
users, cases and injections do not change anyone's gas (multiple injections in one period merge into one entry).

**Impact.** After a long time with no staking-side activity, the first staking-side transaction (including a
`SovereignVoting` commit) pays the catch-up gas. Boundaries can be advanced with `advance(n)`; anyone can call the
classification entry; in normal use every new or increased commit synchronizes once.

### 5.7 Some contracts read other contracts' storage at hard-coded slots, including on the voting write path

**Behavior.** The lens contracts and `StakeVote` decode another contract's storage at hard-coded slots and bit
offsets, without a runtime layout check:

- all structured views of `LensMarkets` decode `MarketsSplit` storage through `extsload` (top-level slots 1 to 9 are
  fixed in `MktSlots`, field offsets in dozens of call arguments);
- `LensStake` decodes `StakeFund` storage at fixed slots and decodes its revert payloads by fixed word counts
  (settlement snapshot 11 words, boost snapshot 4 words);
- `StakeVote` decodes `StakeFund` on two write paths: at commit it uses a ticket's allowance, result time and state
  for the window check (`StakeFund` no longer checks the window itself), and the allowance computation reads balance
  checkpoints and locked amounts, which decide whether a commit reverts as exceeding the allowance.

If deployed bytecode differed from the audited source in a way that shifted the layout, lens views would return
wrong values and `StakeVote`'s window and allowance checks would be wrong. Fund paths (buy-in, exit, settlement,
claims, dividend claims) do not use these decodings.

**Rationale.** Under EIP-170 (24,576 bytes) an unsplit `Markets` does not fit. With combined views moved to the
lens, which recomputes from raw slots, and `MarketsSplit` compiled with via-IR, its runtime code is 21,556 bytes.
The staking side is split into three contracts; four previews could not be moved out of the fund ledger and use
"execute, then revert with the result" plus `LensStake`. Slot numbers and offsets are taken from the compiler's
storage layout, not counted from source, and any slot or width change must change the decoding in the same round.

**Impact.** Front-end and preview values, and whether a commit succeeds and with what allowance. The contracts are
not upgradeable and deployed as one set; after deployment each address's runtime code is compared with the audited
build artifacts, with `MarketsSplit` from the via-IR build and `Settlement` from the legacy build (section 7).

### 5.8 Previews match claims field by field; some previews return their result by reverting; `LensStake` previews are not `view`

**Behavior.**

- `Settlement.previewClaim` is a pure `view`: for an unsettled market it computes the settlement record in memory
  with the same code as `claim` (`_compute`, `_owed`, `_entitled`), and every receipt field matches `claim`,
  including `earlyTotal` (Early Rewards booked, rounded down per item after merging consecutive items of the same
  market; 5.16). With several unsettled markets in a batch, the preview simulates each settlement's Early Rewards
  with `EarlyRewards.quoteAllocate` in order of first appearance. The match holds only when preview and claim read
  the same chain state. Differences in form: where `claim` reverts the whole batch for a malformed item, an item
  of a market that does not exist or is still open or resolving, or an item whose finalization is incomplete, or
  because the batch pays nothing, the preview returns the blocking reason instead (with "not ready" as the status
  of an item whose finalization is incomplete); the preview also reports reasons the USDC route is blocked.
- `previewClaim` does not check the native-ETH leg of a payout: when `convertEth` is set and the receipt's
  `ethTotal` is not 0, `claim` reverts with `EthRejected` or `EthRecipientOutOfGas` (3.11) for a claimant that
  rejects ETH or uses up the gas forwarded to it, but no block reason covers this, so the preview can return no
  block. The interface comments describe the blocks as the reasons the claim would revert and say that the preview
  lets a front end assemble a batch that will succeed.
- Two item statuses of the preview do not always match their source comments, which say that `NOTHING_OWED` means
  nothing is owed and `NOT_READY` that something is owed but cannot be claimed until the market's options are
  finalized; the comment on `ItemNotClaimable` says that the item cannot be paid yet. For a well-formed item of a
  market that is still open or resolving, the preview reports `NOTHING_OWED` with the block `ITEM_NOT_CLAIMABLE`
  without evaluating the entitlement, even when the payment is already certain, such as a refund in a market that
  can only end in governance failure. Once the result locks in a market that settles to an option or as zero
  winner, and until every bought option is finalized, the preview reports `NOT_READY`, and `claim` reverts on the
  item with `ItemNotClaimable`, for every well-formed `REFERRAL` item of a registered promoter for one of the
  market's options and, in a market marked as promoted (5.4), for the creator's well-formed `CREATOR_FEE` item,
  even when the item is worth nothing: for example for a promoter that referred nobody to that option (also in a
  market that is not marked as promoted, where no payment waits for that finalization) or when the creator's
  share is 0. Once every bought option is finalized, such an item reports `NOTHING_OWED`.
- `StakeFund`'s two snapshot functions run the same settlement code as a real transaction and then always revert
  with a payload; they can only be read with `eth_call`. `LensStake`'s four previews are not `view`: they `CALL` to
  obtain the payload and decode it; two of them first call the classification entry, which writes, and the
  allowance preview also calls `StakeVote.quotaOf` (not `view`, any caller, and it writes a cache after the next
  minter takes effect). Under `eth_call` none of this persists; sent as a transaction, it writes the global staking
  sync (boundary catch-up, cursor, global ledger), the user's personal settlement, ticket classification, possible
  re-injection and the allowance cap cache, exactly as anyone calling those permissionless entries directly would.
  `StakeFund`'s combined `IStaking` views and four legacy previews always revert with "moved to lens". The source
  comments of these views say that `LensStake` serves them from raw slots. It does so for `stakeOf` and `ballotRaw`
  (through its `stakeOf` and `ballotState`). For the other five it has no function that returns the stored values,
  and it returns them only in part: `owedOf` only after a simulated settlement and divided by its scale factor of
  1e18 (`previewClaimReward`); `poolOwedOf` only after a simulated settlement (`previewBoost`); of `personalRaw`,
  `stake` (`stakeOf`) and, only after a simulated settlement, `lastAt` (`stopAt` of `previewBoost`), but not
  `keyTail`, `unreadyHead` or `nCkpt`, although the first two can partly be inferred from the paging of `keysOf`
  and `classifyPending`; of `keyAt`, `g`, `c`, `W`, `X` and `ready` (`keysOf`), but not `nBallots`, `nDone` or
  `minPendingR`; and of `bucketAt`, nothing. The stored values can be read from `StakeFund`'s storage with
  `extsload` and `extsloadMany`.

**Rationale.** A preview must give exactly what the real transaction will pay, to the smallest unit, so preview and
claim share the same computation instead of a second copy. On the staking side, boundary values and re-injection
entries are written and then read within one transaction, and a read-only copy would be the easiest place for views
and claims to diverge, hence "execute, then revert". The revert is the agreed return channel, not a failure.

**Impact.** Integrators and front ends: staking-side previews must use `eth_call`; reading `StakeFund`'s views
through `IStaking` reverts; sending a preview as a transaction writes state and costs gas. Previews do not revert
with `ClassifyFirst` but report the stop point; `previewClaim` does not revert.

### 5.9 The "views never revert" rule: what it depends on, and its exceptions

**Behavior.** Source comments declare a set of views as non-reverting (the views of `MarketsSplit`,
`UnrigMintLedger`, `StakingPersonal`, the `Converter` queries, `Settlement.previewClaim`). Paging consistently
compares before adding. Some of these rely on checked arithmetic plus invariants (for example the subtraction
"W × T − D" in settlement views and the lens relies on an invariant that it is non-negative); others use saturating
subtraction. Designed exceptions: price reads revert the whole call when too little gas remains, so quotes and
`ethPrice` views revert with them (`MarketsSplit.quoteBuyIn` reads the price for ETH markets); `LensStake` previews
re-throw non-payload reverts from `StakeFund`; market text views rely on every chunk having been created by the
factory.

**Known deviation.** `MarketsSplit.quoteBuyIn`, and `LensMarkets.quoteBuyIn` which forwards to it, revert with an
arithmetic panic (`0x11`) instead of returning `CAPACITY` when the market's current total principal is non-zero and
`amount` is greater than `type(uint256).max` minus that principal. The capacity check adds the two values before
comparing, and the addition overflows. Such an amount is about 2^132 times the per-market capacity of 2^124, so
only a deliberately constructed input reaches it. No funds are involved: for the same input `buyIn` also reverts
(with the same panic instead of `PrincipalCapacity`), and ordinary quotes and buy-ins are unaffected. Front ends
should keep `amount` below 2^124 before calling the quote. Reported by Kiluwan through the bug bounty program in
December 2026.

**The same addition in other write paths.** Outside the views, these functions also add before they compare and
revert with an arithmetic panic (`0x11`) instead of their documented error when given a value no caller can
legitimately use: `Token.revokePendingMinter(index)` with `index = type(uint256).max` (instead of `NotLastEntry`;
owner only); `SovereignVoting.commit` and `commitMany` when a commit passes the market and phase checks but would
take the market's commit total, or the `loss` total that `periodAgg` reports for the staking period containing
the market's E+168h, above 2^96 − 1 (instead of `VoteQuotaExceeded`; both totals cover all voters, so an amount
near 2^96 can overflow one of them after a single earlier commit by another voter in the same market, or by any
voter in another market whose E+168h falls in that period, whether or not the voter has other commits); and
`StakeFund.stake` with an amount near 2^96 by an account that already has stake (instead of the token's transfer
error; `ClassifyFirst` comes first while the account's classification is stopped, 5.5). Some functions that only
another protocol contract can call add in the same way; for example, `Token.mintEarlyRewards`, which only
`EarlyRewards` can call, reverts with the panic instead of `EarlyRewardsCapExceeded` when
`earlyRewardsMinted() + amount` exceeds 2^256 − 1, and `EarlyRewards` never passes such an amount. All of them
revert either way and change no state.

**`finalizedReady` and bond fields for a nonexistent market or key.** `MarketsSplit.claimInputs` and `settleInputs`,
and `LensMarkets.market` and `weights`, compute `finalizedReady` as `finalizedCount == usedCount`, which is true
(0 = 0) for a market id that was never created; `LensMarkets.market` also returns the stable asset address for such
an id. For claim kind `BOND`, `claimInputs` returns `userBondTotal`, `creatorBondBound` and `creatorBondOption`
whatever the key. These fields are therefore not all zero for a nonexistent market or an out-of-range key, although
the interface comments say such reads return 0. `Settlement` checks through `Outcome` that the market exists before
it uses these inputs, so no claim is affected; front ends should check that `brief(mid).creator` is non-zero first.

**Other `claimInputs` fields for an out-of-range key or kind.** For an existing market, `claimInputs` also returns
the market's `finalizedReady`, `promoDen` and `earlyIn` for kind `REFERRAL`, and its `earlyIn` for kind
`POSITION_WIN`, when the key is `n` or above; kinds `REFUND` and `CREATOR` do not use the key; and every kind,
including values of 5 and above, returns the market's `creator`, `assetIdx`, `n` and `endTime`. The comments on
`claimInputs` and on `ClaimInputs` say that an out-of-range key reads 0, and the interface comment says the same
for a kind of 5 or above. Kind `REFERRAL` never returns `promoNum`, which reads 0, although the field comment
lists it for both `CREATOR` and `REFERRAL`. No claim is affected: `Settlement` asks only for kinds 0 to 4, pays
nothing for a `REFERRAL` item whose option is `n` or above, asks for `POSITION_WIN` only with the winning option,
and uses `promoNum` only for the creator fee.

**Rationale.** Lens views are specified not to revert for any input or switch state when given enough gas. A price
read with too little gas reverts because a failure caused by the caller's gas is not "unavailable".

**Impact.** Front ends and integrators. Views are paged, use saturating subtraction where needed and, except as
described above, return 0 for out-of-range input instead of reverting.

### 5.10 Bounded loops and window widths

**Behavior.** The voting ledger reads only the last 35 keys of a staker's key list (30 + 3 + 2) and reverts if a
truncated scan reaches key 0 (unreachable by derivation). `LensStake` reads the last 34 keys and filters each
(MT-05). The staking-side scan walks back from the tail and stops at the first expired key. All three rely on
the key list being approximately ordered by period, and the margin holds only because the period length is a
constant 24 hours. The slow path has at most 70 segments and uses insertion sort. Balance checkpoints use binary
search (one cross-contract read per step in `StakeVote`).

**Rationale.** Key lists and checkpoints only grow and cannot be pruned, so reading them in full would grow
linearly with a user's history, against the rule that gas may grow at most logarithmically with one's own
history. The window must be strictly larger than the maximum number of simultaneously unexpired keys (34), hence
35. Branching factors were chosen by measurement: cold reads dominate and binary search is cheapest.

**Impact.** Commit gas for heavy voters. The constants are fixed at compile time.

### 5.11 Release-schedule widths and silent truncation beyond them

**Behavior.** Each release-schedule entry stores the period key (24 bits), a cumulative prefix sum (104 bits) and a
weighted cumulative sum (128 bits). If an injection exceeds the remaining room it is truncated to the room without
reverting; the room is the minimum of 2^104 − 1 − prefix sum, (2^128 − 1 − weighted sum) ÷ (key + 1) and
2^128 − 1 − total injected. Re-injections have only the first two limits. The uncredited balance stays in
`StakeLedger`: injections can be retried later under the same limits, while the truncated part of a re-injection is
already counted in total injected, is never credited and has no exit. The prefix-sum bound is about 2.03e31 wei
(about 2.0e13 asset units); the weighted room shrinks with period index K, about 3.4e38 ÷ (K + 1) wei. Given the
supply of DAI and WETH this is unreachable.

**Rationale.** Injection relies only on the contract balance and two monotonic totals, so it never reverts for any
storage state; each step clamps to the room, with no wraparound.

**Impact.** In theory, after cumulative injections exceed the bounds, dividends are no longer credited and stay in
`StakeLedger`. Bounded by real asset supply.

### 5.12 Widths of other counters and amounts

**Behavior.** The promoter count is 32 bits; when exhausted, registration reverts (registration is free and once per
address) and buy-ins with unregistered addresses are booked as no promoter. Minter entries are fewer than 2^32
(owner entry point). Bond shares are 64 bits, each 100. Options 2 to 254, Void index at most 254, promoter claims use
a 256-bit bitmap; used and finalized option counts are 8 bits. Stake amounts are 96 bits (about 7.9e28; the $UNRIG
hard cap is 5e28). `SovereignVoting` vote counts, commit amounts and per-period totals are 96 bits. The minting
shares in the settlement record (traders, creator, promoter) are 96 bits; each market's Early Rewards amount,
$UNRIG credited and paid are 96 bits each. Cumulative totals in `EarlyRewards` and the Ecosystem Fund are 128 bits.
The minter ledger's minted and total held are 128 bits, a single minter's holding 184 bits. At most 30 boost keys
are active at once, for a multiplier of at most 2,971. The contracts that keep time (resolution, the vote, the
staking ledgers, the minter ledger and Early Rewards) read the block time into 40 bits without a check; their
behavior from 2^40 seconds on (about the year 36,800) has not been analyzed beyond the case in 4.8, and the
version is not expected to work then.

**Rationale.** Widths follow supply or economic cost. The limit of 30 boost keys is the limit of whole-day buckets,
not of correct votes, from which the multiplier bound 1 + 99 × 30 follows.

**Impact.** Promoter registration could in an extreme case be exhausted (2^32 registrations; a contract can make about
200 of them in one transaction); other counters are unreachable within supply.

### 5.13 The period origin `U0` is checked only against an upper bound; a future value makes the staking side and the vote revert

**Behavior.** `U0` is a constructor parameter of `SovereignVoting`, `StakeLedger`, `StakeFund` and `StakeVote`, and
must be equal in all four. The constructors of `StakeLedger`, `StakeFund` (through `StakingBase`) and `StakeVote`
check only an upper bound (at most 2^40 − 1 + 168 hours); `SovereignVoting` checks nothing. The release schedule
computes "now − U0" with checked subtraction, which reverts while `U0` is in the future: staking, unstaking,
dividend claims, classification and new or increased commits all revert, and so do commits in Community Sovereign
Voting (injections, withdrawals and reduced commits are unaffected). The deployment check confirms that the four
values are equal, not that `U0` is not later than deployment. `U0` must also be a multiple of 12 on mainnet
(MT-03), which neither the contracts nor the deployment check verify.

**Rationale.** `U0` sets where period boundaries fall; it remained a constructor parameter when time scaling was
removed.

**Impact.** With a wrong value, no staker can stake, unstake or claim before `U0`, and markets that reach the vote
cannot receive commits and end in governance failure (WP Ch.5). The only remedy is a full redeployment. The
deployment parameters set `U0`, the four values are checked after deployment, and a mainnet-fork rehearsal before
opening the version is expected (section 7).

### 5.14 USDC granularity and DAI remainders

**Behavior.** USDC has 6 decimals. When paying with USDC, the amount (in 18 decimals) must be a multiple of 1e12 or
the call reverts. When DAI is converted back to USDC, whole USDC units are paid and the remainder below 1e-6 USDC is
paid in DAI to the user.

**Rationale.** Requiring whole units keeps entry strictly 1:1 with no rounding or change branch; paying the
remainder in DAI to the user means USDC plus DAI received equals the entitlement exactly.

**Impact.** Users exiting with USDC receive a tiny DAI remainder. Both directions reconcile by balance differences.

### 5.15 Position keys are not enumerable on-chain

**Behavior.** The contracts do not store which position keys a user holds in a market. A position key is (user,
option, promoter id). Exits require the caller to supply (option, promoter id) and position claims a promoter id
(`ClaimItem`); the list must be assembled from buy-in events (`BoughtIn`, which carries the promoter address;
unregistered promoters and the buyer as its own promoter are recorded as the zero address, i.e. id 0; a creator
acting as promoter is recorded with its address) and exit events (which carry the id).

Buy-ins under the same key are merged into one principal and one sum of entry snapshots. A partial exit removes
principal and accrued weight pro rata across them, whichever buy-in the user means to exit: after an early and a
late buy-in under one key, exiting the late amount also removes part of the weight that the early buy-in had
accrued. Buying the later amount under another promoter id or from another address keeps the two apart. The
whitepaper describes one entry snapshot per entry and does not say which entry a partial exit removes.

The position's $UNRIG reservation (5.3) is one sum in the same way. A buy-in that reserved less or nothing shares
the reservation of the other buy-ins under its key, and a partial exit keeps for its penalty, and releases, the
same fractions of that sum whichever buy-in the user means to exit. Measured in a stable market with a first buy-in
of 5 billion on the winning option that reserved the whole 42.5 billion allowance, a second of 5 billion on the
same option that reserved nothing, 1,000 on the other option and an exit of 5 billion with a penalty of 693: 2,945
$UNRIG minted at settlement with both buy-ins under one key; with the second buy-in from another address, 0 when
that address exited and 5,891 when the first address exited. Ten times the profit pool was 16,931. This was
reported through the bug bounty program in December 2026 by XDZIBECX.

In an ETH market the same holds for buy-ins made at different ETH prices: each reserves 10 times its value at the
price of its own entry (3.7), and a partial exit keeps and releases the same fractions of the sum. The amount
minted is therefore the one that WP Ch.6 gives when the exit is taken to remove the same fraction of every buy-in
under the key. Measured with 1 ETH bought at 2,999 and 1 ETH at 2,700 on the losing option, 1 ETH on the other
option and an exit of 1 ETH with a penalty of 0.405 ETH: 40,054 $UNRIG minted with both buy-ins under one key; with
the buy-ins from two addresses, 39,163 when the buyer at the higher price exited and 40,946 when the buyer at the
lower price exited. This case was reported by XDZIBECX as well.

**Rationale.** Maintaining the list would cost about 22,000 gas per new key; lists come from events and amounts from
state. Without an indexer, users can still fill in what they bought from their own records.

**Impact.** Users who rely on a front end or indexer. A missed key stays claimable forever: events are complete,
amounts can be read per key from state, and claims have no deadline. A user who adds to a position and later exits
part of it keeps less weight than the early buy-in alone had accrued.

### 5.16 Early Rewards booking and rounding: rounded down per claim, only the part below the line counts, truncated at the 5 billion cap

**Behavior.**

- Booking has two steps. At settlement `allocate` books to the market floor(traders', creator's and promoters'
  minting × eligible part ÷ this minting × 6.25), computed as one multiply-divide rounded down and then a division
  by 100 rounded down; beyond a cumulative 5 billion it is truncated to the remainder without reverting. At claim
  time `payClaims` books each $UNRIG debit item as floor(debit × the market's Early Rewards ÷ the market's $UNRIG
  credited) to the claimant (`earlyTotal` in the receipt), without minting.
- Within a run of consecutive items of the same market, all items of the same role are merged before rounding, also
  when items of other roles stand between them. Interleaving markets A, B, A in one batch, or claiming over several
  transactions, changes the number of roundings; the total can only be lower, by less than one smallest unit per
  debit item. Previews use the same merge rule, so `earlyTotal` matches.
- Rounding remainders, and Early Rewards matching $UNRIG that nobody claims, stay in `EarlyRewards` as booked to the
  minter but not credited to anyone; they have no exit and count against the 5 billion cap. Credits never exceed
  the minter's holding, so truncation events do not occur normally.
- Unlocking: 1/12 every full 30 days, rounded down, all after 12 periods; claims after the phase ends unlock at once
  in proportion to the periods already passed. Anyone can claim for others, minting only to them, under a separate
  5 billion minting cap.
- The market crossing the 1 billion line counts only the part below it (4.10); later markets get 0.

**Rationale.** WP Ch.6: 6.25 Early Rewards per 1 minted, unlocked in 12 equal monthly parts. Booking first and
minting at unlock keeps supply and circulation limited to unlocked tokens and keeps lock logic simple. Every rounding
is toward paying less, as for every payout in the markets (5.2).

**Impact.** Traders, creators and promoters receive a few smallest units less Early Rewards per claim item (less
than fifteen, 5.2); those who claim after the phase ends receive the unlocked fraction at that time.
`EarlyRewards.accountOf` returns credited, unlocked, claimed and claimable amounts; `previewClaim` gives the
`earlyTotal` each claim will book.

### 5.17 Some source comments and NatSpec describe the code imprecisely; the deployed code determines behavior

**Behavior.** The source comments and NatSpec below do not match the code in the cases described. Each entry gives
the location in `src/` (file and line), the words concerned and what the code does.

- `ISettlement.sol:122` and `:128-131`, `LensTypes.sol:205` and `:209-210`, `ILens.sol:129-131`,
  `UnrigTypes.sol:346-347`: bit 1 of `claimedOf` is documented as "the pid == 0 key", `positionClaimedOf` as
  telling whether "the position key (user, pid)" was claimed, and for a `POSITION` item "b selects the key". In the
  refund outcomes (Void and governance failure) the single `POSITION` item with `b = 0` pays the refund for all of
  the user's positions in the market and sets only bit 1, also for a user who never held a key with promoter id 0.
  In these outcomes `positionClaimedOf` stays false for keys with a non-zero promoter id, so
  `LensMarkets.positionsByKeys` shows them as unclaimed; a `POSITION` item with `b` set to such an id is reported
  as `NOTHING_OWED`, not `ALREADY_CLAIMED`, and a claim of only such items reverts with `NothingToClaim`.
  The `positionsByKeys` case was also reported by pro746 through the bug bounty program in December 2026.
- `ISettlement.sol:73-74` (`claim`): "an item that is not locked ... reverts ItemNotClaimable". For a market in
  governance failure, which is not locked, `claim` settles the market if needed and pays what is owed; apart from
  incomplete finalization, `ItemNotClaimable` is raised only while the market is open or resolving.
- `UnrigTypes.sol:129` and `:338` (`Role`, `Debit`): "A Debit accepts only 1-9; Markets reverts InvalidRole(uint8)
  for any other role". `payClaims` skips a zero-amount debit before checking its role, so such a debit is accepted
  with any role and pays nothing; only `Settlement` can call `payClaims`, and it never sends a zero-amount debit.
- `ILens.sol:72` (`LensCore.resolution`): "lockAt When the result locked; 0 otherwise". On governance failure it
  returns `lockAt` = E+168h, as `IOutcome.sol:93` says for `Outcome.resolution`, which it forwards.
- `ISettlement.sol:47` (`Settled` event): "lockAt When the result locked." On governance failure the event carries
  `lockAt` = E+168h, the value that `Outcome.resolution` returns (`IOutcome.sol:93`).
- `UnrigTypes.sol:54` (`Status`): "1 open for trading". Status 1 means that `endTime` has not been reached; trading
  starts at `startTime`, and before it `Outcome.phase` reports `NOT_STARTED` and buy-ins revert with
  `MarketNotActive`.
- `UnrigErrors.sol:358` (`totalWeight` of `PreviewBoost`; `LensStake.previewBoost` returns the same quantity as
  `BoostPreview.totalWeight`): "The sum of the keys' boosts". The value is that sum plus the 1x base, the stake
  minus the same mis-voted amount that limits the boosts in O-1; for an account that has never voted it equals the
  stake.
- `ILens.sol:292` (`previewClaimReward`): "What Staking.claimReward would pay". The preview takes no `PayOut` and
  reports the two amounts and the stop flags, not the payout route. `claimReward` reverts with `NothingToClaim`
  when both amounts are 0, with the Converter's error when the chosen payout route fails (unlike
  `Settlement.previewClaim`, 5.8, this preview checks neither route), and with `RewardExceedsCredited` in the state
  described in MT-03.
- `IStaking.sol:45` (`classifyBallots`): "the result does not depend on who calls or in how many calls". The time
  of the call matters: once the windows of all of an account's keys have ended, any call that settles the account
  up to the current time, without stopping at an unclassified ballot, recycles the dividends held on it (O-1). The
  boundary-second cases of MT-03 cannot occur on mainnet.
- `IStaking.sol:15` (interface header): "An account is settled up to now on every write". Withdrawing or reducing a
  vote commit does not settle the account (5.6).
- `ISovereignVoting.sol:19-20` (`commit`): "escrowed in Staking until the end of the reveal phase". After the reveal
  phase the amount stays locked until the ballot is classified, a correctly voted amount until all of the account's
  ballots of that period are classified, and a wrong or unrevealed one until the end of the lock (4.7).
- `LensStake.sol:240-241`: "this layout builds with via-IR". `LensStake` is deployed from the legacy build (7.1).
- `IMarkets.sol:165` and `:173` (`quoteBuyIn`), `:181` and `:189` (`quoteExit`), `ILens.sol:204` and `:219`: "What
  buyIn(mid, i, amount, ...) would do now", "code The first failing check (enum QuoteCode); 0 = OK", and the same
  for `exit`. The quotes take no `payIn`, ETH value, `minNet` or `PayOut`. With code 0, `buyIn` can still revert on
  the payment (`PayInNotAllowed`, `UnexpectedEth`, `EthAmountMismatch`, `DepositShort`, the errors of the USDC route
  or a token transfer that fails), and `exit` with `NetBelowMin` or on the payout route (3.10, 3.11). The amounts
  the quotes return are those the call uses in the same state.
- `ISettlement.sol:88` (`previewClaim`): "`finalizedReady` only goes false -> true". That holds from `endTime` on.
  Before it, the flag is true for a market without buy-ins (0 = 0) and becomes false with the first buy-in; no claim
  is possible then.
- `LensTypes.sol:205` (`PositionInfo.claimed`): the bit is kept per user and promoter id, not per option. After a
  user claims the winning position under a promoter id (0 included), `positionsByKeys` returns `claimed = true` for
  every key of that user with that id, including keys on other options, which pay nothing.
- `IConverter.sol:34-37` (`payUsdc`): the list of reverts leaves out the case in which the PSM's or USDC's own call
  reverts, for example for a recipient that USDC has blacklisted; the error is then theirs, not one of those listed
  (3.10). `previewClaim` reports the pause and blacklist cases that it probes as a `USDC_RAIL` block.
- `IConverter.sol:55-69` (`usdcInStatus`, `usdcOutStatus`): they return `PROBE_UNAVAILABLE` when one of the read
  functions of USDC, DAI or the PSM that they probe reverts or does not return exactly 32 bytes, even if `pull` or
  `payUsdc` would still go through; for `usdcOutStatus`, `previewClaim` then reports a `USDC_RAIL` block.
- `ILens.sol:105`, `:142` and `:212` ("Forwards Markets.marketView", "userMarketView", "quoteExit"),
  `LensTypes.sol:202-204` ("forward to Markets"), and the headers `IMarkets.sol:120` ("Views for this version's
  contracts (never revert)") and `:198` ("In-version views (called by Lens ...)"): the deployed `MarketsSplit` does
  not have the nine structured views of `IMarkets` (`marketView`, `optionView`, `positionView`, `promoterOption`,
  `weightView`, `userMarketView`, `bondHead`, `bondOption`, `quoteExit`), as `MarketsSplit.sol:72-75` says. A call
  to one of them on `MarketsSplit` reverts; `LensMarkets` serves eight of them by decoding storage (5.7) and
  `quoteExit` from `MarketsSplit.exitInputs`.
- `IMarkets.sol:69` (`finalizeOption`): "callable only after endTime". It is callable from `endTime` itself (4.9).
- `ILens.sol:354-357` (`releaseState`): "without the forward scan the rate comes out too low";
  `LensTypes.sol:389-391` (`AssetRelease`) says callers compute the current release rate from the four cursors.
  Without the forward scan, the release rate and the released amount computed from the stored cursors can come out
  too high (an `iFull` cursor that is behind) or too low (an `iAct` cursor that is behind).
- `IConverter.sol:64` and `:69` (`usdcOutStatus`): "Whether payUsdc(to, amount) would go through", "Rail.OK if it
  would go through". It can return `Rail.OK` for the zero address, the PSM pocket and the Converter itself, for
  which `payUsdc` can revert; in the deployed contracts `payUsdc` pays only the account that sends the claim, exit
  or dividend claim.
- `IUmaAdapter.sol:7-8` ("the adapter's WETH balance ... back to 0"), `UmaAdapter.sol:41` and
  `MarketFactory.sol:27` ("holds no funds"), `ILens.sol:13` (the lens contracts, "holds no tokens"): tokens that
  anyone transfers to these contracts stay there and cannot be recovered, as for the contracts listed in 5.2; the
  protocol itself leaves no funds there.
- `PayoutLib.sol:30-33`: "it runs inside the caller's entry point, under the caller's lock", and the list of
  callers there leaves out `EcosystemFund`. `EcosystemFund.withdraw`, and `sweep` for a token, call
  `PayoutLib.send` without a lock; only the operator can call them.
- `IEcosystemFund.sol:30-31` (`sweep`): "TokenTransferFailed if the ETH or token transfer fails". When the token
  call reverts, `sweep` passes the token's revert data through unchanged; `TokenTransferFailed` is raised when a
  token returns false and when the ETH transfer fails. `sweep` does not check that a token `asset` has code, so
  naming an address without code can succeed while moving nothing, as the NatSpec of `PayoutLib.send` says.
- `Admin.sol:12-14`: "If `LIVENESS` >= 72 hours the UMA path never delivers". With such a liveness, a disputed
  assertion whose DVM result is delivered before E+120h can still lock the market (3.3); the deployed liveness is
  12 hours (3.4).

Events whose NatSpec says less than an indexer needs:

- `Paid` (`IMarkets.sol:435-443`, "token The token paid", "amount The amount") and `RewardPaid`
  (`IStaking.sol:190-194`, "Asset 0 paid", "Asset 1 paid"): for a payout in DAI or WETH, the token and the amount
  are that DAI or WETH amount (18 decimals) even when the recipient chose USDC or native ETH. What the recipient
  received on those routes is in the Converter's `UsdcPaid` and `EthPaid` events, one per call, which can cover
  several `Paid` events. The creation fee and the bond roles of `Paid` are in DAI in every market, and the roles paid
  in $UNRIG carry $UNRIG.
  `BoughtIn.amount`, `Exit.net` and `Exit.penalty` are in the market's asset in the same way.
- `UsdcPaid` (`IConverter.sol:89`): "stableIn The stable-asset amount converted". It is the whole amount handed in,
  `usdcOut` × 10^12 plus `stableDust`; for an amount below 10^12 the event has `usdcOut` = 0.
- `Settled` (`ISettlement.sol:45`): "result The resolution result (option index; n = Void)". On governance failure
  (mode 4) `result` is 0 and does not name an option.
- `BondDeposited` (`IMarkets.sol:424-428`): emitted for reporters' and challengers' bonds only. The creator's bond is
  collected at creation without this event (`MarketRegistered`, and `Paid` for the creation fee only) and is placed
  on an option by `CreatorBondBound`. The bond pool is 100 × (1 + the number of `BondDeposited` events).
- `BoostRebased` (`IStaking.sol:212-214`): "boostBefore The boost before", "boostAfter The boost after". The two
  values are min(correct amount, stake) for the key before and after the stake change, the amount that carries the
  99 extra shares, not those shares. Once the key's boost window has started, the weight booked in the global ledger
  changes by 99 times their difference; `previewBoost` reports a key's boost as 99 × min(correct amount, stake −
  mis-voted amount) and the rest of 99 × min(correct amount, stake) as clipped (O-1). Indexers that follow boosts
  from this event multiply its values by 99. The event is also emitted for a classified key whose boost window has
  not started yet. Reported by pro746 through the bug bounty program in December 2026.
- `BoughtIn.promoter` (`IMarkets.sol:366-367`): the zero address even when the promoter is the buyer (5.15).
- `BallotClassified.state` (`IStaking.sol:205`): state 3 is also emitted for a ballot that was not revealed,
  including in a market that ended in governance failure, where revealed ballots get state 4.
- `VoteEscrowSet` (`IStaking.sol:196-200`) and `NewMarketsStoppedSet` (`IAdmin.sol:71-73`) are also emitted when the
  value they carry did not change.

Other comments that differ from the code are described in other sections:

- `ISettlement.sol:84`, `:87` and `:94`, `ILens.sol:257` (what `previewClaim` reports as blocking): see 5.8.
- `UnrigTypes.sol:179-180` and `UnrigErrors.sol:244` (`NOTHING_OWED`, `NOT_READY`, `ItemNotClaimable`): see 5.8.
- `StakeFund.sol:146`, `:151`, `:156`, `:161` and `:166` (what `LensStake` serves from raw slots): see 5.8.
- `IMarkets.sol:437` and `UnrigTypes.sol:130` (rounding remainders that are "not minted"): see 5.2.
- `MarketsSplit.sol:851-852`, `IMarkets.sol:151-153`, `UnrigTypes.sol:437` and `:467-470` (`claimInputs`): see 5.9.
- `IUnrigToken.sol:222-224` (`mintEarlyRewards` and `EarlyRewardsCapExceeded`): see 5.9.

**Rationale.** The source must stay identical to that of the verified deployment, so these comments are recorded
here instead of being changed. Where a comment and the code differ, the deployed code is what counts.

**Impact.** Integrators and front ends that rely on these comments. None of the differences changes what any
state-changing function pays or locks; they concern what is read from the comments, views, previews and events, and
in a few cases whether a call reverts and with which error, or when an account is settled or an amount unlocked.

## 6. Non-Upgradeability and Version Migration

### 6.1 No upgrades, no pause, no emergency settlement, no fund rescue

**Behavior.** The source has no proxy, `delegatecall`, `selfdestruct` or initializer, and no pause, emergency
settlement or principal exit. The three owner entry points are listed in section 1; the Ecosystem Fund operator
(1.14) acts only on the fund's own assets. Stopping new markets blocks only market creation. If a defect is found,
the team can only stop new markets and deploy a new version; in the deployed version buy-ins, exits, truth
discovery, settlement and staking keep running on the original code until its last market ends. A UMA lock is
written once, local results lock on time, and later results are only recorded; each market settles once, and a
locked result cannot be corrected. Funds sent to the core contracts by mistake and rounding remainders cannot be
recovered, except as 5.2 describes. There is no admin entry between `EarlyRewards` and `Token`.

**Rationale.** WP Ch.9: all funds are held by non-upgradeable contracts whose logic is fixed at deployment; nobody,
including the team, can withdraw or move user funds; only stopping new markets and registering minting rights are
kept, for version migration. WP Ch.1: rules are written in code that cannot be tampered with, and nobody can open a
back door for anyone. A pause, emergency settlement, a replaceable UMA adapter and replaceable treasury and team
addresses were permanently ruled out as product decisions.

**Impact.** Traders, bond holders and stakers in existing markets: a defect remains until the version's last market
ends; once a wrong result locks, the side it favors gains and the other loses; funds sent by mistake stay in the
contracts, except as 5.2 describes. Non-upgradeability removes the path of moving funds with an admin key. Exits
are bounded: any position can exit before the market ends (paying the penalty); every market reaches finality by
hour 168 after expiry, with full refunds of buy-ins if all three paths fail; settlement is permissionless;
entitlements remain claimable forever (WP Ch.2; for dividends see MT-02); unstaking is limited only by votes in
use, locks, pending classification and, after very long idle times or with thousands of votes in one period, the
transaction gas limit (5.5, 5.6, MT-02). Stopping new markets prevents exposure through new markets, not new
buy-ins in existing ones, and users can migrate to a new version.

### 6.2 Version migration: a new version's code is not bound by the old one; versions share the minting allowance; old minting rights cannot be revoked

**Behavior.** The whitepaper's non-upgradeability refers to each deployed contract. The protocol evolves through the
token owner registering new minters; a new version's fees, distribution and minting ratios are set by its own
code, and the token only accounts reservations and minting. The 42.5 billion market-minting allowance is shared
across versions, first come first served; a new version's reservations compete with new buy-ins in old versions.
Early Rewards (5 billion) and the Ecosystem Fund (2.5 billion) are outside this allowance, but Early Rewards
accounting is open to every effective minter (1.17), and the early phase ends on all versions' combined market
minting. Old versions' minting rights are permanent, and stopping new markets does not stop reservations for
buy-ins in existing markets; a defective minting path in one version can only run out with its existing markets
and cannot be cut off. What exits have not released of an old market's reservation is released only when someone
settles it (or a claim settles it). Each minter can release only its own reservations. Nothing guarantees that each
version has its own `Admin`.

**Rationale.** WP Ch.9 keeps stopping new markets and registering minting rights for future migrations. Each
version is a complete set of contracts; apart from the token, `EarlyRewards` and the Ecosystem Fund, versions do not
call each other. Effective minting rights are never revoked, or old markets could not settle. WP Ch.6 defines a
single hard cap and truncation when the allowance is short.

**Impact.** All users during migrations; traders in both versions (reservations crowd each other out); all holders
if an old version's minting path is defective. Mitigated by the 168-hour delay, voluntary migration, funds in old
versions being unaffected, truncation instead of reverts, and per-minter holdings.

### 6.3 Existing markets in an old version have no maximum lifetime, and its fixed external dependencies and payees stay with them

**Behavior.** Stopping new markets blocks only creation, and market duration and opening time have no upper bound
(a ten-year market can be created), so an old version may live for years because of one long-dated market. During
that time it depends on the version's fixed UMA adapter (OO, liveness, identifier, WETH), price sources, PSM and
pocket, and treasury and team addresses. If any of these fails or is compromised, a new version protects only new
markets. The whitepaper names these dependencies (UMA, Chainlink, Uniswap, Maker PSM) but does not say they are
fixed per version at deployment.

**Rationale.** With a fixed UMA adapter, changing the arbitration source moves from "immediately, all markets" to
"from the next version, new markets only". The cost of fixed treasury and team addresses is described in
1.6. If UMA stops giving results, markets still resolve by hour 168 through local reporting, the vote or governance
failure, with the risks described in 2.1 and 2.6 (a wrong result from UMA, or a UMA that no longer accepts
disputes, is covered in 3.2 and 3.5); if the PSM charges a fee or halts in one direction, the USDC route closes in
that direction and DAI keeps working. No duration limit is imposed because market creation is open to everyone (WP
Ch.3) and the whitepaper sets none.

**Impact.** Traders and bond holders in long-dated old markets: if UMA stops giving results only local reporting
and the vote remain; if an ETH market's price sources fail buy-ins reserve nothing; if the USDC route closes only
DAI works; the income of the treasury and the team goes to addresses nobody controls if their multisigs fail
(1.6). Every market reaches finality by hour 168 (including Void and full refunds of buy-ins on governance
failure); the DAI route always works; stopping new markets in an old version prevents new long-dated markets.

### 6.4 After a new minter takes effect, voting allowances in the old version's markets are capped

**Behavior.** Besides the whitepaper's cap at the staked balance 3 days before the commit (WP Ch.5), voting
eligibility has another
cap: once the address at the next position of the token's minter registry (`MINTER_INDEX + 1`) takes effect, this
version's allowance is also limited to the balance before max(effective time, market opening time), and the cap is
cached permanently. Hence:

- in markets opened before the effective time, an allowance computed from that time on is at most one tenth of the
  address's balance in the old pool just before that time (zero for an address with no balance then), and in any
  one such market these allowances, summed over all addresses, are at most one tenth of the stake in the old pool
  just before that time. Stake added after it does not raise these limits, wherever the tokens came from (even
  long-held tokens), but it can back votes within them: an address that held stake just before the effective time
  can unstake, stake any tokens afterwards (including newly minted ones) and commit again up to its limit;
- in old-version markets opened after the effective time, the cap is the opening time, and stake added to the old
  pool before opening (including newly minted tokens) can vote once it meets the 3-day lookback.

Any address taking effect at that position triggers this, including a placeholder or a wrong address, and it
cannot be undone; the token does not check what is registered (1.1). `MINTER_INDEX` is a deployment parameter
that must equal the version's actual position in the registry (0 for the first version). A second version must
read the registry length as its `MINTER_INDEX` before deployment, so its registration must be exactly the next
entry after that reading, or the positions shift; this is not checked by the contracts and must be verified at
deployment.

**Rationale.** Stake added after a new version takes effect, which can include tokens that version minted, must not
raise the voting limits in markets opened before it, whose traders cannot exit after the market ends; tokens are
fungible, so the cap is set on each address's balance at a point in time and not on the tokens: it limits how much
an address can commit, not which tokens back the commit. The time point is strictly earlier: stake one second
before the effective time counts, stake at that second does not. Falling back to the opening time avoids
permanently frozen votes in markets created after switching back to an old version.

**Impact.** Old-version stakers (stake added after the effective time does not raise an address's limit in markets
opened before it); traders in those markets, where from the effective time on new or larger commits can come only
from addresses that held stake in the old pool just before it, each within its limit and backed by whatever the
address has staked at the commit. A wrong `MINTER_INDEX` attaches the cap to the wrong registry entry. Mitigated
by the 168-hour delay and revocation of the last pending entry; `LensCore.versionStatus` reports the next
version's effective time.

### 6.5 Each version has its own staking pool; stake and incentives behind old versions' votes shrink over time

**Behavior.** Each version has its own `SovereignVoting` and staking pool, so the token's voting power is split
across pools. The 40% fee share goes only to the version's own pool. Once the next minter has taken effect, an
address's allowance in old markets opened before that time is at most one tenth of its balance in the old pool just
before that time (6.4); it can fall when the address unstakes and rise again, up to that limit, when the address
stakes again, with any tokens. As old markets dwindle, the old pool's dividends shrink, and so does the weight of
the 100x boost and of locks and zero dividends for wrong votes. Large stakers remaining in an old pool gain weight
in old markets that reach the vote; zero votes or a tie is governance failure. A new version's pool starts from
zero; staking has no version gate, so the new pool can accept stake during the 168-hour pending period. The
Ecosystem Fund stakes and votes only on the version it was constructed with; to take part in a new version its
operator must withdraw and stake separately.

**Rationale.** After a migration each version has its own pool; stakers unstake and restake themselves; the old
pool keeps receiving the old version's dividends and decides old markets; versions do not share pools, so new code
cannot touch those who did not move. When an old market gets zero votes or a tie, it ends in governance failure and
refunds principal (WP Ch.5).

**Impact.** Traders and bond holders in old markets that reach the vote: a few large old-pool stakers may decide,
or the market ends in governance failure with full refunds of buy-ins. Passive stakers who do not migrate see
dividends shrink with old markets. Early votes in a new version have a thin pool. Mitigated by local reporting and
UMA before the vote, the 3-day lookback and the per-address cap of one tenth of the lookback balance per market
(limits per address at a single point in time, 4.5), commit-reveal, the Void option and full refunds of buy-ins on
governance failure.

### 6.6 Old and new versions can both be open for market creation; stopping is manual and reversible, and has to be ordered against the new version's effective time

**Behavior.** Market creation checks two gates separately: whether this version's `Admin` has stopped new markets,
and whether this version's markets contract is effective in the token. A new version's `Admin` starts stopped and
opens only when its owner multisig opens it, and markets cannot be created before the 168-hour registration delay
ends; stopping the old version is a separate transaction that can be reversed at any time, with no timelock. There
is no on-chain order for migration steps: doing them in reverse (stopping the old version before the new one is
effective and open) leaves a period, from the stop until the new version is effective and open, in which no
version can create markets unless the old one is reopened; if the old version is stopped no later than the new
version's registration, this period lasts at least 168 hours. In the normal order both versions are open for a
while, and migration is not a one-way commitment. The first version's genesis
minter is effective when the token is deployed. The 168 hours are the only notice period; stake locked for wrong
votes (until 30 to 31 days after the result) or in use by ongoing votes cannot be unstaked before the lock or the
vote ends, which can be after the 168 hours.

**Rationale.** Without the effective-time gate, every buy-in in the new version would revert at reservation during
that time; returning 0 instead would give winners less $UNRIG when the allowance is sufficient. The gate gives the
team no new power. Migration is completed by the team stopping the old version after the new one is effective; it
does not happen automatically and can be reversed.

**Impact.** Market creators and traders: during a migration two versions coexist, possibly with different UMA
adapters, staking pools and treasury configuration; stakers whose stake is locked during the notice period.
`LensCore.versionStatus` publishes this version's effective time, the next version's effective time and the switch
state; the order of migration steps is an operational matter.

### 6.7 Migrating requires repeating actions per version: approvals, claims, promoter registration and staking

**Behavior.** Each version has its own `Converter`, and stablecoin entry requires an approval to that version's
`Converter` (its pull entry accepts only this version's markets contract, its payout entry this version's markets
contract and `StakeLedger`; the `Converter` has no owner). A batch claim covers only the version's own markets.
Promoters register per version; until they register in a new version, buy-ins there with their link are silently
booked as no promoter, the buy-in proceeds and the creator keeps the full share. Staking requires unstaking from the
old pool and staking in the new one. Early Rewards are not per version: they are credited to the same account in
`EarlyRewards` and claimed in one place with `claim(user)` after unlock.

**Rationale.** Each version is a complete set of contracts, and apart from the token, `EarlyRewards` and the
Ecosystem Fund, versions do not call each other. A buy-in names its promoter by address, and the address registers
once per version; if links carried a version's sequential id instead, a new version would attribute old links to
someone else. An unregistered address is booked as no promoter, so a buy-in never fails because of an invalid
promoter.

**Impact.** Traders (one more approval, separate claims per version); promoters (no attribution before registering
in the new version); stakers (manual migration). Old versions' entitlements remain claimable forever (WP Ch.2; for
dividends and staked principal see MT-02); promoter registration is one free transaction.

## 7. Deployment and On-Chain Verification

The contracts check little about how they are wired (section 1). Correctness of a deployment is established by
the checks below, performed after the 18 transactions and before the owner multisig opens new markets. Most of them
are implemented in `test/base/DeployCheck.sol` (contract `DeployVerifier`), which is run against the deployment
before opening; the remaining ones are listed in each item. A deployment that fails any check is discarded and
redeployed at new addresses.

### 7.1 Runtime code at each address must equal the audited build, with `immutable` regions masked

**Behavior.** The deployed layout is 18 transactions: `Token` at nonce 0, `EarlyRewards` at nonce 16,
`EcosystemFund` at nonce 17. After deployment, the runtime code at each of the 18 addresses is compared byte by byte
with the build artifact's `deployedBytecode`, with `immutable` positions (from `immutableReferences`) set to zero on
both sides; everything else must match exactly. `immutable` values are checked separately (7.7). The artifacts
differ per contract:

- `MarketsSplit` uses the via-IR artifact; it is compiled with via-IR only;
- `Settlement` uses the legacy artifact (7.8);
- the other 16 use the default legacy build with 200 optimizer runs.

`MarketMath` is not one of the 18 transactions: the `MarketsSplit` constructor creates it (at `MarketsSplit`'s own
nonce 1), and its runtime code is embedded in `MarketsSplit`'s init code. It is checked at the address derived from
`MarketsSplit` and nonce 1, against the `MarketMath` artifact of the via-IR build. The three lens contracts
(nonces 13 to 15, legacy artifacts) are checked the same way. `LensCore`'s manifest returns 18 names (`lens` is
`LensCore` itself, and `claims` repeats `Settlement`), and their addresses must equal the precomputed addresses.
These names cover 16 of the other 18 deployed addresses: `MarketMath` has no entry and is checked as described
above, and `StakeVote` has no entry and is checked through `SovereignVoting.STAKING()` and `StakeFund.VOTE()`.

**Rationale.** The lens contracts and `StakeVote` decode storage at hard-coded slots (5.7), so they are correct
only if the deployed code is the audited code. Anyone can rebuild both artifact sets from the same source with the
same compiler (solc 0.8.26, EVM version cancun) and compare them with the chain.

**Impact.** Whoever deploys and anyone verifying the deployment.

### 7.2 `ethUsdValue(1e18)` must equal the lower of the two sources' own readings

**Behavior.** `PriceOracle` takes the lower of the Uniswap V3 time-weighted price and Chainlink ETH/USD, and returns
0 if either is unavailable. The value returned on-chain must match the lower of the two prices computed
independently off-chain from each source's actual reading. This needs mainnet or a mainnet fork. See 3.7,
3.8.

### 7.3 Behavior around a second version has been tested only with local fixtures

**Behavior.** At deployment the token's minter registry has one entry, the genesis minter (`MarketsSplit`, nonce
4). A new version must be registered by the token owner and becomes effective after 168 hours; before
that its `createMarket` reverts (`NewMarketsStopped` while its `Admin` is stopped, as it is at deployment,
otherwise `VersionNotEffective`). The behavior of both versions after that, `StakeVote`'s cap on voting
allowances (6.4) and the next version's effective time reported by `LensCore` have been exercised only with
single-version deployments and local fixtures, not with a real second version. Every connection in the release is
an `immutable`, so a migration replaces the whole set except `Token`, `EarlyRewards` and `EcosystemFund`, not only
the markets contract. After a second version is registered, the deployment check "`minterAt(MINTER_INDEX)` equals
this version's markets contract" still applies to each version; the first version's check "registry length equals
`MINTER_INDEX + 1`" no longer holds once a second version exists.

**Impact.** Future migrations (6.2, 6.4, 6.6).

### 7.4 A mainnet-fork rehearsal is required before opening

**Behavior.** The same deployer address, nonces and configuration are run as one batch on a mainnet fork, followed
by all checks and negative cases. Only a fork has the real OOv3, USDC, price feeds, PSM and WETH. On the fork the
following are checked in addition to the local checks:

- the UMA identifier is in UMA's identifier whitelist (the identifier is an `immutable` of `UmaAdapter`; locally only
  its equality to the configuration can be checked);
- the `Converter`'s PSM equals `MCD_LITE_PSM_USDC_A` in Maker's Chainlog;
- real USDC freeze and pause probes, PSM swaps, WETH wrapping and unwrapping, native ETH payouts and recipients that
  reject ETH;
- the UMA bond currency is WETH and the minimum bond reads above zero (the adapter's bond currency and the markets'
  `ETHLIKE` are separate configuration values that happen to be equal in the release);
- the price readings of 7.2 and the constants of 3.8.

Addresses are precomputed from the deployer's nonce; any extra transaction during deployment shifts every later
`immutable` irreversibly, so the batch uses a restricted deployer (7.6), and if any transaction is wrong the
whole set is discarded and redeployed at new addresses. A pre-release fork rehearsal at block 26,627,092 deployed
the whole set against real mainnet contracts and ran full flows (USDC and ETH markets, UMA resolution, a disputed
assertion resolved by UMA's real voting contract); it is to be repeated with the production parameters on the day
of deployment.

### 7.5 The release is 18 separate deployments; at nonce 0 `Token` mints 2.5 billion to the precomputed nonce-17 address

**Behavior.** The 18 transactions are sent in a fixed order by one deployer, each contract's address precomputed
from the deployer's nonce and passed into the others' constructors: `Token` (nonce 0), `PriceOracle`, `Admin`,
`Converter`, `MarketsSplit` (nonce 4), `MarketFactory`, `Settlement` (nonce 6), `Outcome`, `UmaAdapter`,
`SovereignVoting`, `StakeLedger`, `StakeFund`, `StakeVote`, the three lens contracts (to nonce 15), then
`EarlyRewards` (nonce 16) and `EcosystemFund` (nonce 17). If a deployer contract is used, its first `CREATE` uses
nonce 1, so nonce n in this list is its (n+1)-th creation.

- `Token` is deployed first, before the fund exists: its constructor mints 2.5 billion to the fund address passed
  in, the precomputed nonce-17 address; the genesis minter is the precomputed nonce-4 address (`MarketsSplit`),
  effective on registration.
- If any transaction does not land at its precomputed address (another transaction used the deployer's nonce, or a
  failed transaction was resent), every later precomputed address is wrong; contracts already on-chain carry wrong
  `immutable`s and the whole set must be discarded.
- `MarketsSplit`'s constructor creates `MarketMath` with its own nonce, not the deployer's.
- `Token`'s constructor does not verify that the two addresses hold the expected contracts. After deployment,
  `Token.ecosystemFund()`, `earlyRewards()` and `genesisMinter()` must equal the deployed addresses, the fund's
  balance must be 2.5 billion, and `earlyRewardsMinted()` and `minted()` must be 0.

**Rationale.** The contracts are not upgradeable, all wiring is `immutable` and the contracts point at each other,
so precomputed addresses are the only way to break the circular dependency.

**Impact.** Whoever deploys, and every later user (one wrong slot makes the whole set unusable).

### 7.6 The deployer must accept only its creator; nothing in the contracts prevents others from occupying precomputed addresses

**Behavior.** Precomputed addresses are public. If the deployer that sends the creations could be called by anyone,
someone could take a nonce slot and place their own contract there: nonce 4 becomes the immediately effective
genesis minter, nonce 16 can call `mintEarlyRewards`, nonce 17 receives 2.5 billion. The release therefore uses a
deployer that only its creator can call, or an externally owned account sending the 18 transactions in order with
nothing in between.

**Impact.** The deployment process. The deployer and the order are not in the source; only the consequences of an
occupied slot are visible there. After deployment the runtime code of all 18 addresses is compared (7.7).

### 7.7 Compare runtime code and read back `immutable`s; "has code" is not enough

**Behavior.** Besides the code comparison of 7.1, the deployment check reads back `immutable`s and constants through
their getters, including:

- `Token`: `owner()`, `ecosystemFund()`, `earlyRewards()`, `genesisMinter()`, `HARD_CAP()` and the three other
  allowance constants, `REG_DELAY()`;
- `EarlyRewards`: `TOKEN()`, `CAP()`, `STAGE_MINT()`, `MULTIPLIER_NUM()` / `MULTIPLIER_DEN()`, `UNLOCK_MONTHS()`,
  `MONTH()`, with `allocated()`, `credited()`, `claimedTotal()` and `stageEndAt()` all 0;
- `EcosystemFund`: `TOKEN()`, `OPERATOR()`, `STAKING()` (the personal staking ledger), `VOTING()` (Community
  Sovereign Voting), `START()`, `TOTAL()`, `MONTHLY()`, `MONTHS()`, with `released()` 100 million and `withdrawn()`
  and `staked()` 0;
- `MarketsSplit`: `CREATE_FEE()`, `BOND()`, `NATIVE_WRAP()` (the literal `true`, 3.14) and every neighbor
  address.

The deployment check does not read back `StakeVote`'s `VOTING()` and `TOKEN()`, any `immutable` of `LensMarkets`,
or `LensStake`'s `VOTE()` and `ORIGIN()`; `LensCore`'s `immutable`s are read through `manifest()` (7.1). The values
it does not read were read separately on mainnet after deployment: `StakeVote`'s two point to the deployed
`SovereignVoting` and `Token`; `LensStake.VOTE()` is the deployed `StakeVote` and its `ORIGIN()` is 0; `LensMarkets`'
nine are the deployed `Admin`, `MarketsSplit`, `Settlement` (as `SETTLEMENT` and `CLAIMS`), `Outcome`, `Converter`
and `PriceOracle`, and the DAI and WETH addresses. `LensMarkets` and `LensStake` hold no protocol funds; they report
state and previews. Sent as a transaction, `LensStake.previewUnstake` and `previewQuota` call the permissionless
`classifyBallots`, and `previewQuota` also `StakeVote.quotaOf` (5.8); tokens sent to a lens contract directly stay
there (5.2).

Checking only that an address has code does not stop someone from placing their own contract at a precomputed
address.

**Rationale.** Constructor parameters and precomputed addresses rest on convention with no on-chain check; the only
safeguard is comparing the code at every address and reading back the `immutable`s off-chain after deployment.

### 7.8 `MarketsSplit` is deployed from the via-IR build and `Settlement` from the legacy build; only the tested artifact may be deployed

**Behavior.**

- `MarketsSplit` uses the via-IR artifact (21,556 bytes of runtime code, under EIP-170's 24,576), which is what
  the tests run; it is compiled with via-IR only.
- `Settlement` uses the legacy artifact (20,177 bytes), which is what the tests run. A via-IR build of the same
  source is reordered by the optimizer, has not been tested and must not be deployed.
- All other contracts use the legacy artifacts.
- Mixing the two builds would deploy bytecode different from what was tested, and the comparison of 7.7 must
  use the matching artifact.

**Rationale.** Each contract uses the artifact that fits and was tested.

### 7.9 The Ecosystem Fund operator must differ from the token owner, the Admin owner, the treasury and the team; the contracts do not enforce it

**Behavior.** `EcosystemFund`'s constructor checks only that the operator is non-zero; `Admin` checks only treasury
≠ team; `Token` checks only fund ≠ Early Rewards. Nothing compares the operator with the token owner, the Admin
owner, the treasury or the team. At deployment `EcosystemFund.OPERATOR()` must differ from `Token.owner()`,
`Admin.owner()`, `Admin.treasury()` and `Admin.team()`, `STAKING()` must be the personal staking ledger and
`VOTING()` Community Sovereign Voting.

**Rationale.** The fund is operated by a separate multisig; if the operator also held another role, several powers
would rest with the same signers.

**Impact.** The distribution of power among the project's multisigs. The operator is `immutable` (1.14).

### 7.10 The genesis minter's effective time follows the `Token` transaction and the fund's release start follows the fund transaction; check them separately

**Behavior.** A real deployment sends transactions one by one, so `Token` (nonce 0) and the fund (nonce 17) are
usually in different blocks.

- The genesis minter's `effectiveAt` is the block time of the `Token` constructor; it is effective at deployment.
- The fund's `START` is the block time of the fund transaction, and every release tranche counts from it
  (1.15); the first tranche counts as released at that moment.
- The two times need not be equal and are checked separately, together with "the fund was deployed after the
  token" (`START ≥ minterAt(0).effectiveAt`). The fund's constructor reads no time from the token.

**Impact.** Whoever verifies the deployment, and anyone computing when tranche k arrives (from the fund
transaction's time). `START()` and `minterAt(0)` are readable on-chain.

### 7.11 Before opening new markets

**Behavior.** In addition to the checks above, the following are required before the `Admin` owner multisig calls
`setNewMarketsStopped(false)`:

- the UMA minimum bond for WETH (`getMinimumBond(WETH)` on OOv3) reads above zero; with 0, `UmaAdapter.submit`
  reverts;
- the period origin `U0` is a multiple of 12 (MT-03); neither the contracts nor the deployment check verify this;
- the `Converter` holds at least 1 wei of DAI and 1 wei of WETH before the deployment check runs (the check
  requires it);
- `DeployVerifier` passes, `newMarketsStopped()` is still true and `marketCount()` is 0;
- someone is responsible for sending a staking-side transaction periodically, or there is regular staking-side
  activity (MT-02);
- front ends display claimable amounts with `previewClaim` (MT-04).

**Rationale.** Most ways to fill a constructor parameter wrongly do not revert at deployment; the deployment check
is what catches them.

## 8. Behavior the Whitepaper Does Not Describe or Describes Differently

These are implementation details where the code and the whitepaper differ, or where the whitepaper is silent. The
code is authoritative.

### 8.1 Closing challenges require a result submitted before hour 108; the whitepaper does not state this precondition

**Behavior.** WP Ch.4 says bonds can be posted into the pool during the closing challenge period, without the
precondition that a result was submitted before hour 108. The code (`Outcome.closingChallenge`) requires it: in a
market with no report, a closing challenge reverts `NoReportBeforeClosingChallenge`. From E+108h such a market
rejects reports, challenges and closing challenges, and can only be decided by UMA (delivered before E+120h), by
Community Sovereign Voting (from E+168h) or by governance failure; the creator's 100 goes to the treasury
(2.2).

**Rationale.** A market nobody reported on accepts no closing-challenge bonds, and the creator's 100 is handled by
the whitepaper's rule that the creator's initial bond is forfeited to the treasury when nobody submits a result.
This also makes unreachable the question of who gets the creator's 100 when nobody reported in the first 108 hours
and only closing challengers posted bonds; settlement simply sends the whole pool to the treasury when the winning
option holds no bond shares.

**Impact.** Users and integrators who, reading the whitepaper literally, try to post a closing-challenge bond in a
market with no report before E+108h: the transaction reverts and only gas is lost. No bond is taken. `Outcome.phase`
and `localView` both return `hasReport`; front ends must check that the phase is the closing challenge and
`hasReport` is true, not the phase alone. UMA and the vote work as usual.

### 8.2 Two additional limits on the voting allowance: not above the current stake, and a lookback cap after the next minter takes effect

**Behavior.** WP Ch.5 caps the allowance only at the staked balance 3 days before the commit, minus locked amounts,
with at most 10% of the result per market. The code adds
two limits: (1) the allowance cannot exceed the current stake minus locked amounts, so an address cannot commit
more than it still has staked and not in use. The one tenth is still taken from the balance 3 days earlier: stake
that existed then and has since been unstaked still counts in that balance, and the allowance is the smaller of one
tenth of (that balance minus locked amounts) and (the current stake minus locked amounts); (2) after the token
registers a next minter and its effective time has passed, the historical balance is also capped by the balance
before that effective time or the market's opening time, whichever is later (6.4). The second applies only after a
next minter has been registered; by default after deployment there is none. It is applied whenever an allowance is
computed: on a first commit, on a replacement with a larger amount and on a new commit after a withdrawal. Votes
committed before the effective time are not recomputed; after it they remain valid at their committed amounts, and
can still be replaced by the same or a smaller amount, withdrawn and revealed.

In this section "locked amounts" are the amounts in use that 4.5 and 4.7 give: amounts committed to ballots that
are not yet classified and amounts under a lock penalty. A correctly voted amount stops counting as soon as its
ballot is classified, although unstaking releases it up to 24 hours later (4.7).

**Rationale.** (1) keeps every committed vote covered by stake still in the address; it does not remove unstaked
amounts from the lookback balance; (2) keeps the historical balance used in the old version's markets from rising
above the address's balance before the next minter's effective time or the market's opening time, whichever is
later, whatever is staked afterwards; it does not decide which tokens back the votes (6.4).

**Impact.** Both limits only make the allowance smaller, never larger.

### 8.3 Three differences between the UMA path and the whitepaper

**Behavior.**

1. WP Ch.4 gives the UMA arbitration window as 48 to 120 hours. With a 12-hour liveness, requests made in
   [E+108h, E+120h) are accepted and use up the option's slot, but an undisputed result arrives at the earliest 12
   hours later plus the settlement delay, after E+120h, and is always recorded as late. The window in which a
   request can actually lock the result is [E+48h, E+108h − s), with s the delay between the end of liveness and
   the settlement transaction.
2. WP Ch.4 says an assertion takes effect automatically if nobody objects during liveness. In fact someone must call
   OOv3's `settleAssertion` after liveness for the result to reach this protocol, and the lock time is that
   transaction's block time. This protocol's code contains no settle or dispute calls.
3. WP Ch.4 says the creator can neither control nor prevent this path. Anyone, the creator included, can dispute an
   assertion on OOv3; a disputed assertion takes at least about 48 hours, usually 48 to 96, in UMA's DVM, rolls
   over without quorum and is deleted after too many rolls, and each option can be requested only once. A minimum
   bond is therefore usually enough to make an option miss E+120h (3.3).

**Rationale.** The whitepaper describes product logic, not UMA's settlement transactions and DVM process. Liveness
is aligned with the 12-hour local window; the hard deadline E+120h and the one-request rule follow WP Ch.4.

**Impact.** Users who request UMA after E+108h (UMA settles their bond as usual; this protocol records a late
result and the slot is used); users who expect an assertion to take effect without a settlement transaction; the
side that wants a quick UMA decision (3.3). Operationally, assertions are monitored, settlement transactions are
sent, and honest assertions are made before E+108h − s.

### 8.4 Exit penalty rounding and the whitepaper's "path independence"

**Behavior.** The penalty is opposing principal × ln(market principal ÷ (market principal − exit amount)); 2 smallest
units are added to the logarithm, the result is rounded up and then capped at the exit amount (taking the minimum,
without reverting). Each step's penalty is therefore never below the exact value and never above the exit amount.
When an exit is split into several steps, the total can differ from a single exit in either direction: any saving
from splitting is below 2.1034 × opposing principal / 1e18 + 1 wei, but each step can add a few units of
"opposing principal / 1e18", so splitting can cost more by a margin that grows with the number of steps; a step
that hits the cap is independent of the added margin. With opposing principal above 0, exiting 1 wei
costs at least 1 wei and nets 0. WP Ch.1's statement that one exit, ten exits or ten addresses pay the same total
holds only approximately in integer arithmetic. With zero opposing principal there is no penalty (2.12).

**Rationale.** Rounding down would make splitting strictly cheaper and the statement false outright; rounding up
keeps every step at or above the exact value, preserving the statement that net proceeds are below input. The
margin of 2 covers `lnWad`'s largest under-report, which is bounded by 1.0517 smallest units for all inputs
(3.12). Even a larger margin could not make splitting never cheaper in absolute terms; the residual is about
opposing principal × 2.1e-18, far below the gas of an extra transaction.

**Impact.** Exiters pay at most a few units of "opposing principal / 1e18" plus 1 wei more per step; any saving
from splitting is below the bound above, and splitting can cost more in total, by a margin that grows with the
number of steps. Each step is at or above the exact value; the cap prevents reverts; exits take an optional
minimum net payout.

### 8.5 The Ecosystem Fund's "25-month release" schedule

**Behavior.** The whitepaper says the fund is released over 25 months. In the code the first 100 million is
released at the moment the fund is deployed, and 100 million more after each full 30 days, up to 25 tranches, so the
25th tranche arrives exactly 24 × 30 days (720 days) after deployment. A month is 30 days, not a calendar month.

**Rationale.** A fixed 30 days avoids calendar arithmetic; the first tranche is released at deployment.

**Impact.** When the fund's operator can withdraw and stake. Entirely determined by on-chain time.

### 8.6 The Early Rewards "12-month unlock" schedule

**Behavior.** The whitepaper says Early Rewards unlock in 12 equal monthly parts after the early phase. In the code
tranche k unlocks exactly k × 30 days after the phase ends, as the credited total × k / 12 rounded down; all is
unlocked after 12 tranches. The first tranche comes 30 days after the phase ends, not at that moment. The phase end
is recorded by `allocate` or by anyone calling `markStageEnd` once `Token.minted()` reaches 1 billion.

**Rationale.** A fixed 30 days avoids calendar arithmetic.

**Impact.** When early participants can unlock and claim. Determined by on-chain time and cumulative minting.

### 8.7 `SovereignVoting`'s reentrancy lock slot preimage is still "unrig.lock.court"

**Behavior.** After the contract was renamed, `SovereignVoting`'s reentrancy lock (a transient storage slot) is still
keccak256 of the string `"unrig.lock.court"`, and the source comment gives `court` as the preimage. It is not a
name, is not in the ABI and is not visible externally; other contracts' lock preimages (`unrig.lock.markets`,
`unrig.lock.settlement`, and so on) are unaffected.

**Rationale.** Changing it to `"unrig.lock.voting"` would change the slot and the bytecode only to remove an old word
from the source.

**Impact.** Only someone recomputing the hash from the preimage: `voting` will not match, `court` will.

### 8.8 The creator's report can be challenged with Void within the first 12 hours

**Behavior.** WP Ch.4: as soon as the creator submits a result the 12-hour verification window starts and anyone may
challenge immediately; a valid challenge only needs an option different from the published one, and Void is a
protocol option (WP Ch.4, Ch.8), so it can be used to challenge the creator's report. The statement "from hour 12,
anyone else may" governs backup reports, not challenges. The code follows this: `Outcome.challenge`
has no first-12-hours restriction for anyone other than the creator and blocks only the creator's address from
backing Void.

**Rationale.** The whitepaper's text: challenges are available as soon as a report exists, and the only condition is
an option different from the published result; Void is the system-level final option outside all preset options.

**Impact.** A creator who reports in the first 12 hours may be challenged with Void; the challenger must post a 100
bond. The creator's address cannot back Void with a report, a challenge or a closing challenge (it can at UMA and in the
vote); any other address can, including one the creator controls (2.19). Challenges close at E+108h.

### 8.9 Two correct votes active at once give 199x (1 + 99 + 99)

**Behavior.** When the same allowance votes correctly in two markets and both boosts are active, the weight is
1 + 99 + 99 = 199: the 1x base counts once and each boost adds 99. WP Ch.5 says two independent boosts stack and
their multiples add, with each boost described as 100x; in the code two boosts give 199x. n boosts give 1 + 99n
(2.11).

**Rationale.** 100x describes the final weight of that allowance, including the 1x base; when stacking, the base is
not counted twice.

**Impact.** Correct voters, and other stakers (how much their dividend share is diluted). At most 30 whole-day keys
are active at once, for at most 2,971x; each boost counts down 30 days on its own.

## 9. Audit Findings Kept in v1.0.0

The Measure Twice audit (December 2026) numbered its findings MT-. MT-01 was fixed before release; its regression
test is in `test/audit/measure-twice-2026-12/`. The four findings and one observation below are kept in v1.0.0;
each item says why and what mitigates it. They are not eligible for the bug bounty except as the bug bounty terms
provide. The full report is in [`audits/measure-twice-2026-12.md`](../audits/measure-twice-2026-12.md).

### MT-02 The global staking ledger stops permanently if no staking-side transaction is sent for about five years

**Severity.** Low (impact critical, likelihood extremely low).

**Behavior.** Every staking-side transaction (stake, unstake, claim, classification, and new or raised commits in
Community Sovereign Voting) first brings the global staking ledger up to date; lowering or withdrawing a commit does
not (5.6). The last part of that work walks up to one release record per asset for each day since the previous
staking-side transaction, and it cannot be split across transactions: the permissionless `advance` moves this cursor
only up to the last flagged period boundary, and the stretch after it is left to the next staking-side transaction
(5.6). The daily records do not need real dividends: `inject` is permissionless, and a 1-wei injection per asset per
day creates one. They cannot be created faster than one per asset per day.

**Size.** About 7,500 gas per idle day in the first year under current gas rules, rising to about 11,000 near the
limit, because every record read stays in memory for the rest of the call. The 2^24 per-transaction gas limit is
exceeded after about 1,800 consecutive days (about five years) in which nobody sends any staking-side transaction.
Before that, the cost is that the next staking-side transaction pays for the catch-up (measured: the whole transaction
costs about 2.9 million gas after one idle year, and about 5.2 million more with 33 period boundaries, the most that
can be waiting). With 33 boundaries waiting, a single call no longer fits from about 1,280 idle days on, and for an
account with a long voting history its own first transaction can exceed the limit earlier (5.6). `advance`, which
processes the waiting boundaries in pieces, and then a staking-side transaction for an address without voting history
clear both.

**Impact.** Once the last part alone exceeds the limit, this is permanent: from then on every transaction that
synchronizes the ledger reverts, staked principal and dividends are frozen for good, and vote commits can no longer
be made or raised. No one can push the ledger forward afterwards.

**Why v1.0.0 keeps it.** The condition requires about five years with no staking-side transaction from anyone,
anywhere in the version, and before that point anyone can reset the cost (see Mitigation). An attacker can neither
accelerate the records (at most one per asset per day) nor block the resetting transactions.

**Mitigation.** Anyone can reset the cost: `advance` first if period boundaries are waiting, then a staking-side
transaction, for example `classifyBallots(address, 0)` for an address without voting history. This needs no
permission and cannot be blocked. The limit is avoided as long as someone does this from time to time.

**Location.** `src/base/StakingGlobal.sol`, the tail of the global synchronization (`_accTo`, `_rel`), reached from
`StakingPersonal` through `StakeLedger.sync`.

### MT-03 Dust over-credit when a slow-path account is settled in the exact second a boost window ends

**Severity.** Low.

**Behavior.** If an account on the slow settlement path (boost + locked amount > stake) is settled in the exact
second one of its boost windows ends, the accumulator step that immediately follows the removal of the boost weight
is credited to it at the boosted weight. The fast path uses the boundary snapshot and is not affected. Settlement
can be triggered by anyone through the permissionless `classifyBallots`.

**Size.** Dust. For one boundary and one asset, all accounts together are over-credited by less than 99 × (whole
tokens in the global weight before the removal + 1) wei; with the entire 50 billion supply staked and boosted once
that is about 5e14 wei per day per asset, and with 30 boosts at the same time (2.11) about 1.5e16 wei (0.015 DAI or
WETH). Values observed in tests are between 7e6 and about 1e11 wei.

**Impact.** The sum of amounts owed can exceed the amount credited to the ledger by this dust. It becomes visible
only if the ledger is drained completely: the last claim then reverts with `RewardExceedsCredited` (both assets are
paid together, so one short asset blocks the claim) until the difference is topped up through the permissionless
`inject`. No way to profit from it was found.

**Why v1.0.0 keeps it.** On Ethereum mainnet the condition can be made impossible by a deployment parameter, without
changing the audited code.

**Mitigation.** Period boundaries are `U0 + k × 86400`. Ethereum mainnet block timestamps are all ≡ 11 (mod 12).
The deployed `U0` must be a multiple of 12, so that no block timestamp can equal a boundary. This stays true if the
slot time is changed once, to 8, 6, 4, 3 or 2 seconds; after several changes it depends on when they take effect.
It does not hold with 1-second slots, and it applies only to Ethereum mainnet. Neither the contracts nor the
deployment check verify `U0 % 12`; the deployment parameters must (7.11).

**Location.** `src/base/StakingPersonal.sol`, `_slow` (the `y == nowTs` branch when `y` is also a window end).

**Related case, not an audit finding: the second a lock window starts.** The same kind of dust arises one boundary
earlier, on both
settlement paths. A wrong or unrevealed vote earns no dividends on the voted amount for 30 periods, starting at a
period boundary. If a block's timestamp equals that exact second and, within it, a stake reduction lowers the
global weight before such an account is settled, the accumulator increase of that second is still credited to the
voted amount, and the same amount is injected again when the window ends. The sum owed then exceeds the amount
credited by at most (whole tokens in the global weight) wei, with the same effect as above: the last claim reverts
with `RewardExceedsCredited` until the difference is topped up through `inject`. One second later the books match.
The condition and the mitigation are the same: a block timestamp equal to a period boundary, which is impossible
on Ethereum mainnet while `U0` is a multiple of 12 and the slot time is as above. The deployed `U0` is 0.

### MT-04 `entitlementOf`, `claimBreakdown` and `referralItems` under-report; use `previewClaim`

**Severity.** Low (read-only).

**Behavior.** These read-only functions do not return everything a user can claim.

- `Settlement.entitlementOf` and `LensMarkets.claimBreakdown` read only the position bought without a promoter.
  Positions bought through a promoter are stored under separate keys and are left out: a user whose only position
  was bought through a promoter is shown zero; a user with both kinds is shown only the direct part.
- In a market that has promoters, the creator fee (in `entitlementOf`) and the promoter fee (in `referralItems`) are
  shown as zero until every bought option has been finalized.

Refund outcomes (Void, governance failure) are not affected.

**Impact.** Display only. `claim` and `previewClaim` do not use these functions and pay and preview the correct
amounts.

**Why v1.0.0 keeps it.** No funds are affected, and `previewClaim` already gives the exact amounts.

**Mitigation.** Front ends and indexers show claimable amounts from `previewClaim`, passing for each promoter address
in the buy-in events its id (`Admin.promoterId`, 5.15), and do not rely on the three functions above.

**Location.** `src/Settlement.sol` (`entitlementOf`, `referralItems`); `src/split/LensMarkets.sol`
(`claimBreakdown`, `referralItems`).

### MT-05 Two display deviations in `LensStake`

**Severity.** Low (read-only).

**Behavior.**

- Window width. `LensStake` scans the last 34 keys of a staker's key list (`M + 2` plus two days), while
  `StakeVote`, which enforces the allowance, scans 35 (5.10). For an extreme account the lens can miss one key
  that is still locked, so its display of locked and occupied amounts can be too low. In later tests no such
  account could be built: at most 33 keys were found to follow a key that is still locked.
- `used` in `previewQuota`. The lens takes `used` from its own lock split, which subtracts a correctly voted amount
  only after that key is ready; `StakeVote._quota` subtracts it unconditionally. When a key is not yet ready and the
  account has correct votes, the displayed `used` is too high.

A related display detail, not an audit finding: for an account with no ballot in a market, `ballotState` returns
zero `amount` and `state` together with the window times derived from period 0 (non-zero `boostStart`, `boostEnd`
and `lockEnd`). A zero `state` identifies the empty case (its `R` is also zero); a ballot withdrawn during the
commit phase also has a zero `amount`.

**Impact.** Display only. The real allowance, the `q` field of `previewQuota`, is read from `StakeVote` and is not
affected; no funds and no voting decisions depend on these fields.

**Why v1.0.0 keeps it.** The deviations are confined to display fields of a lens contract.

**Mitigation.** Front ends treat the actual call results (and `q`) as authoritative.

**Location.** `src/split/LensStake.sol`, `_lockSplit` and `previewQuota`.

### O-1 The boost acts on stake minus mis-voted amount, and the clipped part is recycled at a time the account chooses

**Behavior.** A correct vote adds 99 extra shares on min(correct amount, stake), but only on the part of the stake
not covered by amounts voted incorrectly in open windows (unrevealed amounts count as mis-voted): the boost acts on
(stake − mis-voted amount). When stake is withdrawn, the boost above the remaining stake stops at once and no longer
counts in the total weight. When the stake is still there but mis-voted or unrevealed amounts leave too little of it
for the boost, the dividends accrued by the excess boost are not paid to the account; they are held on it and later
recycled into the staking pool (called re-injection in section 5), to be released again over 30 days from the next
period boundary. The whitepaper does not describe this.

Recycling happens when the account itself stakes, unstakes, commits to a vote or raises a commit, or, once the
windows of all the keys it has voted under have ended (including keys whose ballots were later withdrawn), when
anyone settles it. While a window is open nobody else can trigger it, so the account chooses the time; staking or
unstaking 1 wei is enough.

**Impact.** Amounts recycled while boost windows are open are distributed at boosted weights, so a larger part goes to
accounts holding a boost at that time (possibly the clipped account itself, or another account of the same person) and
a smaller part to stakers without a boost, compared with recycling after the windows end. An account whose boost is
already reduced by its own mis-voted or unrevealed amounts can therefore, acting alone, receive more by staking or
unstaking as little as 1 wei, once or repeatedly, while a window is open than by not doing so, and stakers without a
boost then receive less. How much depends on the situation: in tests with one such transaction a day the account
received between 2% and 18% more, and in one constructed example a staker without a boost received about 16% less than
if the clipped account had not triggered the recycling. These figures are examples, not limits.

**Rationale.** A boost cannot reward more stake than the account has; clipped dividends go back to all stakers, the
account among them, rather than to the account alone. Amounts are bounded: nothing is created or lost and no
principal is touched, and what is recycled is limited to the dividends accrued by the clipped account's own excess
boost. In testing, an account acting alone whose stake covered its boost and its mis-voted amounts never received
more by unstaking and then triggering than by not unstaking at all (randomized tests over 401 scenarios and
targeted tests; this is reasoning and testing, not a proof). Together with a second account of the same person that
holds an unused boost, and a boost that the person holds while the recycled amount is released, the person can
receive more, and a staker without a boost less, than if the clipped account had not unstaked at all. After the
windows of all of an account's keys end, anyone can trigger its recycling immediately.

**Location.** `src/base/StakingPersonal.sol`: `_applyCut`, `_escrowUp`, `_tailFlush`, `_poolAmt`.
