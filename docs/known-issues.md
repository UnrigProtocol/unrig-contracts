# Known Issues

This document lists behavior of the Unrig Protocol v1.0.0 contracts that is intentional: trust assumptions,
economic and game-theoretic edge cases, dependencies on external systems, known limitations, and the audit
findings that were acknowledged and not changed. Each item states what the contracts do and why they were
designed that way.

Items listed here, issues in published audit reports, and behavior described in the whitepaper are not
vulnerabilities for the purposes of the bug bounty (see [SECURITY.md](../SECURITY.md)). If the deployed code does
not behave as described here, that is a bug and should be reported.

Conventions:

- `WP Ch.N` refers to chapter N of the [whitepaper](whitepaper/whitepaper.md).
- E is a market's `endTime`; "E+12h" means 12 hours after it.
- "Deployed layout" means the 18 contracts listed in the README, deployed in that nonce order. `MarketsSplit`
  creates `MarketMath` in its constructor. `Markets`, `Staking`, `Lens`, `StakingSplit` and the `_BuildCheck`
  contracts are not deployed. Where a function exists in both layouts, the deployed one is meant.
- Amounts such as "50" or "100" are in the market's settlement unit (USDC-denominated markets hold DAI; see 3.9).
  The $UNRIG supply is 50 billion: 42.5 billion for market minting, 5 billion for Early Rewards and 2.5 billion
  for the Ecosystem Fund.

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
effective its markets cannot be created (`MarketFactory.createMarket` reverts `VersionNotEffective`).

**Impact.** All $UNRIG holders and stakers can be diluted up to the remaining market-minting allowance. Newly
minted tokens can be staked, earn the staking share of protocol fees and vote in later markets. Buy-ins in markets
opened after the allowance is taken get a smaller or zero reservation, which reduces the minting of winning
traders, creators, promoters, treasury and team. If the registration is the next entry after a version, it also
caps that version's voting allowance once effective (see 6.4).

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

**Impact.** A revocation delays a new version by at least another 168 hours. A `MinterRevoked` event is emitted.

### 1.3 The token owner, each version's Admin owner and the Ecosystem Fund operator cannot be changed

**Behavior.** The token owner and the Admin owner are `immutable`; there is no transfer, accept or renounce
function. The token is deployed once, so every version shares the same token owner. The Ecosystem Fund operator
is also `immutable` (see 1.14).

- Lost token owner key: no new minter can be registered, so no future version can create markets; the current
  version keeps working and becomes the last one.
- Compromised token owner: the attacker can register a minter that mints after 168 hours and accounts Early
  Rewards (1.1, 1.17). The legitimate holder can only revoke the last pending entry; both sides hold the same
  permission and the owner cannot be replaced.
- Lost Admin owner key: that version's new-market switch stays in its last state, open or stopped, forever.
- Compromised Admin owner: can stop new markets in that version indefinitely.
- None of these affects buy-ins, exits, settlement or claims in existing markets.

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
  parameters; the order and the parameters are not checked by the contracts.
- At nonce 0 the `Token` constructor mints 2.5 billion to the precomputed nonce-17 address (the Ecosystem Fund,
  not yet deployed), writes the precomputed nonce-16 address as the only caller of `mintEarlyRewards`, and
  registers the precomputed nonce-4 address (`MarketsSplit`) as minter 0, effective immediately with no 168-hour
  delay. Until the right contracts occupy these addresses, whoever deploys code there obtains the corresponding
  power: the genesis minting right (up to the 42.5 billion market allowance), the Early Rewards minting right (up
  to 5 billion), and the 2.5 billion. The same holds for every other `immutable` written from a precomputed
  address. Mainnet deployment therefore uses a restricted deployer: either an externally owned account that sends
  the 18 transactions in order, or a deployer contract that accepts only its creator.
- After deployment the runtime code at each of the 18 addresses is compared byte by byte with the build
  artifacts (with `immutable` regions masked on both sides), and every `immutable` is read back through its
  getter. Contracts with identical code but different wiring pass the code comparison, so the getter check is
  required. `MarketsSplit` is deployed from the via-IR artifact; the other 17 contracts, including `Settlement`,
  from the legacy (optimizer 200 runs) artifacts. If any transaction is wrong, the whole set is discarded and
  redeployed at new addresses.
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
  to them directly), Early Rewards (accounted, then minted to the recipient after unlock), and the fund's monthly
  releases transferred out by its operator.
- The treasury also receives the 50 creation fee; 20% of the protocol fee; the zero-winner remainder after the
  fee; the distributable profit when the winning weight is zero (no minting in that case); the whole bond pool
  when the winning option holds no bond shares (everyone backed a wrong option, or the creator's 100 when nobody
  reported); the creator's 100 on governance failure; and the whole pool when a market resolves Void and nobody
  supported Void locally.
- Nothing prevents the treasury, the team or the Ecosystem Fund from staking, voting or receiving dividends, and
  $UNRIG transfers are unrestricted.
- The voting allowance is one tenth of the stake held 3 days before the commit (minus amounts in use), bounded by
  stake minus amounts in use. A stake of 2.5 billion gives at most about 250 million votes per market. The fund
  can stake only what has been released (100 million at deployment, then 100 million per 30 days). Correctly voted
  allowance earns a 100x dividend weight for 30 days.

**Rationale.** WP Ch.6: 5% of the supply is the Ecosystem Fund and there is no pre-mint for treasury or team; the
fund will stake part of its tokens and take part in Community Sovereign Voting early on. WP Ch.5: stakers'
returns are tied to the protocol's long-term health, and the 3-day lookback prevents buying tokens just before a
vote. The treasury's receipts are all stated in the whitepaper; it does not say whether the treasury or team
stake or vote.

**Impact.** Traders and bond holders in markets that reach Community Sovereign Voting, and other stakers (whose
dividends are diluted by the 100x boost). Mitigated by the 3-day lookback, the 10% per-market cap, the fund's
release schedule, commit-reveal voting, voting being the last resort after local reporting and UMA (WP Ch.4), and
public addresses.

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
are reached together; the cap guards against rounding and misbehaving minters.

**Impact.** Whether early participants receive their rewards depends only on the contract rules and actual
minting. The 5 billion cap is enforced in both `EarlyRewards` and `Token`.

### 1.11 The three $UNRIG allowances (42.5 / 5 / 2.5 billion) are counted separately and cannot be moved between each other

**Behavior.**

- Market minting, 42.5 billion: managed by the minter ledger in `Token`. Available = 42.5 billion − minted −
  reserved; only registered and effective minters can reserve and mint.
- Early Rewards, 5 billion: minted only through `Token.mintEarlyRewards` by the address written at construction,
  counted separately (`earlyRewardsMinted`), not part of the ledger's `minted`.
- Ecosystem Fund, 2.5 billion: minted once in the `Token` constructor; nothing can mint it again.

**Rationale.** The whitepaper splits the supply 85% / 10% / 5% with separate purposes. Separate counters mean
that unminted Early Rewards do not create market allowance and full market minting does not crowd out Early
Rewards. The early-phase line looks only at market minting, so Early Rewards minting cannot end the phase early.

**Impact.** `Token.totalSupply()` includes only minted tokens; credited but locked Early Rewards are
`EarlyRewards.credited() − claimedTotal()`. Unused allowance in one bucket never moves to another: Early Rewards
that are credited but never claimed never exist, so the total supply can stay below 50 billion. `HARD_CAP`,
`MARKET_MINT_CAP`, `EARLY_REWARDS_CAP` and `ECOSYSTEM_FUND_SUPPLY` are constants readable on-chain.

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
upgrade. Only the operator can call the fund, and it can:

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

**Behavior.** The fund's own 2.5 billion leaves only through `withdraw` (limited to released tokens). Any balance
above "2.5 billion − withdrawn − staked" (for example tokens returned by a partner or sent by mistake) is surplus,
readable through `surplus()`. Surplus can be taken only with `sweep(TOKEN, to, amount)`, up to the surplus, and
reverts `ExceedsSurplus` beyond it. Surplus cannot be staked, used for voting or withdrawn, and sweeping it does
not change "withdrawn" or "staked". Staking dividends (stablecoin, WETH, native ETH) paid to the fund leave only
through `sweep` with no cap; `claimReward` only brings them into the fund. The fund has `receive()`.

**Rationale.** Tokens sent to the contract need an exit, and that exit must not raise the allowance; otherwise
anyone could change the release schedule by sending tokens to the fund.

**Impact.** Whoever sent tokens by mistake depends on the operator to return them. `sweep` cannot touch the
fund's unused allowance; `Swept` records asset, recipient and amount.

### 1.17 A minter registration also grants Early Rewards accounting rights

**Behavior.** `EarlyRewards.allocate` and `credit` require only that the caller is a registered and effective
minter in the token registry, not specifically the first version's `MarketsSplit`. `allocate` computes the amount
from the `participantMint` and `totalMint` passed in and uses `Token.minted()` only to locate the phase; it does
not check that the numbers correspond to a real mint. `credit` assigns the caller's holding to any user, up to
what the caller holds. A new version's minter therefore decides by its own code whom to credit and how much;
`EarlyRewards` enforces only the 5 billion cap and the unlock rules. The genesis minter is effective from
deployment.

**Rationale.** Early Rewards belong to the protocol, not to one version; a new version accounts within the same
allowance through the same registration, and the public delay in WP Ch.9 covers this right as well.

**Impact.** A registered minter can take Early Rewards allowance not yet accounted, up to the cap. Mitigated by the
168-hour delay and revocation of the last pending entry (1.1, 1.2), per-minter holdings, the cap enforced in two
places, and the 12-month unlock after the phase ends.

## 2. Economics and Game Theory

### 2.1 Local reporting relies on a fixed 100 bond and a 12-hour window; a result can lock at E+12h, before the UMA window opens

**Behavior.** For the first 12 hours after E only the creator can report, and cannot report Void. The creator's
100 bond was paid together with the 50 creation fee at market creation (150 in total); reporting only binds that
bond to the reported option. A report opens a 12-hour verification window; if nobody challenges, the result locks
locally. A creator who reports at E with no challenge locks the market at E+12h, while the UMA window opens at
E+48h. Each challenge costs 100, must name an option different from the current published result, and resets the
window to 12 hours, until E+108h. The 100 bond and the 50 fee are constants independent of market size, and all
bonds and fees are paid in the stablecoin, including in ETH-denominated markets. The winners split the whole bond
pool per share. The creator may also be a large buyer in the market.

**Rationale.** WP Ch.4: if the creator lies, anyone can post a bond to challenge, and a successful challenger
shares all bonds of the wrong side; most markets are decided at this layer, while UMA arbitration and Community
Sovereign Voting constrain the first layer by their existence, like courts.

**Impact.** If a wrong result is not challenged within 12 hours, the market settles on it. Challengers must have
100 in the stablecoin and gas ready within the window. In very large markets 100 is small relative to the stakes,
so both false reports and frivolous challenges are cheap. Mitigated by: anyone can challenge (including the
traders who would lose); the creator can be challenged with Void during the first 12 hours; challenges can go back
and forth, each resetting the window until E+108h; UMA runs in parallel from E+48h; `ResultReported` and
`ResultChallenged` events.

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

**Rationale.** WP Ch.4: whatever stage they enter at, those on the correct side share equally per share; it also
specifies where bonds go when the creator does not report, when everyone reported wrongly and when nobody reported.

**Impact.** Early correct reporters and challengers are diluted by later ones; the creator loses the 100 to the
winners when not reporting; the treasury takes the whole pool when everyone was wrong or nobody reported. Each
share is a real 100 payment.

### 2.3 One closing challenge of 100 prevents the local result from locking, and it is refunded on governance failure

**Behavior.** Reports and challenges must be made before E+108h, and the verification window expires before
E+120h at the latest. When the last report or challenge happens after E+96h, the window extends past E+108h. Then
during [E+108h, E+120h) anyone (except a creator who did not report in the exclusive period; the creator can never
back Void) can make one closing challenge with an option different from the published result. This sets a
permanent "disputed" flag: the local result can no longer lock, and the market can only be decided by UMA
(delivered before E+120h) or by Community Sovereign Voting (E+168h). A closing challenge does not reset the timer
and does not change the published result. On governance failure non-creator bonds are refunded at face value, so
the bond that pushed the market into Community Sovereign Voting costs nothing in that case.

**Rationale.** WP Ch.4 removes only two effects of a closing challenge: resetting the timer and triggering
settlement directly. The requirement that there be no valid challenge during the window still applies between
108 and 120 hours, so a running window cannot win locally once a closing challenge on a different option appears.
This removes the tactic of a last-moment report at hour 108 followed by a UMA dispute bond to pin a wrong result.
After E+120h closing challenges close and the local record is frozen.

**Impact.** When the published result was correct, winning traders wait until E+168h at the latest and carry the
risk of the vote; honest reporters' bonds are decided by UMA or the vote. Holders of losing positions can use this
path to try for governance failure and a full refund (2.5, 2.6). Mitigated by: the challenger loses 100 if
the final result equals the published option; UMA can still lock before E+120h; the window is only 12 hours and
only open for markets whose verification window crosses E+108h (a market already locked reverts `MarketLocked`).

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
option, 2.3); no UMA lock (one request per option, 3.3; deliveries after E+120h are only recorded); and
zero votes or an exact tie in Community Sovereign Voting (2.6, 2.7). Local Void paths: the creator can
never report, challenge or closing-challenge with Void; others can challenge a published result with Void before
E+108h (including the first 12 hours), closing-challenge with Void in [E+108h, E+120h), or report Void as a backup
reporter in [E+12h, E+108h) when nobody has reported; closing challenges are not accepted if nobody reported before
E+108h. UMA can assert Void and the vote can choose Void. If nobody backed Void locally, the whole bond pool
(including the creator's 100) goes to the treasury; if someone did, the creator's share stays in the pool as a
losing share and is split among those who backed Void.

**Rationale.** WP Ch.4: when no path produces a conclusion the system does not force a result and refunds in full.
Void means the market should have no winner; the two classes of conditions that require Void are fixed in the
contract (WP Ch.8), which also sets where the bonds go.

**Impact.** Winning traders lose their profit; the creator loses the bond and the fee share; stakers lose this
market's 40% fee share. Mitigated by: Void is correct only when its conditions hold; those who wrongly back Void
lose their bonds, wrong voters are locked; a tie requires exactly equal top counts; any path that decides first
closes this one. The cost includes the 100 challenge or closing challenge (refunded on governance failure) and
the UMA dispute bond.

### 2.6 Community Sovereign Voting has no quorum: plurality wins, and zero votes or a tie is governance failure

**Behavior.** At the end of the reveal period the option with the most votes wins, with no minimum participation.
Up to 255 options (including Void) can be voted on, and a plurality is enough, so any single non-zero revealed vote
can decide the result. A tie means the top counts are exactly equal (compared in the smallest unit). A case is
opened at the first commit; a case nobody commits to ends with zero votes and governance failure. Votes count at
the committed allowance, and the whole committed amount goes to the revealed option.

Combined with 2.3 this has the following consequence. In a market with a correct local report, one closing
challenge of 100 on a different option prevents local locking. If UMA does not lock a result either, the market
goes to the vote, and when very few votes are cast a single voter with any non-zero allowance can make a losing
option win. Settlement follows that result: the true winners' principal is paid out to the side that actually
lost. The challenger risks 100 (lost if the published result wins in the end) and the voter risks only the lock
in 2.8. Nothing in the contracts prevents this; it is countered only by participation, since anyone with stake
can vote for the correct result in the same case.

**Rationale.** WP Ch.5: the option with the most votes when reveal ends wins; zero votes or a tie is governance
failure. A quorum would turn every thinly voted market into governance failure, which is itself the full-refund
outcome a losing side wants (2.5).

**Impact.** All traders and bond holders in markets that reach the vote, above all thinly traded and thinly
watched markets. Mitigated by: allowance from the stake held 3 days earlier; at most 10% of the allowance per
market; blind voting; about 30 days of lock for wrong votes; a 100x dividend weight for correct votes, which
rewards participation; cases are public and every staker can vote.

### 2.7 Vote counts become public during reveal: commits from several addresses can be revealed selectively at the end, and exact ties can be arranged

**Behavior.** Committed amounts are public at commit time (`VoteCommitted` carries the allowance), and each
option's count is visible as soon as a vote is revealed; WP Ch.5 itself says the proportions gradually emerge. An
actor can commit from several addresses on different options and decide in the last block of the reveal period
which to reveal, in order to pick the winner or to arrange a tie. Ordering and censorship in the last block are in
the block producer's hands. Once a tie or zero votes (governance failure) results, all revealed votes go
unpunished whatever option they revealed; only the unrevealed part is locked. So arranging a tie has no voter-side
cost for the revealed votes beyond stake being in use and having to stake at least 72 hours in advance. On
governance failure traders get principal and penalties back and non-creator bonds are refunded, which gives
holders of losing positions a motive. Because committed amounts are public, an opponent can match any known large
vote with an opposite commit of the same amount and decide at the end of reveal whether to reveal it.

**Rationale.** For the voter, hedging across two addresses has the same expectation as a coin flip; revealing only
the leading side does not help, because losing and not revealing are penalized the same, so a rational hedger
reveals both and the margin is unchanged. Front ends and reveal services are expected to reveal all votes as soon
as the reveal period begins. The vote has no quorum; only zero votes or a tie are governance failure.

**Impact.** Winning traders and honest voters in markets that reach the vote: if a tie or zero votes is arranged,
the side that should win gets only its principal back. Mitigated by: the unrevealed part is locked for 30 to 31
days without dividends; stake must be held 72 hours in advance; 10% per address per market; later honest reveals
change the counts (a new top count clears the tie).

### 2.8 Voting penalties never slash principal: a wrong vote is locked for about 30 days without dividends

**Behavior.** A wrong or unrevealed allowance is locked until about 30 to 31 days after the period in which the
result falls; it earns no dividends during that time and the withheld dividends go back to the pool. No code path
confiscates staked principal. On governance failure revealed votes are not penalized and earn only the 1x base
dividend, without boost. The cost of attacking the vote is therefore mainly the capital cost of holding and
staking enough $UNRIG plus 30 days of dividends, independent of the size of the market being decided. A correct
vote is one that matches the final majority.

**Rationale.** WP Ch.5: stakers' returns are tied to the protocol's long-term health, so incentives point to the
correct outcome; when nobody can see how others vote, the only positive-expectation strategy is to vote for the
answer one believes is right; correct votes earn 100x, wrong votes are locked for 30 days.

**Impact.** Traders and bond holders in markets decided by the vote. Mitigated by the 10% per-market cap, the
3-day lookback, blind voting and the boost for correct votes.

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

**Impact.** The outcome of Community Sovereign Voting. Mitigated by the per-market cap and the lock for wrong votes.

### 2.10 Commit salts are derived off-chain; a salt that cannot be recomputed means the vote counts as unrevealed, and a leaked signature can reveal a voter's choices

**Behavior.** The contract stores only the hash, the option has at most 255 values, and secrecy and the ability to
reveal rest entirely on the off-chain salt. The reference front-end scheme signs a fixed EIP-712 message to derive
a base key and derives each salt from (market, counter, option). Consequences:

1. Wallets whose signatures are not deterministic (some hardware wallets, MPC, passkeys) and contract wallets
   cannot recompute the salt; if the backup code is also lost, the vote cannot be revealed and is penalized as
   unrevealed (locked until about 30 to 31 days after the result, no dividends on that allowance; unrevealed votes
   are penalized on governance failure too). The Ecosystem Fund votes through its operator and keeps its own salts.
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
the boost is 99 × min(combined allowance, current stake), so two such votes are not two independent boosts. Anyone
can create a market with an obvious outcome, push it to the vote and vote correctly, diluting the dividends of
stakers who do not vote. A boost starts at the next period boundary after the result and lasts 30 days.

**Rationale.** 100x describes the final weight of that allowance, including the 1x base. Boosts are relative
weights: the more people vote, the more they dilute each other, and every market is public, so anyone can vote
along. The only complete fix (paying voters only from the same case's losers) would leave one-sided markets with
no voters. Creating a case costs at least the 50 creation fee and the 100 bond (which goes to the treasury when
nobody reports), plus gas.

**Impact.** Stakers who do not vote see their dividend share diluted. Mitigated by the 10% per-market cap, public
cases and the cost of creating one.

### 2.12 With zero opposing principal the exit penalty is zero, by the whitepaper's formula

**Behavior.** With opposing principal B = 0 the penalty B · ln(M ÷ (M − h)) from WP Ch.1 is zero. This is the
value the formula gives, not a separate rule; the code branch for it (`ExitMath.exitStep`) gives the same result
and avoids a division by zero. When only one option holds funds, exiting it is free; with B > 0 the penalty is at
least 1 smallest unit. The statements that net exit proceeds are strictly below input (WP Ch.1) and that
manipulation has a strictly positive cost (WP Introduction) are summaries; the formula is authoritative. Also,
when the market ends Void or in governance failure, penalties paid on exit are refunded in full (2.5), so the
first statement does not hold then either. While B = 0 the option's weight does not grow. This is one step of the
same-block sandwich in 4.3.

**Rationale.** The formula gives zero when there is no counterparty; there is no counterparty and no weight
accrues.

**Impact.** Only exits that are sandwiched using this step.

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

**Behavior.** The total weight an option emits per second is fixed by the formula, independent of how much the
option holds, and is shared by principal among those present. There is no minimum buy-in and up to 254 options.
Hence:

- 1 wei in an empty option takes all of that option's weight while nobody else is there;
- 1 wei in each of 254 options makes the zero-winner rule (WP Ch.4) almost never apply; when an unpopular option
  wins, the dust holder takes all distributable profit, the traders' minted $UNRIG and the corresponding Early
  Rewards;
- buying with a second wallet that carries the first wallet's promoter id can push the promoter ratio close to 100%.
  A promoter equal to the buyer counts as no promoter (2.16), so the dust must come from another address; a
  creator acting as its own promoter is not restricted. None of this needs permission or much capital.

**Rationale.** The premium exists only while one holder is alone; as soon as others join it is diluted by
principal, which in equilibrium is just early entry. Taking everything with 1 wei only means nobody else was
willing to bear that option's risk at that time. Removing it would require changing "divided by the option's
principal" in the formula or adding a fixed minimum.

**Impact.** Later holders of the same option; creators (the promoter ratio is occupied, lowering the creator's
share to the 30% / 7.5% floor); the treasury (less zero-winner income). Everything is public and anyone can do it;
real capital dilutes the dust immediately.

### 2.15 Self-dealing in one's own market mints $UNRIG and Early Rewards; promoter ids do not stop a second wallet

**Behavior.** Create a market, buy F on both sides, report correctly in the first 12 hours with no challenge: the
cost is about 0.09F in protocol fees (0.06F to the staking pool, 0.03F to the treasury; the team takes no fee
share) plus the 50 creation fee, the 100 bond is recovered, and about 8F newly minted $UNRIG are received (traders
70% plus creator 10%, if the global allowance suffices). During the early phase each of these 8F also accrues 6.25
Early Rewards, about 50F more (capped at 5 billion, unlocked over 12 months afterward). $UNRIG is also voting power
in Community Sovereign Voting. Promoter registration is free and permissionless; a buyer's own address as promoter
counts as no promoter, but a second wallet registered as promoter is not stopped. A creator who uses its own
address as promoter is accounted normally: shares only move between the creator's two addresses, the creator's
share falls by at most a quarter (40% to 30% and 10% to 7.5% are the floors), the total is unchanged, and the promoter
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
positions. Registration is free and permissionless; an unregistered promoter id is booked as no promoter and the
buy does not revert. A promoter that is the buyer also counts as no promoter (pid 0): the buy goes through, and no
promoter record or `hasPromo` flag is set. This is by design: it stops buyers from promoting themselves to take
the creator's share. The whitepaper does not state it. The rule compares addresses only, so a second wallet
registered as promoter is not stopped (2.15). A promoter that is the market's creator is accounted as a
promoter: the creator claims in two roles, the creator share (40% minus the promoter deduction) and the promoter
share (10% within the promoter ratio), which together equal what the creator would get with no promoter, up to
rounding (the creator deduction rounds up and the promoter share rounds down, so the sum can be a few smallest
units lower); the market then has a promoter, so the creator share also waits for finalization (5.4).
Positions are keyed by (user, option, promoter id) and the user chooses which key to exit, so promoted keys can be
exited first; weight already accrued stays with the promoter, only later weight in the unpromoted key is affected.
Creators can also dilute promoters with unpromoted dust. In markets with promoters, promoters and creators can only
claim after every bought option has been finalized once, permissionlessly (up to 254 transactions, 5.4);
without promoters the creator claims in full directly. In zero-winner and zero-weight settlements promoters get
only fee shares, no $UNRIG.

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
the creator 4.5%. The bond pool is distributed as usual. The treasury has a direct interest in this outcome.

**Rationale.** WP Ch.4: in this case the total pool, after the protocol fee, goes to the protocol treasury, no
$UNRIG is minted and the reservation is released.

**Impact.** All buyers lose their principal and the treasury gains. Anyone can prevent it with 1 wei (2.14).

### 2.18 Zero total winning weight: treated as zero winner; winners get only principal, profit goes to the treasury, nothing is minted

**Behavior.** If the winning option has holders but their combined allocation weight is zero, the market is
treated as zero winner: winners get their principal back; the protocol fee (15% of the profit pool) is taken and
split among creator, staking pool, treasury and promoter as usual (the team takes no fee share); the profit after
the fee goes to the treasury; no $UNRIG is minted and the reservation is released (promoters get fee shares only).
It happens when no winning position gained weight while held: ignoring rounding, when no other option had any
principal during each holding period; with rounding, also when the opposition was so small that every weight
increment rounded to zero. The profit pool then consists essentially of earlier exit penalties.

**Rationale.** $UNRIG goes to winners only, and the traders' 70% is split by allocation weight (WP Ch.6); with zero
total weight nobody can receive it, so nothing is minted and the reservation is released (WP Ch.4, Ch.6). Winners'
principal is returned before any fee (WP Ch.2). The alternative, splitting by principal among remaining winners,
would give the whole pool to the largest last-moment inflow, the opposite of WP Ch.1, where money cannot buy time
that has already passed.

**Impact.** Winners in such markets get principal only; the treasury takes the profit. The trigger is narrow and
the amounts come only from penalties.

### 2.19 Void economics: the creator always loses the bond and the fee

**Behavior.** The creator can never report, challenge or closing-challenge with Void, so the creator's 100 is
never on Void. Any Void outcome costs the creator the 100 bond and the 50 fee with no fee share; since the creator
is the only first reporter, the creator has an incentive toward non-Void results. On Void no fee is taken, nothing
is minted and buy-ins are refunded at full input (including penalties paid); the bond pool is split among those
who backed Void, or goes entirely to the treasury (including the creator's 100) if nobody did. Class A conditions
(ambiguous, cannot be independently verified) involve judgment, and losing sides have a reason to argue for Void.
The Void terms are constants identical byte for byte to WP Ch.8.

**Rationale.** WP Ch.4 and Ch.8: the creator may not report Void at any local stage; the creator's bond stays in
the pool as a losing share, and if nobody backed Void locally all bonds go to the treasury.

**Impact.** Creators; winning buyers; the treasury. Mitigated by: anyone can report Void after E+12h; the creator
can be challenged with Void in the first 12 hours; UMA and the vote can both choose Void; those who wrongly back
Void lose bonds or are locked.

### 2.20 Option names block only two ASCII spellings of Void; other spellings work as ordinary options

**Behavior.** Market creation checks that option names are non-empty valid UTF-8 and rejects names that, after
trimming ASCII whitespace and ASCII case folding, equal "void" or "void (protocol option)". Full-width characters,
other Unicode look-alikes and spellings such as "Void." are not blocked. The system Void is index n. If an ordinary
option named like Void wins, it settles as an ordinary option: fee taken, minting, losers not refunded. The creator
is only barred from reporting index n, so the creator can report such an option in the exclusive period.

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
- At each settlement `MarketsSplit` calls `allocate` right after minting and records the market's total
  (`earlyIn`) once.
- The 5 billion and the 1 billion line are reached together (80% × 1 billion × 6.25 = 5 billion); the cap guards
  against rounding and misbehaving minters (2.23).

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
1 billion. If markets stay quiet and minting never reaches it, credited Early Rewards stay locked and the unlocked
amount stays 0. There is no date-based fallback and no admin entry to end the phase early.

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
is small relative to the profit pool. Each bond risks 100 and is lost entirely if wrong (2.2, 2.3).
`CREATE_FEE() == 50e18` and `BOND() == 100e18` are checked at deployment.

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
`entitlementOf` return the parts separately (`bondPart`, `creatorBondPart`); receipts report each item's status and
`NOTHING_OWED` does not revert.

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
payments to a fake PSM, a privilege outside the whitepaper's list. Fixing the UMA adapter gives the team no role
in truth discovery; a different arbitration source can only apply to new markets in a later version. Fixed
treasury, team and operator addresses protect against changing payees after a key is stolen.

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
wrongly. Mitigated by: anyone can dispute on UMA with an equal bond during liveness; DVM results after a dispute
usually arrive after E+120h and are only recorded; the UMA window opens at E+48h, so when the creator reports
honestly and nobody challenges, the market is already locked locally between E+12h and E+24h and UMA requests
revert; the assertion text includes the Void terms and the full market text.

### 3.3 Each option can be sent to UMA only once; with DVM timing, about half a minimum bond can disable UMA for an option

**Behavior.** Each (market, option) can be requested from UMA only once, permanently, whether the earlier request
was resolved false, late or ignored. A disputed assertion goes to the DVM vote, and the dispute itself is not
reported to this protocol (`assertionDisputedCallback` only emits an event). A DVM result delivered after E+120h is
recorded as late, and that option's UMA slot is spent. A DVM round is 48 hours and new requests are voted in the
next round, so a disputed assertion resolves about 48 to 96 hours later; anyone can dispute, not only the asserter;
rounds without quorum roll over, and a request that rolls too often is deleted and never calls back. Tactic: be
the first to assert an option after about E+72h and dispute it oneself during liveness; even the fastest DVM
result then lands after E+120h. Under UMA's rules the winner of a dispute gets back twice the bond minus a 50% burn,
so asserting and disputing oneself costs about half a bond plus gas whatever the DVM decides. If the correct option
was already asserted by someone else, the attacker can only dispute that assertion and loses a full bond if the DVM
upholds it. Early assertions disputed early can still be delivered before E+120h. The order of requests at
exactly E+48h is set by the block producer. WP Ch.4 says the creator can neither control nor prevent this path;
see 8.3.

**Rationale.** WP Ch.4 forbids repeated requests for the same option. Allowing them would only reduce the cost of
the attack to one bond per liveness period; honest parties still have local reporting, closing challenges (for
markets with a report before E+108h) and the vote. Timing is judged by when the result reaches this protocol,
because judging by UMA's internal times would need another layer of external reads and could conflict with a
local lock.

**Impact.** The side that wants a quick UMA decision in a disputed market. The market is then decided by the vote
(or refunded on governance failure) and settles after E+168h. No funds change hands as a direct result. Other
options (including Void) can still be requested once each; self-disputers lose money; UMA settles its own bonds
normally when this protocol records a late result.

### 3.4 UMA liveness is fixed; the deployed value is 43,200 seconds (12 hours). Too long disables the path, too short leaves honest parties no time

**Behavior.** `LIVENESS` is a constructor parameter without range checks and cannot change. Requests open at E+48h
at the earliest, so with a liveness of 72 hours or more an undisputed assertion settles at E+120h or later, is
always recorded as late, and the UMA path of every market in the version is lost. In general, with liveness L an
undisputed assertion can lock a result only if it is made before E+120h − L and someone settles it before E+120h.
The shorter L, the sooner an undisputed assertion, right or wrong, can be settled by anyone and lock the market,
possibly ahead of a running 12-hour local verification window; honest parties must watch and dispute every
assertion in every market within L. The deployed value is a configuration value, 43,200 seconds (12 hours),
aligned with the 12-hour local verification window; it does not appear in the source.

- The unit is seconds: a configuration of 12 means 12 seconds, and the constructor does not check it.
- OOv3 does not check liveness either: with 0 an assertion cannot be disputed and settles as true in the same
  block. The lower bound rests on configuration and deployment checks only.
- The upper bound must include the settlement delay s: with L + s ≥ 72 hours nothing is ever delivered.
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

### 3.5 Changes to UMA governance parameters and OOv3 behavior apply to this version directly

**Behavior.** The minimum bond, the WETH collateral whitelist, the identifier whitelist, DVM migrations and OOv3
upgrades are decided by UMA governance. The adapter reads the minimum bond for every request: it reverts when it
reads 0, and payment must match exactly, so a request signed before UMA changes the minimum must be resent.
Disputes use UMA's default DVM. Bonds are returned or forfeited by UMA directly in WETH, not through this protocol,
and are not part of protocol claims. A UMA result reaches this protocol only when someone calls OOv3's settlement
function, and its time is that transaction's block time. The callback path has no try/catch; when this protocol
receives a false, late, already-locked or repeated result it only records it and does not revert (the adapter only
emits an event for unknown assertions). Whether the identifier is whitelisted can only be checked on mainnet: at
the time of the pre-release mainnet-fork check, `ASSERT_TRUTH2` was whitelisted and OOv3's default `ASSERT_TRUTH`
was not.

**Rationale.** WP Ch.4: the requester posts an arbitration bond as UMA requires, returned if correct and forfeited
if overturned, and the funds never pass through Unrig's pools. The bond is UMA's current minimum and cannot be
overpaid. A reverting callback would lock the bond on UMA's side and make a wrong assertion impossible to dispute,
so "rejecting" a result is implemented as "not applying it, without reverting". There is no try/catch because with
one, too little gas could be swallowed as "delivered" and a result could be lost cheaply.

**Impact.** UMA requesters pay ETH at the current minimum and get WETH back. If UMA governance removes WETH or the
identifier, the UMA path of the version stops working for all markets, which then rely on local reporting or the
vote. Local reporting and the vote do not depend on UMA; front ends can read the minimum bond; settlement on OOv3
cannot be blocked by this protocol. At deployment the minimum bond must be above zero and the identifier
whitelisted (checked once).

### 3.6 UMA assertions include the full market text: request gas grows with text length

**Behavior.** A UMA request reads all text chunks of the market and sends OOv3 a protocol header, the Void terms
(1,021 bytes) and the creator's full text in a fenced block (title, description, all option names). Market text
has no length limit other than the gas limit of the creation transaction; any valid UTF-8, including bidirectional
control characters, is accepted and appears unchanged in the assertion UMA voters see. The gas of a UMA request is
therefore set by the creator's text length, the one exception to the principle that a user's gas does not depend
on quantities outside the user's control. The design target of at most 12.5 million gas for a request with the
largest text has not been measured. The quality of UMA's decision depends on how voters read the text and the Void
terms.

**Rationale.** With the full text in the assertion, UMA voters need not look elsewhere; with only a hash, if such
assertions were systematically resolved false, every assertion would become a positive-expectation target for
disputers. Because the creator writes the text and the assertion must carry it, this is the one exception.
Interfaces and indexers escape bidirectional controls when displaying; UMA assertions carry the original text.

**Impact.** UMA requesters pay gas proportional to the text. If a market's text makes a request exceed the
per-transaction gas limit, its UMA path is unavailable and it relies on local reporting or the vote. Creation is
bounded by the same limit at a higher cost per byte (the text is stored as contract code), which bounds text size;
the assertion includes an anti-injection notice, the text hash and where to read the text on-chain. The notice
refers to "the final LABEL line", which is the protocol's line followed by the asserted option's creator-supplied
label; a label containing line breaks can therefore put further lines that look like LABEL lines after it. The
contracts never parse the text (an assertion is bound to its market and option index by typed fields), and the
notice already states that creator text may imitate such lines.

### 3.7 The ETH price takes the lower of two sources, and an unavailable source gives 0; sources and forwarded gas are fixed, so external changes can silently stop $UNRIG reservations for ETH markets

**Behavior.** The $UNRIG reservation for an ETH buy-in uses the lower of the Chainlink price and the Uniswap
time-weighted price. If either source is unavailable (call fails, malformed return, non-positive price, incomplete
round, timestamp in the future, older than the staleness limit, multiplication overflow), the price is 0: the buy
succeeds but reserves nothing, without notice to the user. Reads forward a fixed amount of gas (300,000 to
Uniswap, 150,000 to Chainlink); if too little gas remains to forward it in full, the whole transaction reverts.
Sources and parameters are fixed. External changes that could disable a source for a long time: Chainlink retiring
or migrating the feed (readings go stale); Chainlink replacing the aggregator behind it with different gas use or
return format; the pool's observations not covering the averaging window; a future hard fork raising opcode prices
beyond the forwarded gas. The constructor checks neither that the feed is ETH/USD nor that the pool's other side is
a dollar stablecoin.

**Rationale.** WP Ch.6: take the lower price, because a low quote only mints less while a high one could exhaust
the minting allowance in one buy-in; if either quote is unavailable, trading continues without a reservation.
Reverting the buy-in would contradict "trading continues", and a stale price could mint too much. A longer window
is harder to push up and slower to follow real price rises; minting less is acceptable. A user who supplies too
little gas gets a revert, which does not count as "unavailable".

**Impact.** $UNRIG minting in ETH markets for traders (70%), creators (10%, of which a promoter can take up to
2.5%), treasury (15%) and team (5%), and the Early Rewards that follow it. Funds are not affected. Pushing the price
up requires both sources to read high; pushing it down or disabling a source only reduces minting. Mitigated by:
lower of two; rounding and exponent bounds on the Uniswap side lean low; the time-weighted window; anyone can call
the pool's function to extend its observations; both sources' status is readable through the lens; both must be
available at deployment (checked once).

### 3.8 `PriceOracle`'s gas limits and error margin are compile-time constants

**Behavior.** `G_UNI = 300,000` and `G_CL = 150,000` were set with margin over estimated cold-read costs; a larger
value only raises the minimum gas limit of ETH buy-ins, which pay only for gas actually used. `EXP_REL_ERR = 1e6`
(a relative margin of 1e-12) is subtracted from the `expWad` result. All three are constants and cannot change
after deployment. If a gas limit were too small, that source would fail on mainnet every time and no ETH buy-in in
the version would reserve $UNRIG.

**Rationale.** The error direction follows the lower-price rule of WP Ch.6. During the audit an error bound for
`expWad` valid for all inputs was established (a relative error below 2.72e-20, far below the 1e-12 margin), and a
mainnet-fork check before release read both sources successfully with these gas limits.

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
part of staking dividends; the treasury. Amounts in DAI do not change, their dollar value moves with DAI. The DAI
route does not go through the `Converter` and is unaffected by the PSM or Circle; USDC entry and exit are exactly
1:1 and remainders below 1e-6 USDC are paid in DAI to the user; the protocol keeps no USDC. `STABLE` must be DAI
at deployment.

### 3.10 The USDC route depends on Maker's LitePSM and on Circle; the PSM address is fixed

**Behavior.** USDC entry requires a whole number of USDC units and a PSM with entry fee 0, not halted and with
enough DAI buffer; exit requires exit fee 0, not halted, and enough USDC balance and allowance in the pocket. If
any condition fails (even a 1 bp fee), the transaction reverts. Circle freezes or pauses: a frozen payer only
affects the payer's own entry; a frozen recipient only affects that recipient's USDC payout; a frozen `Converter`
stops USDC entry for everyone; a frozen PSM or pocket, or a global USDC pause, stops the USDC route entirely. If a
USDC upgrade makes received amounts mismatch, the call reverts. The PSM and pocket addresses are fixed, and the
`Converter` grants the PSM maximum DAI and USDC allowances at construction. Deadlines (for example challenges
before E+108h) are not extended when the USDC route is unavailable; DAI must be used instead.

**Rationale.** Any design that satisfies WP Ch.9 has this external dependency; a switchable PSM slot would be a new
privilege; fee changes are far more common than halts. Funds not getting stuck comes first: the protocol does not
switch currencies for users, and previews match payouts to the smallest unit. Someone else can close the USDC
route only by draining the PSM buffer (tying up a large amount of idle USDC) or through Circle, and that only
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
Settlement never sends native ETH, so a protocol address that rejects ETH cannot block settlement. Payments happen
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
exact value (8.4); `expWad`'s relative error is below 2.72e-20, covered by `PriceOracle`'s 1e-12 margin. Other
functions were not reviewed line by line.

### 3.13 Ethereum's Glamsterdam upgrade (mainnet date not set): deployment and state writes become more expensive; the 2^24 per-transaction execution gas limit stays

**Behavior.** As proposed, Glamsterdam (meta EIP-7773) with EIP-8037 prices code deposits, new accounts and new
storage slots as state gas at much higher rates (per byte about 200 → 1,530; new account about 32,000 → 183,600;
new slot about 20,000 → 97,920; final parameters are those activated on mainnet). The 2^24 execution gas limit per
transaction stays; beyond it only state gas can be paid, with a total cap of 2^32 − 1 per transaction, subject to
the block's remaining state capacity. EIP-7954 raises the contract size limit from 24 KB to 64 KB. Estimated from
these figures (not measured): the 18-transaction deployment, including the `MarketMath` created by the
`MarketsSplit` constructor, costs several times more; `createMarket` stores text as contract code, so 1 KB of text
costs about 5 times more, and above about 9.4 KB of text total gas exceeds 16,777,216, requiring wallets, RPCs and
front ends to support transactions above 2^24 (UMA assertions include the full text, 3.6); a market's first
buy-in and other writes become more expensive in proportion to new slots; lens previews run the write path and
revert, so they become more expensive too. The 150 creation cost of WP Ch.3 is unaffected; only gas changes. Contract
logic is not expected to be affected: the source has no `transfer` or `send` of ETH (the only `.transfer(` is an
ERC-20 transfer in `StakingPersonal`; `PayoutLib.send` is a library function using a low-level call), no
`call{gas:}`, `CREATE2`, `DELEGATECALL` or `SELFDESTRUCT`; `Converter.payEth` forwards all remaining gas and does not
rely on the 2,300 stipend; there are only two `CREATE`s (`MarketFactory._store` for text and `new MarketMath()` in
the `MarketsSplit` constructor); the only fixed gas amounts are `PriceOracle`'s static calls to Uniswap and
Chainlink; `gasleft` is used only in `PriceOracle` and `Converter`. The contracts rely on Cancun transient storage
(`tload`/`tstore` reentrancy locks); the target chain must support it.

**Rationale.** This is a change to the Ethereum protocol, not a design choice of this protocol; the contracts are
not upgradeable (WP Ch.9) and pay gas according to mainnet rules at and after deployment.

**Impact.** The deployer (several times the cost, some transactions above 2^24, tools must support the new rules);
market creators and traders (higher gas; creation of long-text markets above 2^24); front ends, wallets, RPCs and
indexers (transactions above 2^24, EIP-7708 ETH transfer logs). Contract logic does not rely on the 2,300 gas
stipend or fixed-gas transfers.

### 3.14 The `nativeWrap` deployment parameter must be `true`; the `false` branch in `PayoutLib` remains but must not be used

**Behavior.** The markets constructor takes `nativeWrap` (`MarketsSplit.NATIVE_WRAP`, `immutable`). The release must
pass `true`: only then do ETH buy-ins and bonds wrap native ETH into WETH. The `false` branch in
`PayoutLib.collect` (pulling `ETHLIKE` through the `Converter`) is still in the code. With `false`, ETH markets
collect through that branch instead of "pay native ETH, wrap into WETH" and cannot be used as designed, and the
parameter cannot be changed afterward. Stablecoin paths (creation fee, bonds, USDC-denominated buy-ins) do not read
it.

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
new version's minting rights), with no pause and no emergency settlement. Results lock at the rule time without
anyone sending a transaction, and the design assumes that nobody can control how Ethereum runs.

**Impact.** Participants who challenge, closing-challenge, commit, reveal, dispute on UMA or settle UMA assertions
close to a deadline. Mitigated by 12- or 24-hour windows, permissionless challenges and disputes, reveals that
others can send (`revealFor`), and a public salt derivation rule so users do not depend on one front end.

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
withdraw after the exit; if the victim's side is then empty, that withdrawal is free and its reservation fully
released (2.12). Example: 100 on each side; the attacker adds 10,000 to the other side, and A's exit of 100
costs about 99.5 instead of about 69.3. Exits take an optional minimum net payout (`minNet`, 0 disables the
check); buy-ins take no slippage parameter. Neither takes a deadline, so a pending transaction can execute much
later against whatever state exists then. When several users exit in one block, earlier exits are cheaper than
later ones (example: 990 against 10, ten exits of 99 each; the first pays 1.05%, the tenth 24.13%), and the block
producer decides the order. Rushes to enter or exit when news breaks before `endTime` are exposed to ordering in
the same way. Overpaid penalties go to the penalty pool and follow the final result.

**Rationale.** WP Ch.1 fixes penalty pricing at "this moment". An optional floor on the exit side lets the user
reject a changed price without changing the formula. On the buy side the time increment within a block is zero and
the entry reading locked at entry cannot be changed by others, so there is nothing to protect. WP Ch.1 guarantees
path independence for one person splitting an exit, not equal cost for different people exiting in the same
block; removing the difference would require changing the formula.

**Impact.** Early exiters, especially with `minNet` 0, and later exiters in the same block. Front ends set
`minNet` to the quoted net payout by default; penalties round up, so splitting does not pay.

### 4.4 Local reporting is first come, first served: racing for the report at hour 12, colliding challenges and copied reports

**Behavior.** The report slot goes to the first transaction; once a report exists, further reports revert. For the
first 12 hours only the creator can report; from that second on the creator cannot and anyone else can report as
a backup reporter. A creator who did not report in the exclusive period cannot later challenge or closing-challenge.
A challenge changes the published option, so if two honest users challenge with the same option at the same time
only the first succeeds and the second reverts as "same as current". Closing challenges do not change the
published option, so several users can closing-challenge with the same (different from published) option. Copying
a pending correct report takes the report slot; the original sender can later only challenge or closing-challenge
with that option if the published option changes. Being the reporter carries no extra share; each bond is one
share.

**Rationale.** WP Ch.4's mutual-exclusion rule: the same answer cannot be staked repeatedly, to prevent resetting the
timer or inflating counts. The creator's exclusion after the exclusive period follows the whitepaper's "anyone
except the creator". Back-and-forth challenges are allowed as written.

**Impact.** Honest reporters who want a bond share on the correct option; creators who come online after 12
hours. A front-run reporter loses only gas; wrong reporters' bonds go to the correct side; shares are split equally
per 100 bond regardless of order.

### 4.5 Voting eligibility: the 3-day lookback point moves with every increase; after a new version takes effect there is an additional cap

**Behavior.** The voting allowance uses the stake balance at a single point 72 hours before the transaction (no
continuous holding required; strictly before the lookback point). The maximum per market is (lookback balance −
parts still locked by votes or penalties) ÷ 10, rounded down, and no more than the current stake minus the same
amount in use. A first commit must be made in [E+120h, E+144h), so the lookback point falls between E+48h and
E+72h: stake added before E+48h always counts, stake added between E+48h and E+72h depends on when the commit is
made, and stake added later cannot vote in that case. Replacing a commit with a larger amount recomputes the
lookback point at that moment; same or smaller replacements and withdrawals do not check the allowance. After the
next minter takes effect, allowances in markets of the older version are further capped by the balance before
that effective time or the market's opening time, whichever is later (6.4).

**Rationale.** WP Ch.5: attackers cannot buy a large amount of tokens just before voting to sway the result. The
lookback is strictly earlier, erring early. The version-migration cap keeps tokens minted by a new version from
deciding votes in older markets; falling back to the opening time avoids frozen votes for markets opened after a
switch back to the old version.

**Impact.** Stakers who want to vote must stake in advance; staking after a market reaches the vote is too late;
stake added to an old pool after a new version takes effect cannot vote in old markets opened before it. The
Ecosystem Fund follows the same rule. In `LensStake.previewQuota`, the `q` field is the real allowance; `hist` is
always 0 and `used` follows a different basis, for display only (MT-05).

### 4.6 Staking dividends are injected when the first settlement transaction happens and released linearly over 30 days to whoever is staked during release

**Behavior.** The 40% fee share enters the staking pool only at the first settlement after the result locks (anyone
calling `settle`, or a claim that settles along the way), which may never happen. Each injection is released per
second over 30 days from the next period boundary. New stake counts in the denominator immediately and unstaking
has no cooldown, so dividends go to those staked during release, not to those staked when the fee arose. Someone
who sees a large locked but unsettled market can stake first and then trigger settlement. The Ecosystem Fund, as a
staker, shares the same dividends. Injection is permissionless: DAI or WETH transferred directly to the staking
ledger (`StakeLedger`) is credited as dividends for everyone at the next injection (5.2). Releases during a
period with no stakers are re-scheduled as one entry for later stakers.

**Rationale.** WP Ch.5: 40% of protocol fees flows continuously to the staking pool, implemented as linear
release. Linear release makes timing unprofitable and prevents a flash loan from taking an injection in one
transaction; staking and claiming in the same transaction yields 0; releases while nobody is staked do not go
entirely to the first staker to return.

**Impact.** Long-term stakers share dividends that have arisen but are not yet injected, or are being released,
with newcomers. Mitigated by the 30-day linear release and zero yield within a single transaction.

### 4.7 Rewards, penalties, locks and dividend releases are aligned to 24-hour period boundaries

**Behavior.** The whitepaper says "30 days"; the implementation aligns to whole-day boundaries counted from the
period origin `U0`:

- boosts and zero-dividend penalties start at the first boundary after the result and last exactly 30 periods;
- a wrong vote's lock runs from the commit to the same end point, about 30 to 31 days in practice;
- between the result and the first boundary a losing vote cannot be unstaked but still earns the 1x dividend;
- several correct votes in the same period merge into one boost key with one countdown;
- when several votes resolve on the same day, the correctly voted allowance is released only after all votes of
  that period are classified, up to 24 hours later;
- early termination of scans is correct only because the period length is a constant 24 hours.

**Rationale.** Second-precise alignment would make processing unbounded; whole-day alignment keeps catch-up
constant without shortening the 30 days. Starting the zero-dividend penalty at an earlier boundary would deduct
before the verdict, which could not be recovered later. Global boosts are summarized per day so that personal and
global accounts match once a whole day is in.

**Impact.** Voters: locks last 30 to 31 days, and boosts or penalties start up to 24 hours after the result. On
governance failure revealed voters are unlocked right after classification, without day alignment.

### 4.8 The creator sets `endTime` freely; the resolution timeline is not linked on-chain to when the event actually happens

**Behavior.** The whole 12 / 48 / 108 / 120 / 168-hour timeline starts at the creator's `endTime`. Creation only
requires the opening time to be no earlier than now and `endTime` to be after opening, with no minimum or maximum
duration (times are 40 bits); once created, text, options and times cannot be changed and the market cannot be
canceled. If `endTime` is before the outcome can be known, the exclusive period, the backup period and even the
vote may finish before the result exists; if it is after the event, buy-ins stay open after the result is known.
From `endTime` buy-ins and exits close and the creator can report. A market can last decades, with the 100 bond
and all buy-ins locked until resolution (the 50 fee goes to the treasury at creation).

**Rationale.** Buy-in close, exit close and event expiry are the same moment; requiring `endTime` after opening
guarantees a trading period. The whitepaper sets no duration limit, so none is imposed. WP Ch.1 handles late money
with "money cannot buy past seconds".

**Impact.** Buyers and reporters (a market may enter reporting before the result can be known); the creator's own
100 bond. Mitigated by Class A Void terms, which apply on all three paths (WP Ch.8); challenges and the vote can
switch to Void; governance failure refunds in full.

### 4.9 All windows are half-open; an endpoint second belongs to the next phase or to the locked side

**Behavior.** Reports within 12 hours of E are creator-only, backup from hour 12, closed from hour 108;
challenges close at hour 108; closing challenges run in [E+108h, E+120h) and require a report before E+108h (a
precondition the whitepaper does not state; see 8.1); UMA requests run in [E+48h, E+120h); UMA results
delivered at or after hour 120 are late; a local verification window locks at its deadline second, so a challenge
must land strictly before it; from E+168h the vote result is read; commits run in [E+120h, E+144h) and reveals in
[E+144h, E+168h); buy-ins run in [opening, `endTime`) and exits require a time before `endTime`. Weight does not
grow within one timestamp, and buy-ins in the same block get the same entry reading regardless of order. Stake
checkpoints in the same second overwrite the last entry; the lookback is strictly earlier, so the exact lookback
second does not count. Early Rewards unlock in whole 30-day periods from the second the phase ends, with no
partial periods; the Ecosystem Fund's first tranche is released in the deployment second and one more every full
30 days.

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
settlement that brings cumulative minting to 1 billion, and unlocking counts from that second; without it nothing
unlocks. Markets with no reservation, or with zero winning weight and therefore no minting, do not call `allocate`.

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

### 5.2 Rounding always favors paying less; remainders and tokens sent by mistake stay in the contracts, except that tokens sent to the staking ledger become dividends

**Behavior.** Every division rounds down: each fee share, the four minting shares, winners' profit and $UNRIG, bond
shares, promoter shares and Early Rewards (5.16); the fee remainder joins distributable profit; the creator's
promoter deduction rounds up and is then capped, so the creator receives a few smallest units less. Unminted
reservations are released to the global allowance at settlement. Each market pool has a cap "cumulative payouts ≤
this market's pool", beyond which payouts revert. Division remainders stay in `MarketsSplit`; there is no sweep
function. The `mint` field of the `Settled` event is the amount before the four minting shares are rounded down,
so the amount actually minted is 0 to 3 wei lower; `Token.minted()` and the sum of the `MarketMinted` events give
the exact figure.

- Tokens transferred directly to `MarketsSplit`, `Converter`, `Token`, `EarlyRewards`, `StakeFund` or `StakeVote`
  belong to no pool and cannot be recovered.
- The staking pool is different: `StakeLedger` books dividends from its balance, not from a ledger of what was
  received. `StakingGlobal.inject` credits "balance − (injected − paid out)", so DAI or WETH transferred directly to
  `StakeLedger` is credited, at the next permissionless injection, as dividends to all stakers.
- The Ecosystem Fund is also an exception: surplus $UNRIG on its balance can be taken out only by the operator
  through `sweep`, up to the surplus (1.16); dividend assets in the fund leave through `sweep` without a cap.
- On the staking side, remainders carry over to the next period or stay in the user's entitlement.

**Rationale.** A remainder is what is left after every entitlement has been assigned; nobody is entitled to it, so
the whitepaper's promise that entitlements stay claimable (WP Ch.2) is kept. Adding a sweep entry, a remainder
ledger and a role for at most a few dozen wei per market, plus extra gas for every claim item, is not worth it.
Rounding only toward paying less means nobody exceeds the exact share and entitlements do not depend on claim
order. Market pools are derived from the ledger, not from contract balances, so outside balances cannot make a
market pool pay more; a sweep would need a configurable destination, a new mechanism and a new privilege. The
staking pool, by contrast, distributes whatever its balance holds beyond outstanding entitlements, so anyone can
add to the dividends; this cannot make it pay more than its balance.

**Impact.** Each item pays less than one smallest unit short (the creator's promoter deduction a few units);
remainders and tokens sent by mistake to the contracts above stay there forever; DAI or WETH sent by mistake to
`StakeLedger` goes to stakers; $UNRIG sent to the fund can only be returned by its operator. Each market's three
pools have cumulative payout caps; the staking side checks that payouts do not exceed credits.

### 5.3 $UNRIG reservations are a global, first-come resource held for the life of a market

**Behavior.** Each buy-in reserves 10 times its USDC-equivalent value from the token. The allowance is the single
42.5 billion market-minting allowance (Early Rewards and the Ecosystem Fund are separate); when it is short, the
reservation is truncated without reverting, in transaction order (decided by the block producer). There is no cap
per buy-in, per market or by duration. A reservation stays with the market until an exit releases the part matching
the net payout, or settlement releases all of it (actual minting never exceeds the reservation); if a market never
settles, it is never released. Large, long-lived positions (including self-dealing) can hold the global allowance
for a long time, truncating the reservations of later buyers. The same allowance is shared by every version and
every effective minter (1.1, 6.2). For ETH markets the reservation also depends on both price sources being
available at the moment of the buy-in (3.7).

**Rationale.** WP Ch.6: when the global allowance is short, new buy-ins proceed with a smaller reservation, and
with no allowance at all they proceed without one; actual minting is never more than 10 times the profit pool.
Exits release only the reservation matching the net payout; the part matching the penalty stays in the market.

**Impact.** Buyers while the allowance is exhausted, and the traders, creators, treasury and team of those markets
at settlement, receive less or no $UNRIG. Funds are not affected. Exits release their part and settlement releases
everything; holdings are public (`heldOf`, `available`); settlement is permissionless and claims settle along the way.

### 5.4 Promoter accounting requires finalizing each option (up to 254 transactions); claims are made per position key

**Behavior.** In a market with a real promoter (the promoter is not the buyer; a creator acting as promoter counts),
every option that was bought must be finalized once, permissionlessly (`finalizeOption`), after the market ends.
Until all are finalized, creator and promoter fees cannot be claimed: a `claim` containing either reverts as a
whole, and `previewClaim` reports them as not ready. Options never bought need no finalization. A market where the
only promoter was the buyer itself is not marked as promoted, and the creator claims in full once the result locks.
When the creator promotes its own market, the market is marked as promoted and the creator share also waits for
finalization. Promoters claim per (promoter, option); winners claim per promoter id on the winning option, one item
per promoter id used. Each finalization costs constant gas regardless of the number of options; promoters with
many items can claim in several transactions.

**Rationale.** Using the closed-form integral as denominator would not equal, as an integer, the sum of promoter
weights computed with the same rounding, so the shares could sum to more than 1 and the last claimant would be
short. Folding finalization into settlement would loop over options; with many options it would exceed the
transaction gas limit, and dust in every option could make a normal market impossible to settle. Claims are per item
so that users who bought in many small pieces are not pushed past the block gas limit.

**Impact.** Creators (for the promoter deduction) and promoters in promoted markets wait until every bought option
is finalized; whoever sends finalizations first pays the gas (finalizing all 254 options of a dusted market costs
about 2.8 million gas in total). Other claims are unaffected; `previewClaim` shows "not ready"; claims can be
batched or split.

### 5.5 Ballot classification on the staking side has a budget and stop points, and some operations revert until classification catches up; the worst-case classification cost is not bounded

**Behavior.** The staking side classifies expired voting tickets in batches, with a per-transaction budget; when
the budget runs out it stops at a stop point. While stopped, staking, unstaking and increased commits revert with
`ClassifyFirst` and a separate classification transaction is needed first; dividend claims pay only up to the stop
point. Classification is permissionless. Within one period key, each classified ticket rescans the unexpired
tickets of that key without consuming budget, so the worst case within a key is on the order of "expired ×
unexpired". The number of tickets under a key is unbounded (one per market whose result falls in that period).
The `LensStake` pending count pages over keys but walks all tickets within a key. The worst case of 1,000 unexpired
tickets in one key has no stated bound and has not been measured.

**Rationale.** Otherwise the contract would need stake history, or would have to pay in advance amounts that might
later need to be returned; stopping guarantees that classification only adds and never overpays. Nothing is lost,
only delayed. The entry is permissionless, but the design does not depend on others paying. Front ends can read the
exact count from `LensStake` for free.

**Impact.** Stakers with many votes and a backlog of tickets may need a separate classification transaction before
staking, unstaking or increasing a commit (the commit window is 24 hours), and dividend claims are delayed while
stopped. Classification can be split across transactions; previews do not revert with `ClassifyFirst` but report the
stop point; there is a pending-count view.

### 5.6 Catch-up of the global staking ledger: boundary advancement and the release-schedule cursor

**Behavior.** Every staking-side write (stake, unstake, claim, classify, increased commit) processes all pending
period boundaries in the same transaction. Boundaries are marked only by votes; each step reads
`SovereignVoting`'s per-period totals and writes the global ledger. When boundaries exist, anyone can advance them
in pieces with the permissionless `advance(n)`, which also moves the release-schedule cursor to that boundary. The
stretch after the last boundary (or the whole time when there are no boundaries because nobody voted) cannot be
split: the next staking-side transaction must scan every period in it that has an injection or re-injection entry,
at least one cold storage read (about 2,100 gas) per entry, for each of the two assets. The scan therefore grows
linearly with the number of periods with entries since the last staking-side transaction. Boundary catch-up is at
most 33 boundaries, estimated on paper at a few million gas, not measured. Withdrawing and reducing commits do not
go through this synchronization. If the scan exceeds the transaction gas limit, the staking side stops permanently;
see MT-02.

**Rationale.** Each non-empty boundary must write the accumulator at least once and re-inject in time order;
postponing would make results depend on processing progress. 33 = 30 days + 48 hours of governance + 1. Advancing in
pieces and in one step gives identical results to the smallest unit. Other people's numbers of users, cases and
injections do not change anyone's gas (multiple injections in one period merge into one entry).

**Impact.** After a long time with no staking-side activity, the first staking-side transaction (including a
`SovereignVoting` commit) pays the catch-up gas. Boundaries can be advanced with `advance(n)`; anyone can call the
classification entry; in normal use every increased commit synchronizes once.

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
  the same chain state. Two differences in form: where `claim` reverts the whole batch for an item whose
  finalization is incomplete, the preview returns "not ready" with the blocking reason; the preview also reports
  reasons the USDC route is blocked.
- `StakeFund`'s two snapshot functions run the same settlement code as a real transaction and then always revert
  with a payload; they can only be read with `eth_call`. `LensStake`'s four previews are not `view`: they `CALL` to
  obtain the payload and decode it; two of them first call the classification entry, which writes, and the
  allowance preview also calls `StakeVote.quotaOf` (not `view`, any caller, and it writes a cache after the next
  minter takes effect). Under `eth_call` none of this persists; sent as a transaction, it writes the global staking
  sync (boundary catch-up, cursor, global ledger), the user's personal settlement, ticket classification, possible
  re-injection and the allowance cap cache, exactly as anyone calling those permissionless entries directly would.
  `StakeFund`'s combined `IStaking` views and four legacy previews always revert with "moved to lens".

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
should keep `amount` below 2^124 before calling the quote. Reported by Kiluwan through the bug bounty programme in
December 2026.

**The same addition in three write paths.** Outside the views, three functions also add before they compare and
revert with an arithmetic panic (`0x11`) instead of their documented error when given a value no caller can
legitimately use: `Token.revokePendingMinter(index)` with
`index = type(uint256).max` (instead of `NotLastEntry`; owner only); `SovereignVoting.commit` with an amount near
2^96 while the voter has other commits (instead of `VoteQuotaExceeded`); and `StakeFund.stake` with an amount near
2^96 by an account that already has stake (instead of the token's transfer error). All three revert either way and
change no state.

**`finalizedReady` and bond fields for a nonexistent market or key.** `MarketsSplit.claimInputs` and `settleInputs`,
and `LensMarkets.market` and `weights`, compute `finalizedReady` as `finalizedCount == usedCount`, which is true
(0 = 0) for a market id that was never created; `LensMarkets.market` also returns the stable asset address for such
an id. For claim kind `BOND`, `claimInputs` returns `userBondTotal`, `creatorBondBound` and `creatorBondOption`
whatever the key. These fields are therefore not all zero for a nonexistent market or an out-of-range key, although
the interface comments say such reads return 0. `Settlement` checks through `Outcome` that the market exists before
it uses these inputs, so no claim is affected; front ends should check that `brief(mid).creator` is non-zero first.

**Rationale.** Lens views are specified not to revert for any input or switch state when given enough gas. A price
read with too little gas reverts because a failure caused by the caller's gas is not "unavailable".

**Impact.** Front ends and integrators. Views are paged, use saturating subtraction where needed, and return 0 for
out-of-range input instead of reverting.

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
are active at once, for a multiplier of at most 2,971.

**Rationale.** Widths follow supply or economic cost. The limit of 30 boost keys is the limit of whole-day buckets,
not of correct votes, from which the multiplier bound 1 + 99 × 30 follows.

**Impact.** Promoter registration could in an extreme case be exhausted (2^32 registration transactions); other
counters are unreachable within supply.

### 5.13 The period origin `U0` is checked only against an upper bound; a future value makes the staking side and the vote revert

**Behavior.** `U0` is a constructor parameter of `SovereignVoting`, `StakeLedger`, `StakeFund` and `StakeVote`, and
must be equal in all four. The constructors of `StakeLedger`, `StakeFund` (through `StakingBase`) and `StakeVote`
check only an upper bound (at most 2^40 − 1 + 168 hours); `SovereignVoting` checks nothing. The release schedule
computes "now − U0" with checked subtraction, which reverts while `U0` is in the future: staking, unstaking,
dividend claims, classification and increased commits all revert, and so do commits in Community Sovereign Voting
(injections, withdrawals and reduced commits are unaffected). The deployment check confirms that the four values
are equal, not that `U0` is not later than deployment. `U0` must also be a multiple of 12 on mainnet (MT-03),
which neither the contracts nor the deployment check verify.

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
option, promoter id). Exits and claims require the caller to supply (option, promoter id); the list must be
assembled from buy-in events (`BoughtIn`, which carries the promoter address; unregistered promoters and the buyer
as its own promoter are recorded as the zero address, i.e. id 0; a creator acting as promoter is recorded with its
address) and exit events (which carry the id).

**Rationale.** Maintaining the list would cost about 22,000 gas per new key; lists come from events and amounts from
state. Without an indexer, users can still fill in what they bought from their own records.

**Impact.** Users who rely on a front end or indexer. A missed key stays claimable forever: events are complete,
amounts can be read per key from state, and claims have no deadline.

### 5.16 Early Rewards booking and rounding: rounded down per claim, only the part below the line counts, truncated at the 5 billion cap

**Behavior.**

- Booking has two steps. At settlement `allocate` books to the market floor(traders', creator's and promoters'
  minting × eligible part ÷ this minting × 6.25), computed as one multiply-divide rounded down and then a division
  by 100 rounded down; beyond a cumulative 5 billion it is truncated to the remainder without reverting. At claim
  time `payClaims` books each $UNRIG debit item as floor(debit × the market's Early Rewards ÷ the market's $UNRIG
  credited) to the claimant (`earlyTotal` in the receipt), without minting.
- Consecutive items of the same role in the same market are merged before rounding. Interleaving markets A, B, A in
  one batch, or claiming over several transactions, changes the number of roundings; the total can only be lower,
  by less than one smallest unit per debit item. Previews use the same merge rule, so `earlyTotal` matches.
- Rounding remainders, and Early Rewards matching $UNRIG that nobody claims, stay in `EarlyRewards` as booked to the
  minter but not credited to anyone; they have no exit and count against the 5 billion cap. Credits never exceed
  the minter's holding, so truncation events do not occur normally.
- Unlocking: 1/12 every full 30 days, rounded down, all after 12 periods; claims after the phase ends unlock at once
  in proportion to the periods already passed. Anyone can claim for others, minting only to them, under a separate
  5 billion minting cap.
- The market crossing the 1 billion line counts only the part below it (4.10); later markets get 0.

**Rationale.** WP Ch.6: 6.25 Early Rewards per 1 minted, unlocked in 12 equal monthly parts. Booking first and
minting at unlock keeps supply and circulation limited to unlocked tokens and keeps lock logic simple. Rounding only
toward paying less, as everywhere else (5.2).

**Impact.** Traders, creators and promoters receive a few smallest units less Early Rewards per claim item; those
who claim after the phase ends receive the unlocked fraction at that time. `EarlyRewards.accountOf` returns
credited, unlocked, claimed and claimable amounts; `previewClaim` gives the `earlyTotal` each claim will book.

## 6. Non-Upgradeability and Version Migration

### 6.1 No upgrades, no pause, no emergency settlement, no fund rescue

**Behavior.** The source has no proxy, `delegatecall`, `selfdestruct` or initializer, and no pause, emergency
settlement or principal exit. The three owner entry points are listed in section 1; the Ecosystem Fund
operator (1.14) acts only on the fund's own assets. Stopping new markets blocks only market creation. If a
defect is found, the team can only stop new markets and deploy a new version; in the deployed version buy-ins,
exits, truth discovery, settlement and staking keep running on the original code until its last market ends. A UMA
lock is written once, local results lock on time, and later results are only recorded; each market settles once,
and a locked result cannot be corrected. Funds sent to the core contracts by mistake and rounding remainders cannot
be recovered (5.2). There is no admin entry between `EarlyRewards` and `Token`.

**Rationale.** WP Ch.9: all funds are held by non-upgradeable contracts whose logic is fixed at deployment; nobody,
including the team, can withdraw or move user funds; only stopping new markets and registering minting rights are
kept, for version migration. WP Ch.1: rules are written in code that cannot be tampered with, and nobody can open a
back door for anyone. A pause, emergency settlement, a replaceable UMA adapter and replaceable treasury and team
addresses were permanently ruled out as product decisions.

**Impact.** Traders, bond holders and stakers in existing markets: a defect remains until the version's last
market ends; once a wrong result locks, the side it favors gains and the other loses; funds sent by mistake stay in
the contracts. Non-upgradeability removes the path of moving funds with an admin key. Exits are bounded: any
position can exit before the market ends (paying the penalty); every market reaches finality by hour 168 after
expiry, with full refunds if all three paths fail; settlement is permissionless; entitlements remain claimable
forever (WP Ch.2); unstaking is limited only by votes in use, locks and pending classification. Stopping new
markets prevents new exposure, and users can migrate to a new version.

### 6.2 Version migration: a new version's code is not bound by the old one; versions share the minting allowance; old minting rights cannot be revoked

**Behavior.** The whitepaper's non-upgradeability refers to each deployed contract. The protocol evolves through the
token owner registering new minters; a new version's fees, distribution and minting ratios are set by its own
code, and the token only accounts reservations and minting. The 42.5 billion market-minting allowance is shared
across versions, first come first served; a new version's reservations compete with new buy-ins in old versions.
Early Rewards (5 billion) and the Ecosystem Fund (2.5 billion) are outside this allowance, but Early Rewards
accounting is open to every effective minter (1.17), and the early phase ends on all versions' combined market
minting. Old versions' minting rights are permanent, and stopping new markets does not stop reservations for
buy-ins in existing markets; a defective minting path in one version can only run out with its existing markets
and cannot be cut off. Each old market's reservation is released only when someone settles it (or a claim settles
it). Each minter can release only its own reservations. Nothing guarantees that each version has its own `Admin`.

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
1.6. If UMA fails, markets still resolve by hour 168 without sending money to the wrong place; if the PSM
charges fees or halts, the USDC route closes and DAI keeps working. No duration limit is imposed because market
creation is open to everyone (WP Ch.3) and the whitepaper sets none.

**Impact.** Traders and bond holders in long-dated old markets: if UMA fails only local reporting and the vote
remain; if an ETH market's price sources fail buy-ins reserve nothing; if the USDC route closes only DAI works;
the treasury and team receive nothing if their multisigs fail. Every market reaches finality by hour 168
(including Void and full refunds on governance failure); the DAI route always works; stopping new markets in an
old version prevents new long-dated markets.

### 6.4 After a new minter takes effect, voting allowances in the old version's markets are capped

**Behavior.** Besides the whitepaper's "stake 3 days before the commit" (WP Ch.5), voting eligibility has another
cap: once the address at the next position of the token's minter registry (`MINTER_INDEX + 1`) takes effect, this
version's allowance is also limited to the balance before max(effective time, market opening time), and the cap is
cached permanently. Hence:

- in markets opened before the effective time, stake added to the old pool after it can never vote, regardless of
  where the tokens came from (even long-held tokens);
- in old-version markets opened after the effective time, the cap is the opening time, and stake added to the old
  pool before opening (including newly minted tokens) can vote once it meets the 3-day lookback.

Any address taking effect at that position triggers this, including a placeholder or a wrong address, and it
cannot be undone; the token does not check what is registered (1.1). `MINTER_INDEX` is a deployment parameter
that must equal the version's actual position in the registry (0 for the first version). A second version must
read the registry length as its `MINTER_INDEX` before deployment, so its registration must be exactly the next
entry after that reading, or the positions shift; this is not checked by the contracts and must be verified at
deployment.

**Rationale.** Tokens minted by a new version must not decide votes in old markets, whose traders cannot exit after
the market ends; tokens are fungible, so there is no other way to exclude them. The time point is strictly earlier:
stake one second before the effective time counts, stake at that second does not. Falling back to the opening time
avoids permanently frozen votes in markets created after switching back to an old version.

**Impact.** Old-version stakers (stake added after the effective time cannot vote in older markets); traders in
those markets, whose voter set is frozen at the effective time. A wrong `MINTER_INDEX` attaches the cap to the
wrong registry entry. Mitigated by the 168-hour delay and revocation of the last pending entry;
`LensCore.versionStatus` reports the next version's effective time.

### 6.5 Each version has its own staking pool; stake and incentives behind old versions' votes shrink over time

**Behavior.** Each version has its own `SovereignVoting` and staking pool, so the token's voting power is split
across pools. The 40% fee share goes only to the version's own pool. In old markets opened before the next minter
takes effect, effective allowance comes only from balances already in the old pool at that time and can only fall
as stakers leave. As old markets dwindle, the old pool's dividends shrink, and so does the weight of the 100x boost
and of locks and zero dividends for wrong votes. Large stakers remaining in an old pool gain weight in old markets
that reach the vote; zero votes or a tie is governance failure. A new version's pool starts from zero; staking has
no version gate, so the new pool can accept stake during the 168-hour pending period. The Ecosystem Fund stakes and
votes only on the version it was constructed with; to take part in a new version its operator must withdraw and
stake separately.

**Rationale.** After a migration each version has its own pool; stakers unstake and restake themselves; the old
pool keeps receiving the old version's dividends and decides old markets; versions do not share pools, so new code
cannot touch those who did not move. When an old market gets zero votes or a tie, it ends in governance failure and
refunds principal (WP Ch.5).

**Impact.** Traders and bond holders in old markets that reach the vote: a few large old-pool stakers may decide,
or the market ends in governance failure with full refunds. Passive stakers who do not migrate see dividends shrink
with old markets. Early votes in a new version have a thin pool. Mitigated by local reporting and UMA before the
vote, the 3-day lookback and the 10% cap, commit-reveal, the Void option and full refunds on governance failure.

### 6.6 Old and new versions can both be open for market creation; stopping is manual and reversible, and has to be ordered against the new version's effective time

**Behavior.** Market creation checks two gates separately: whether this version's `Admin` has stopped new markets,
and whether this version's markets contract is effective in the token. A new version's `Admin` starts stopped and
opens only when its owner multisig opens it, and markets cannot be created before the 168-hour registration delay
ends; stopping the old version is a separate transaction that can be reversed at any time, with no timelock. There
is no on-chain order for migration steps: doing them in reverse (stopping the old version before the new one is
effective and open) leaves a period of at least 168 hours in which no version can create markets; in the normal
order both versions are open for a while, and migration is not a one-way commitment. The first version's genesis
minter is effective when the token is deployed. The 168 hours are the only notice period, and stake locked for
wrong votes (30 to 31 days) or in use by ongoing votes cannot be unstaked within it.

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
Ecosystem Fund, versions do not call each other. A promoter id is the promoter's address, registered once per
version; with sequential ids, a new version would attribute old links to someone else. An unregistered address is
booked as no promoter, so a buy-in never fails because of an invalid promoter id.

**Impact.** Traders (one more approval, separate claims per version); promoters (no attribution before registering
in the new version); stakers (manual migration). Old versions' entitlements remain claimable forever (WP Ch.2);
promoter registration is one free transaction.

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
(nonces 13 to 15, legacy artifacts) are checked the same way; `LensCore`'s manifest must return the other 17
addresses by name, and they must equal the precomputed addresses.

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
4). A new version must be registered by the token owner and becomes effective after 168 hours; before that
`createMarket` reverts `VersionNotEffective`. The behavior of both versions after that, `StakeVote`'s cap on voting
allowances (6.4) and the next version's effective time reported by `LensCore` have been exercised only with
single-version deployments and local fixtures, not with a real second version. Every connection in the release is
an `immutable`, so a migration replaces the whole set, not only the markets contract. After a second version is
registered, the deployment check "`minterAt(MINTER_INDEX)` equals this version's markets contract" still applies
to each version; the first version's check "registry length equals `MINTER_INDEX + 1`" no longer holds once a
second version exists.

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

### 7.7 Compare runtime code and read back every `immutable`; "has code" is not enough

**Behavior.** Besides the code comparison of 7.1, every `immutable` and constant is read back through its
getter, including:

- `Token`: `owner()`, `ecosystemFund()`, `earlyRewards()`, `genesisMinter()`, `HARD_CAP()` and the three other
  allowance constants, `REG_DELAY()`;
- `EarlyRewards`: `TOKEN()`, `CAP()`, `STAGE_MINT()`, `MULTIPLIER_NUM()` / `MULTIPLIER_DEN()`, `UNLOCK_MONTHS()`,
  `MONTH()`, with `allocated()`, `credited()`, `claimedTotal()` and `stageEndAt()` all 0;
- `EcosystemFund`: `TOKEN()`, `OPERATOR()`, `STAKING()` (the personal staking ledger), `VOTING()` (Community
  Sovereign Voting), `START()`, `TOTAL()`, `MONTHLY()`, `MONTHS()`, with `released()` 100 million and `withdrawn()`
  and `staked()` 0;
- `MarketsSplit`: `CREATE_FEE()`, `BOND()`, `NATIVE_WRAP()` (the literal `true`, 3.14) and every neighbor
  address.

Checking only that an address has code does not stop someone from placing their own contract at a precomputed
address.

**Rationale.** Constructor parameters and precomputed addresses rest on convention with no on-chain check; the only
safeguard is comparing every address and every `immutable` off-chain after deployment.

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

**Behavior.** WP Ch.5 states only "stake 3 days earlier, minus locked amounts, at most 10% per market". The code adds
two limits: (1) the allowance cannot exceed the current stake minus locked amounts, so stake that existed 3 days
earlier but has since been unstaked cannot vote; (2) after the token registers a next minter and its effective time
has passed, the historical balance is also capped by the balance before that effective time or the market's
opening time, whichever is later (6.4). The second applies only after a next minter has been registered; by
default after deployment there is none.

**Rationale.** (1) prevents voting with an old balance after unstaking; (2) keeps a new version's tokens out of old
markets' votes.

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
When an exit is split into several steps, the total can differ from a single exit by a few units of
"opposing principal / 1e18" in either direction; the difference is below 2.1034 × opposing principal / 1e18 + 1 wei,
and a step that hits the cap is independent of the added margin. With opposing principal above 0, exiting 1 wei
costs at least 1 wei and nets 0. WP Ch.1's statement that one exit, ten exits or ten addresses pay the same total
holds only approximately in integer arithmetic. With zero opposing principal there is no penalty (2.12).

**Rationale.** Rounding down would make splitting strictly cheaper and the statement false outright; rounding up
keeps every step at or above the exact value, preserving the statement that net proceeds are below input. The
margin of 2 covers `lnWad`'s largest under-report, which is bounded by 1.0517 smallest units for all inputs
(3.12). Even a larger margin could not make splitting never cheaper in absolute terms; the residual is about
opposing principal × 2.1e-18, far below the gas of an extra transaction.

**Impact.** Exiters pay at most a few units of "opposing principal / 1e18" more per step, and split and single
exits differ within the bound above. Each step is at or above the exact value; the cap prevents reverts; exits take
an optional minimum net payout.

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
protocol option (WP Ch.4, Ch.8), so it can be used to challenge the creator's report. The statement that "after hour
12, anyone else may report Void" governs backup reports, not challenges. The code follows this: `Outcome.challenge`
has no first-12-hours restriction for anyone other than the creator and blocks only the creator from backing Void.

**Rationale.** The whitepaper's text: challenges are available as soon as a report exists, and the only condition is
an option different from the published result; Void is the system-level final option outside all preset options.

**Impact.** A creator who reports in the first 12 hours may be challenged with Void; the challenger must post a 100
bond. The creator cannot back Void; challenges close at E+108h.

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
each item says why and what mitigates it. They are not eligible for the bug bounty.
The full report is in [`audits/measure-twice-2026-12.md`](../audits/measure-twice-2026-12.md).

### MT-02 The global staking ledger stops permanently if no staking-side transaction is sent for about six years

**Severity.** Low (impact critical, likelihood very low).

**Behavior.** Every staking-side transaction (stake, unstake, claim, classification, and commits in Community
Sovereign Voting) first brings the global staking ledger up to date. The last part of that work walks one release
record per day for every day since the previous staking-side transaction, and it cannot be split across
transactions: the permissionless `advance` moves this cursor only up to the last flagged period boundary, and the
stretch after it is left to the next staking-side transaction (5.6). The daily records do not need real dividends:
`inject` is permissionless, and a 1-wei injection per asset per day creates one. They cannot be created faster than
one per day.

**Size.** About 7,500 gas per idle day under current gas rules. The 2^24 per-transaction gas limit is exceeded
after about 2,200 consecutive days (about six years) in which nobody sends any staking-side transaction. Before
that, the only cost is that the next staking-side transaction pays for the catch-up (about 2.7 million gas after
one idle year).

**Impact.** Exceeding the limit is permanent: from then on every transaction that synchronizes the ledger reverts,
and staked principal, dividends and vote commits are frozen for good. No one can push the ledger forward afterwards.

**Why v1.0.0 keeps it.** The condition requires about six years with no staking-side transaction from anyone,
anywhere in the version, and any single transaction before that point resets the cost. An attacker can neither
accelerate the records (at most one per day) nor block the resetting transaction.

**Mitigation.** Any staking-side transaction by anyone resets the cost, for example `classifyBallots(anyAddress, 0)`,
which needs no permission and cannot be blocked. The limit is avoided as long as someone sends such a transaction
from time to time; anyone can do it.

**Location.** `src/base/StakingGlobal.sol`, the tail of the global synchronization (`_accTo`, `_rel`), reached from
`StakingPersonal` through `StakeLedger.sync`.

### MT-03 Dust over-credit when a slow-path account is settled in the exact second a boost window ends

**Severity.** Low.

**Behavior.** If an account on the slow settlement path (boost + locked amount > stake) is settled in the exact
second one of its boost windows ends, the accumulator step that immediately follows the removal of the boost weight
is credited to it at the boosted weight. The fast path uses the boundary snapshot and is not affected. Settlement
can be triggered by anyone through the permissionless `classifyBallots`.

**Size.** Dust. For one boundary and one asset, all accounts together are over-credited by less than 99 × (whole
tokens in the global weight before the removal + 1) wei; with the entire 50 billion supply staked and boosted that
is about 5e14 wei per day per asset. Observed values are 7e6 to 6e8 wei.

**Impact.** The sum of amounts owed can exceed the amount credited to the ledger by this dust. It becomes visible
only if the ledger is drained completely: the last claim then reverts with `RewardExceedsCredited` (both assets are
paid together, so one short asset blocks the claim) until the difference is topped up through the permissionless
`inject`. No way to profit from it was found.

**Why v1.0.0 keeps it.** On Ethereum mainnet the condition can be made impossible by a deployment parameter, without
changing the audited code.

**Mitigation.** Period boundaries are `U0 + k × 86400`. Ethereum mainnet block timestamps are all ≡ 11 (mod 12).
The deployed `U0` must be a multiple of 12, so that no block timestamp can equal a boundary. This stays true if the
slot time is shortened to 6, 4, 3 or 2 seconds; it does not hold with 1-second slots, and it applies only to
Ethereum mainnet. Neither the contracts nor the deployment check verify `U0 % 12`; the deployment parameters must
(7.11).

**Location.** `src/base/StakingPersonal.sol`, `_slow` (the `y == nowTs` branch when `y` is also a window end).

**Related case: the second a lock window starts.** The same kind of dust arises one boundary earlier, on both
settlement paths. A wrong or unrevealed vote earns no dividends on the voted amount for 30 periods, starting at a
period boundary. If a block's timestamp equals that exact second and, within it, a stake reduction lowers the
global weight before such an account is settled, the accumulator increase of that second is still credited to the
voted amount, and the same amount is injected again when the window ends. The sum owed then exceeds the amount
credited by at most (whole tokens in the global weight) wei, with the same effect as above: the last claim reverts
with `RewardExceedsCredited` until the difference is topped up through `inject`. One second later the books match.
The condition and the mitigation are the same: a block timestamp equal to a period boundary, which is impossible
on Ethereum mainnet while `U0` is a multiple of 12. The deployed `U0` is 0.

### MT-04 `entitlementOf`, `claimBreakdown` and `referralItems` under-report; use `previewClaim`

**Severity.** Low (read-only).

**Behavior.** These read-only functions do not return everything a user can claim.

- `Settlement.entitlementOf` and `LensMarkets.claimBreakdown` read only the position bought without a promoter.
  Positions bought through a promoter are stored under separate keys and are left out: a user whose only position
  was bought through a promoter is shown zero; a user with both kinds is shown only the direct part.
- In a market that has promoters, the creator fee (in `entitlementOf`) and the promoter fee (in `referralItems`) are
  shown as zero until every option has been finalized.

Refund outcomes (Void, governance failure) are not affected.

**Impact.** Display only. `claim` and `previewClaim` do not use these functions and pay and preview the correct
amounts.

**Why v1.0.0 keeps it.** No funds are affected, and `previewClaim` already gives the exact amounts.

**Mitigation.** Front ends and indexers show claimable amounts from `previewClaim`, passing the promoter id recorded
in the buy-in event (5.15), and do not rely on the three functions above.

**Location.** `src/Settlement.sol` (`entitlementOf`, `referralItems`); `src/split/LensMarkets.sol`
(`claimBreakdown`, `referralItems`).

### MT-05 Two display deviations in `LensStake`

**Severity.** Low (read-only).

**Behavior.**

- Window width. `LensStake` scans the last 34 keys of a staker's key list (`M + 2` plus two days), while
  `StakeVote`, which enforces the allowance, scans 35 (5.10). For an extreme account the lens can miss one key
  that is still locked, so its display of locked and occupied amounts can be too low.
- `used` in `previewQuota`. The lens takes `used` from its own lock split, which subtracts a correctly voted amount
  only after that key is ready; `StakeVote._quota` subtracts it unconditionally. When a key is not yet ready and the
  account has correct votes, the displayed `used` is too high.

A related display detail, not an audit finding: for an account with no ballot in a market, `ballotState` returns
zero `amount` and `state` together with the window times derived from period 0 (non-zero `boostStart`, `boostEnd`
and `lockEnd`). The zero amount identifies the empty case.

**Impact.** Display only. The real allowance, the `q` field of `previewQuota`, is read from `StakeVote` and is not
affected; no funds and no voting decisions depend on these fields.

**Why v1.0.0 keeps it.** The deviations are confined to display fields of a lens contract.

**Mitigation.** Front ends treat the actual call results (and `q`) as authoritative.

**Location.** `src/split/LensStake.sol`, `_lockSplit` and `previewQuota`.

### O-1 The boost acts on stake minus mis-voted amount, and the clipped part is recycled at a time the account chooses

**Behavior.** A correct vote adds 99 extra shares on min(correct amount, stake), but only on the part of the stake
not covered by amounts voted incorrectly in open windows: the boost acts on (stake − mis-voted amount). When an
account's stake is too low for its boost, the dividends accrued by the excess boost are not paid to it; they are
held on the account and later recycled into the staking pool, to be released again over 30 days from the next
period boundary. The whitepaper does not describe this.

Recycling happens when the account itself stakes, unstakes or raises a vote commit, or, once all of its windows
have ended, when anyone settles it. While a window is open nobody else can trigger it, so the account chooses the
time; staking 1 wei is enough.

**Impact.** Amounts recycled while boost windows are open are distributed at boosted weights, so more of them goes to
accounts holding a boost at that time (possibly another account of the same person) and less to stakers without a
boost, compared with recycling after the windows end. In one constructed example a staker without a boost received
about 16% less than if the clipped account had not triggered the recycling.

**Rationale.** A boost cannot reward more stake than the account has; clipped dividends go back to all stakers
rather than to the account. Amounts are bounded: nothing is created or lost and no principal is touched, and the
shift is limited to the clipped account's own excess boost. Unstaking and then triggering never yields more than
not unstaking at all, alone or together with a second account, and a staker without a boost never receives less
than if the clipped account had not unstaked at all (randomized tests over 401 scenarios; this is reasoning and
testing, not a proof). After an account's windows end, any staker can trigger its recycling immediately.

**Location.** `src/base/StakingPersonal.sol`: `_applyCut`, `_escrowUp`, `_tailFlush`, `_poolAmt`.
