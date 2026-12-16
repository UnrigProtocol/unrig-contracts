# Introduction

Unrig is a prediction market protocol built on Ethereum. It enables counterparties to emerge naturally without any liquidity provision, and eliminates any room for profitable manipulation within its trading mechanism. The first removes the fundamental constraint that prediction markets have lived with since their inception, turning them from a product bounded by liquidity into general-purpose infrastructure for all of humanity's judgments about the future. The second proves that a continuously traded market can make manipulation unprofitable through its mathematical structure alone, without relying on ongoing intervention by external regulators.

Consider the simplest possible prediction market: those who predicted correctly take the funds of those who predicted incorrectly, in proportion to what they put in. In practice, such a model cannot work at all. Entering at different times carries very different levels of risk, and if everyone receives the same return no matter when they enter, everyone will wait to enter until the outcome is certain. No counterparties form, and no market can exist. Existing designs solve this with arbitrage driven by price movements, but that requires a market to keep generating enough capital inflow and trading activity — and so the limits of liquidity become the limits of where prediction markets can exist. Unrig does not take that route. It directly measures the real risk each participant bears and makes returns precisely commensurate with risk. Even if a market has only a handful of participants from start to finish and its price barely moves, it still works normally. As a result, on any topic and at any time, a prediction market exists as soon as someone is willing to act.

Manipulation has existed for as long as financial markets have, because every form of it shares the same driver: the manipulator can profit from it. Existing anti-manipulation efforts focus on detecting and blocking specific techniques, but they run into a fundamental dilemma: from the outside, manipulation and normal trading look the same. A large buy followed immediately by a sale could be a pump-and-dump, or simply a change of mind. The outward behavior is identical; only the motive differs, and no system can observe motive. As long as manipulation can be profitable, it will continue, however advanced anti-manipulation tools become. Unrig does not try to block specific techniques. Instead, its mathematical structure removes the possibility of profit itself: each participant's return is calculated strictly by formula from the real risk they bear, manipulators cannot create any return for themselves beyond what the formula gives them, and the cost of carrying out manipulation is strictly positive. A manipulator can still take any action, but no action will make them a profit. This is not because manipulation is blocked, but because no one has any reason to do it.

After a market expires, who won and who lost must be determined accurately. This is the premise everything rests on: if it fails, everything collapses. Once the liquidity constraint is removed and the number of markets is no longer capped, outcome determination has to keep up with that scale. Unrig has redesigned outcome determination from the ground up as well — built for an unlimited number of markets, and more reliable than any existing approach.

This paper sets out in full the mathematical structure and logic of risk pricing, proves rigorously that manipulators cannot profit, and describes in detail the settlement process, the market creation rules, the outcome determination system, the Community Sovereign Voting mechanism, the economics of the \$UNRIG token, the referral distribution network, the ethical boundaries of markets, and contract security and permissions.

# Chapter 1: Counterparty Formation

For counterparties to form, someone has to be willing to enter first.

People will act first if the risk of acting first earns a commensurate return. But for that return to reach those who acted first, two further conditions must hold: late capital cannot touch the returns of those who acted first, and losers cannot take winners' money.

Unrig has designed two mechanisms for this: the risk duration integral (T_acc), and continuous integral pricing for early exits. Both rely on the same number: the option's market probability p, the share of all capital in the market backing that option. The share backing the other side, 1 − p, is the probability that you lose your principal at this moment — the risk you bear. T_acc adds up that risk second by second, and returns are distributed according to the total: every second of risk borne by those who acted first is already recorded, and even if the outcome is already determined before the market expires, late capital cannot touch it. Exits settle at p: for each unit of principal you exit, you take back only p, and the lower the probability, the heavier the penalty. Losers cannot take winners' money.

The rest of this chapter sets out the two mechanisms and shows why manipulators cannot profit within this structure.

## 1.1 Risk Duration Integral (T_acc)

Each option maintains a variable, T_acc, which grows at the following rate:

```text
T_acc increment per second = (1 − p) ÷ W
```

W is the total principal of all current positions on the option, M is the total current principal across all options in the market, and p = W ÷ M is the option's market probability. 1 − p is the share of capital backing the other side, where the other side means every other option.

Every second, a position accumulates allocation weight equal to the risk it bears. The numerator, 1 − p, is the risk, and it is also the weight its side issues each second. The denominator, W, determines how that weight is divided: the weight issued in a given second is shared among all positions on that side in proportion to principal, so the more principal there is to share it, the less each unit of principal receives.

When you enter, the current value of T_acc is recorded as your entry snapshot. When the market expires, the system locks the final value of T_acc for each option. The final value minus your entry snapshot is the risk duration integral you have accumulated. Your allocation weight is:

```text
Allocation Weight = Principal × Risk Duration Integral
```

Consider the case where the outcome is already determined before the market expires but trading is still open. Capital that rushes into the winning option at this point is backing a known outcome. Even so, it cannot touch the weight that those who acted first have already accumulated. The weight for every past second is already recorded; new capital can only accumulate from the moment it arrives, and no amount of money can buy seconds that have already passed. Beyond that, the inflow itself pushes the weight issued in each second after its arrival toward zero: it drives its own side's p toward 1, so 1 − p approaches zero, and it adds to W, so more principal now shares that weight. However large the inflow, the share it can obtain as a whole is capped, and that share shrinks toward zero as the inflow keeps growing.

Allocation weight can only be determined when the market expires. Your entry snapshot is locked when you buy in, but how fast T_acc grows while you hold depends on every participant entering and exiting, on your side and on the other side.

## 1.2 Early Exit and Penalty Pricing

Before the market expires, any position can be exited early at any time. For each unit of principal exited, you take back p and leave 1 − p behind. By the market's judgment at that moment, the unit stays with you with probability p and goes to the other side with probability 1 − p; an exit settles only the part that is yours. The 1 − p left behind is the penalty, and it goes to all winners.

Unrig applies continuous integral pricing to exit penalties: the exit amount is treated as infinitely many infinitesimal elements, each priced at its own instantaneous probability. Every portion exited lowers the option's probability, so exiting the rest costs more.

Let the exit amount be h; before the exit, let the option's principal be W, the market's total principal be M, and the other side's principal B = M − W. The instantaneous probability after s has been exited is:

```text
p(s) = (W − s) ÷ (M − s)
```

The net proceeds from each infinitesimal element ds are p(s) · ds. Integrating from 0 to h:

```text
Net Proceeds = h − B · ln(M ÷ (M − h))
Total Penalty = B · ln(M ÷ (M − h))
```

Path independence. The total penalty does not depend on how an exit is split. Split h into two exits, one after the other: when the second begins, W and M have each been reduced by the amount of the first while B is unchanged, so its integration interval picks up exactly where the first left off, and the two together equal a single integral from 0 to h. Exit all at once, in ten installments, or from ten different addresses — the total penalty is the same.

Loser lock-in. As an option's probability approaches zero, the penalty rate approaches 100%.

## 1.3 Why Manipulators Cannot Profit

The risk pricing mechanism and the exit penalty mechanism together ensure that the return on every unit of capital is determined strictly by the risk it bears, and the cost of every exit is determined strictly by the state of the market. Both take only objective variables as inputs; neither identifies participants nor judges intent.

In this system, every position held by every participant has only two possible endings: early exit, or holding to settlement. An early exit means paying a penalty, so the net proceeds are strictly less than what was put in — a certain loss. Holding to settlement means the return is determined entirely by whether the prediction was correct and how much risk was borne — that is honest participation. There is no third path. Take the most typical manipulation from traditional markets, as it would play out here: buying heavily while the probability is low, then pushing the probability up to draw in followers. The manipulator, too, must eventually leave through one of these two exits, and neither offers an excess return.

These rules do not depend on detecting manipulation, because manipulation and normal behavior cannot be told apart from the outside. Nor do they depend on oversight or enforcement by any central authority: every rule is written into immutable code on the blockchain and enforced automatically, equally and without exception for all participants, and no one can open a back door for anyone. Within this structure, manipulation is unprofitable. This is not because it is blocked, but because no one has any reason to do it.

# Chapter 2: Settlement

When the market expires and the outcome is known, settlement begins. Allocation weights accumulate in real time while the market is open and are locked the moment it expires; once the outcome is known, how much each person receives is fully determined.

Settlement follows a strict flow of funds: total up the fund pool, return all of the winning side's principal first, treat the remainder as the profit pool, take a 15% protocol fee from the profit pool, and finally distribute the remaining profit to the winning side by allocation weight. The stages run in a fixed order that cannot be reversed, and funds are never mixed between stages. The winning side's principal is fully set aside before any fee is taken — anyone who backed the correct outcome and held to settlement cannot lose money by participating.

The full amount a user puts in goes into the option's pool; no fee is deducted on entry. When the market expires, the principal still remaining in each option, plus the total penalties paid by all early exiters while the market was open, constitutes the total fund pool — all of the funds available for distribution.

```text
Total Fund Pool = sum of all options' current remaining principal + Penalty Pool
```

The first step of settlement is to return the winning side's principal. Each winner gets back the full current principal of their position in the winning option. Principal in the losing options is not returned; together with the penalty pool, it makes up the profit pool.

```text
Profit Pool = Total Fund Pool − all winning-side principal
Protocol Fee = Profit Pool × 15%
```

The protocol fee is split among three parties in fixed proportions: creator 40%, staking pool 40%, Protocol Treasury 20%. Where a market has promoters, the promoter receives 10% of the protocol fee and 2.5% of the \$UNRIG minted, in proportion to the promoter weight ratio defined in Chapter 7, and the creator's corresponding shares are reduced accordingly.

After the protocol fee is taken, the remaining profit is distributed among all holders of the winning option by allocation weight.

```text
Distributable Profit = Profit Pool − Protocol Fee
```

```text
Individual Profit Distribution = individual allocation weight ÷ total allocation weight of all winners × Distributable Profit
```

Allocation weight was fully defined in Chapter 1 as the product of principal and the risk duration integral. At settlement, this weight is used directly to distribute profit. Each winner's net payout is their principal repayment plus their profit distribution.

```text
Individual Net Payout = Principal Repayment + Profit Distribution
```

Each user can claim only once per market. Everything owed remains claimable indefinitely.

# Chapter 3: Market Creation

Anyone can create a market on Unrig; no permission is required. A creator pays 150 USDC to deploy a prediction market on-chain: a 50 USDC creation fee goes immediately to the Protocol Treasury and is non-refundable, and a 100 USDC creator bond is locked in the market as an economic guarantee that the result will be reported after the market expires. In return, the creator continuously receives 40% of the protocol fee and 10% of the \$UNRIG minted by that market. The creator's share of the protocol fee comes from the profit pool, and the profit pool consists of capital from the side that predicted incorrectly — the more the two sides disagree and the more fully counterparties form, the larger the profit pool and the higher the creator's return. This pushes creators toward topics where people genuinely disagree, rather than questions with obvious answers.

The protocol allows each market to have 2 to 254 options and supports denomination in USDC or ETH. The title and rules written by the creator are the sole authoritative text for the market — after the market expires, the result is determined solely by that text.

# Chapter 4: Outcome Determination

Prediction markets rest on one premise: after a market expires, the system can accurately determine who won and who lost. If that premise fails, the whole system collapses at its foundation. Outcome determination is what prediction markets live or die by.

Unrig has redesigned outcome determination for prediction markets from the ground up. After a market expires, the creator reports the result first — they wrote the market rules, so they know best how those rules apply. If the result is correct, no one has a reason to object, and the market settles quickly. If the creator lies, anyone can post a bond to challenge them, and if the challenge succeeds, the challengers split all the bonds of the side that was wrong. The vast majority of markets have their outcome determined at this tier. From hour 48, a completely independent external arbitration path — UMA's decentralized arbitration tribunal — runs in parallel with local reporting. Whichever path reaches finality first locks the result, and the other automatically lapses. If neither path produces a conclusion, all \$UNRIG stakers vote as the final judges. In the real world, the vast majority of people follow the rules not because everyone is honest by nature, but because courts exist and rule-breaking is sure to be corrected and punished. UMA external arbitration and Community Sovereign Voting play exactly the role of courts: simply by existing, they constrain the behavior of every participant at the first tier.

UMA is a decentralized arbitration protocol independent of Unrig. A proposer submits an assertion and locks a bond; if no one objects during the dispute period, the assertion takes effect automatically, and if someone does object, it escalates to a vote by UMA token holders. UMA has its own token, voter community and dispute resolution process, entirely separate from Unrig. Existing prediction markets generally have only one way of obtaining results, and the most common choice is UMA. UMA is an excellent arbitration protocol, but it is still a single external system, with its own token economics, its own voter base and its own swings in participation, and it can be manipulated or fail. When there is only one path, its failure is a systemic risk. Unrig brings in UMA as one of three independent paths rather than relying on it alone. Each path depends on a different group of participants and a different economic system, so the failure of any one of them does not bring outcome determination to a halt. And when no path can produce a conclusion, the system does not force a result: funds are refunded in full. Even if the outcome cannot be determined, principal is returned.

## Detailed Mechanism

All times below are measured from the moment the market expires. The three paths open one after another within 168 hours; the first to meet its finality condition locks the result irreversibly, and all later paths automatically lapse.

### 1. Local Reporting

Reporting and challenges determine the outcome through the bond pool.

#### Creator Exclusive Reporting Period (0 – 12 hours)

The market creator has the exclusive right to report. The creator's 100 USDC bond entered the bond pool when the market was created; whether or not the creator later reports, that bond stays locked in the bond pool and takes part in the final settlement.

Only the creator may submit a result during this period. As soon as the creator submits a result, a 12-hour verification window opens, and anyone can challenge immediately. If no one challenges within the 12-hour verification window, the creator's report automatically becomes the market's final result and triggers settlement.

#### Backup Reporting Period (12 – 108 hours)

If the creator has not submitted a result within the first 12 hours, the backup process begins. Anyone other than the creator may take part by posting a 100 USDC bond into the bond pool, which gives them the right to report a result and a corresponding share of the bond pool.

#### Rules for Triggering Settlement

Mutually exclusive challenges: every valid challenge must name an option different from the result currently on record. Posting another bond on the same answer is strictly prohibited, which prevents malicious timer resets and padding one answer with repeat bonds.

Settlement deadline (hour 108): hour 108 after the market expires is the last point at which a report or challenge can lead to settlement. Only reports or challenges submitted before it have the following effect:

They receive a 12-hour verification window. If the window runs out with no valid challenge, that result wins locally and triggers market settlement.

Every valid challenge submitted before the deadline resets the 12-hour verification window.

#### Closing Challenge Period (108 – 120 hours)

During this window, a 100 USDC bond can still be posted to challenge the current report, but new bonds no longer reset the verification timer or trigger market settlement directly.

Bonds posted in this period join the bond pool. If UMA or Community Sovereign Voting ultimately confirms the option they back, these participants share in the entire bond pool. Bond pool shares win or lose like any others: whatever the period in which they entered, everyone on the correct side receives earnings in proportion to their share.

#### Bond Pool Settlement Rules

Composition: Bond Pool = creator's initial bond + all later reporters' bonds + all challengers' bonds.

Winners split the pool: everyone who supported the final correct result, regardless of the period in which they entered, splits the entire bond pool according to their share of it.

```text
Individual payout = (individual bond shares ÷ total bond shares on the correct option) × total Bond Pool
```

Losers forfeit: everyone who supported an incorrect option forfeits their bond, which becomes the source of the winners' earnings.

If the creator did not submit a result, the winning side splits the creator's initial bond.

If results were submitted but all of them were incorrect, all bonds are transferred to the Protocol Treasury.

If no one submitted any result, the creator's initial bond is forfeited to the Protocol Treasury.

### 2. UMA External Arbitration (48 – 120 hours)

Beginning at hour 48 after the market expires, anyone may submit a UMA arbitration request asserting that a specific option is the market's final result. The requester need not have taken part in local reporting or hold any position. They must post an arbitration bond as required by the UMA protocol; it is returned if the assertion is upheld and forfeited if it is overturned. This bond never passes through any Unrig pool. Several people may submit separate requests for different options in the same market, but the same option may not be requested twice.

Once UMA confirms an assertion for an option, if it is still before hour 120 and no other path has locked the market, that option is recorded as the final result. UMA confirmations arriving after hour 120 are rejected outright — from then on, Community Sovereign Voting is the only path to finality. If several parallel requests assert different options, the first assertion to be confirmed locks the result, and every later confirmation is rejected.

### 3. Parallel Tracks and Mutual Exclusion

Local reporting can produce a settlement result until hour 120; UMA can produce one between hours 48 and 120. The two overlap from hour 48 to hour 120. If local reporting's 12-hour verification window runs out first with no challenge, the local result takes effect; if a UMA assertion is confirmed first, the UMA result immediately becomes final and local reporting stops. The first transaction to execute successfully marks the market as settled, irreversibly, and any later attempt to write a result fails automatically.

### 4. Community Sovereign Voting (120 – 168 hours)

After hour 120, local reporting and UMA can no longer accept new requests, and Community Sovereign Voting becomes the only way to obtain a result.

If local reporting or UMA has already locked a final result before this stage, Community Sovereign Voting does not begin.

All \$UNRIG stakers act as the final judges and decide by blind vote over a total of 48 hours. The full mechanism of Community Sovereign Voting — the blind voting process, voting eligibility, allowance limits, and rules for rewards and lock penalties — is set out in the next chapter.

### 5. Special Cases

Zero winners. The market has a valid result, but no one holds a position in the winning option (no one bought in, or everyone has exited). After the protocol fee is taken, the rest of the total fund pool goes to the Protocol Treasury. No \$UNRIG is minted, and the market's reserved quota is released.

Void. On top of all the preset options, the protocol adds Void as a mandatory, system-level outcome. It means "this market should not have a winner." The creator may not report Void at any stage of local reporting; from hour 12, anyone else may. Anyone may assert Void to UMA, and voters may also choose Void in Community Sovereign Voting. Once Void is confirmed as the final result, position holders are refunded their principal in full, penalties already paid by early exiters are refunded as well, no protocol fee is charged, and no \$UNRIG is minted. See Chapter 8 for details.

## Timeline Overview

After the market expires, the three-tier determination mechanism unfolds on the following timeline:

- 0 – 12 hours: Creator Exclusive Reporting Period. Once a result is submitted, a 12-hour verification window opens immediately, and anyone may challenge right away.
- 12 – 108 hours: Backup reporting and challenge period. Anyone may post a bond to report or challenge. Each valid challenge resets the 12-hour verification window.
- 48 – 120 hours: UMA arbitration window. Anyone may submit a UMA arbitration request, which runs in parallel with local reporting.
- 108 – 120 hours: Closing Challenge Period. A bond can still be posted to challenge the current report, but this no longer triggers settlement directly.
- 120 – 168 hours: Community Sovereign Voting. Local reporting and UMA can no longer accept new requests, and Community Sovereign Voting becomes the only path to finality. Hours 120 – 144 are the commit phase (24 hours), and hours 144 – 168 are the reveal phase (24 hours).
- Path mutual exclusion (48 – 120 hours): at any point, the first path to meet its finality condition locks the result irreversibly, and all later paths automatically lapse.

If no path has produced a final result by hour 168, the market settles as a governance failure: position holders are refunded their principal in full, penalties already paid by early exiters are refunded as well, local reporting participants other than the creator get their bonds back in full, the creator's bond is forfeited, no protocol fee is charged, and no \$UNRIG is minted.

# Chapter 5: Community Sovereign Voting

\$UNRIG holders can stake their tokens in the protocol's staking pool to earn protocol fee dividends: 40% of all protocol fees flow continuously into the staking pool. The healthier the protocol and the greater its volume, the more stakers earn.

When neither local reporting nor UMA external arbitration has produced a result, all stakers act as the final judges and vote on the final result. Their earnings are tied directly to the long-term health of the protocol, so their incentives naturally point toward the correct verdict.

## Blind Voting

If voters could see the vote count in real time, the rational strategy would no longer be to vote for the answer they believe is correct, but to follow the current majority — to avoid the penalty for being on the losing side, whether or not that answer is right. A few early votes would anchor the result, later voters would follow, and the vote would become a self-fulfilling prophecy rather than an independent judgment of fact.

Unrig uses a cryptographic commit-reveal scheme to split voting into two phases. During the commit phase (24 hours), voters encrypt their choices and submit them on-chain. No one can work out a vote from its encrypted form, and each vote can be revealed only by the person who cast it and cannot be copied. During the reveal phase (24 hours), voters submit their choices in plaintext for verification, and once the system confirms that each one matches its commitment, the vote is counted as valid. As more votes are revealed, the share of votes for each option gradually becomes visible.

When you cannot see how others have voted, the only strategy with positive expected value is to vote for the answer you truly believe is correct.

## Voting Eligibility and Allowance

Voters must have \$UNRIG staked in the staking pool. The voting allowance is capped at the voter's staked balance 3 days before the commit is submitted, so an attacker cannot buy up tokens just before a vote to sway the result. While a vote is in progress, the portion of the allowance committed to it is locked; the rest is unaffected. This cap, minus any portions still locked or under a lock penalty, is the voter's available allowance, and at most 10% of the available allowance can be committed to any single market.

## Rewards and Lock Penalties

Correct voters receive a 100x staking dividend weight for 30 days on the portion of their allowance committed to the vote: that portion earns 100 times the dividend share of ordinary staking. The boosts stack, and the multipliers add up: if the same portion votes correctly in two markets in turn, it receives two independent boosts, each with its own 30-day countdown; the first to expire falls away, and the other stays in effect until its own term ends.

For those who vote incorrectly, the portion of their allowance committed to the vote is placed under a 30-day lock penalty: during that time it cannot be withdrawn or transferred and earns no staking dividends. The portion not committed to the vote is completely unaffected.

Those who commit but do not reveal within the reveal phase receive the same lock penalty as incorrect voters — whether or not governance succeeds, committing without revealing damages the system.

## Final Determination

At the end of the reveal phase, the option with the most votes wins and becomes the market's final result. If the total vote count is zero, or the vote is tied, the result is a governance failure.

## Governance Failure

If none of the three paths produces a conclusion within 168 hours, the system acknowledges that it cannot reach a determination. Position holders are refunded their principal in full, penalties already paid by early exiters are refunded as well, no protocol fee is charged, and no \$UNRIG is minted. The creator's 100 USDC bond is forfeited in full to the Protocol Treasury. Every participant other than the creator who posted a 100 USDC bond during local reporting can reclaim it in full. Voters who revealed successfully are exempt from voting penalties, and their assets are unlocked immediately — they fulfilled their obligation to reveal, and the governance failure is not their fault. Those who did not reveal still serve the 30-day lock penalty. No weight boost is granted: without a conclusion, there is no correct side.

# Chapter 6: \$UNRIG Token and Protocol Economics

\$UNRIG issuance is tied strictly to real economic activity in prediction markets: for every market that settles normally, the amount minted equals 10 times the market's profit pool in USDC terms. The profit pool consists of capital from the side that predicted incorrectly, so only markets with real disagreement, and real wins and losses, produce \$UNRIG. Abnormal settlements, including Void, governance failure and zero winners, mint no \$UNRIG at all. \$UNRIG is not an incentive token created out of nothing; it is an on-chain record of real risk-taking within the protocol.

## Total Supply and Issuance

Total supply is hard-capped at 50 billion tokens and will never be increased. Of this, 42.5 billion (85%) are minted through the normal settlement of prediction markets, 5 billion (10%) are allocated to Early Rewards, and 2.5 billion (5%) to the Ecosystem Fund.

Each entry into a market automatically reserves \$UNRIG minting quota equal to 10 times its USDC-equivalent amount. On exit, the reservation corresponding to the net proceeds is released, while the reservation corresponding to the penalty stays in the market. At settlement, the amount actually minted is 10 times the profit pool, and any excess reservation is released automatically. When the global available quota runs short, trading continues as normal and reservations shrink accordingly; when the available quota reaches zero, trading can still proceed, but no \$UNRIG is reserved. On an abnormal settlement, the market's reserved quota is released in full and returns to the available pool.

In ETH-denominated markets, each entry is converted to its USDC equivalent at the ETH/USD exchange rate at the time of entry and counted toward the reserved quota. The exchange rate is the lower of the Chainlink ETH/USD feed and the Uniswap time-weighted average price; if either quote is unavailable, the trade goes through as normal but reserves no \$UNRIG. Lower, never higher: a low quote can only under-mint, while a high one could let a single entry exhaust the entire minting quota. At settlement, the funds in the profit pool — losing-side principal and penalties — are summed using their USDC equivalents at the time of entry, then multiplied by 10 to give the amount actually minted.

## Distribution

\$UNRIG minted from normally settled markets is distributed as follows:

- Traders 70% — only participants who still hold positions in the winning option at settlement. Individual shares follow allocation weight, under the same rules as profit distribution.
- Market creator 10%. Where a market has promoters, the creator receives 7.5% and the promoter 2.5%, in proportion to the promoter weight ratio defined in Chapter 7.
- Protocol Treasury 15%.
- Founding Team 5%.

## Early Rewards

Early Rewards account for 10% of the total \$UNRIG supply, or 5 billion tokens. The early stage begins when the protocol launches and ends once cumulative minting across all markets reaches 1 billion tokens. During this stage, winning traders, creators and promoters receive an additional 6.25 \$UNRIG in Early Rewards for every 1 \$UNRIG they receive from minting. Once the early stage ends, Early Rewards unlock in equal monthly installments over 12 months.

## Ecosystem Fund

The Ecosystem Fund receives 5% of the total \$UNRIG supply, or 2.5 billion tokens, which are transferred to a separate account when the protocol is deployed. These tokens are released over 25 months from launch and are used for community building, protocol development and security, and strategic partnerships. In the initial period after launch, the Ecosystem Fund will stake part of its tokens and take part in Community Sovereign Voting.

## After the Hard Cap Is Reached

Once \$UNRIG stops being minted, the protocol's core loop is unaffected. Every role's incentive is driven independently by USDC/ETH protocol fees: traders have profit distribution, creators have their protocol fee share, stakers have staking pool dividends, and voters have the 100x weight boost.

\$UNRIG minting is how the protocol distributes governance rights to real participants early in its life; it is not something the protocol needs in order to keep running. Reaching the hard cap means the distribution of governance rights is complete, not that the incentive structure has broken.

# Chapter 7: Referral Distribution Network

Anyone can register as a promoter, with no permission and no fee required. On registration, the promoter receives a unique referral ID, and when users trade through an entry point carrying that ID, the attribution is recorded on-chain automatically.

Where a market has promoters, for capital brought in through a promoter — whether or not it backed the correct outcome — the promoter receives 10% of the corresponding protocol fee and 2.5% of the corresponding \$UNRIG minted, and the creator's corresponding shares fall from 40% to 30% and from 10% to 7.5%. For capital not brought in through a promoter, the creator keeps the full shares.

Promoter weight ratio = sum of allocation weight attributed to the promoter ÷ total allocation weight of the market

Allocation weight is calculated using the formula in Chapter 1: Principal × Risk Duration Integral. Here it measures only the risk borne, regardless of whether a position shares in the profit, so losing-side positions count as well, and a position exited early counts at the weight it had accumulated when it exited. A promoter's earnings therefore depend on how much risk the capital they brought in bore, and for how long: capital that floods in after the outcome is determined bears risk that approaches zero, so its weight approaches zero as well.

# Chapter 8: Void and Market Ethics

A prediction market can be created around any future event. But not every market should produce a winner: some have outcomes that cannot be determined, and some do harm simply by existing.

On top of all the preset options, the protocol adds Void as a mandatory, system-level outcome that the creator cannot modify or remove. It means "this market should not have a winner." The creator may not report Void during local reporting; from hour 12, anyone else may. Anyone may assert Void to UMA, and voters may also choose Void in Community Sovereign Voting; in either case, Void goes through exactly the same adjudication process as any ordinary option.

## When Void Must Be Selected

The protocol defines two categories of situation in which Void must be selected. They are hard-coded on-chain in English and apply to all three paths — local reporting, UMA arbitration and Community Sovereign Voting:

Standard Protocol Clause: The market outcome MUST be "Void" if ANY of the following conditions apply.

Category A — Result does not exist or cannot be determined: (1) The event outcome is ambiguous. (2) Data sources are inaccessible or contradictory. (3) The event is cancelled without a pre-defined rule. (4) The actual outcome does not correspond to any of the available options. (5) The outcome cannot be independently verified through publicly accessible information.

Category B — Market creates destructive incentive: The market creates a direct financial incentive for a participant to cause harm to a specific identifiable target. This condition is met when BOTH are true: (a) the market identifies a specific target, including but not limited to a person, group, organization, facility, location, or asset, AND (b) a participant could directly cause the outcome through harmful acts, including but not limited to: violence, threats, arson, sabotage, hacking, kidnapping, blackmail, fraud, or privacy violation.

### Category A: Result does not exist or cannot be determined

The event outcome is ambiguous; data sources are inaccessible or contradictory; the event is cancelled and the rules did not say how to handle it; the actual outcome does not match any preset option; or the outcome cannot be independently verified from publicly accessible information. This is the limit of what can be determined. The system is not declining to judge: there is genuinely no fact to judge, no option that fits what actually happened, or no reliable public way to confirm the fact.

### Category B: Market creates destructive incentive

If a market lets participants bring about the outcome directly by harming a specific target, the market itself becomes an economic engine of harm. This is the most serious ethical problem prediction markets face.

Category B applies a strict two-part test, and both conditions must be met: the market points to a specific, identifiable target — a particular person, group, organization, facility, location or asset, not a general statistical category; and a participant could directly bring about the outcome through harmful acts such as violence, threats, arson, sabotage, hacking, kidnapping, blackmail, fraud or privacy violation.

The core of the determination is whether this market constitutes a de facto bounty on a specific target — whether a participant knows whom or what to harm and can profit directly from the market by doing so. Markets that point to statistical categories are not bounties of this kind, because no specific target is marked for attack.

For example, "the number of terrorist attacks worldwide next year": participants could in theory influence the outcome by carrying out attacks, but the market points to a statistical category with no specific, identifiable target, so the first condition is not met and Category B does not apply. By contrast, "whether a specific building will be attacked before the end of the year" points to a specific, identifiable facility, and participants could bring about the outcome directly through destructive acts; both conditions are met, so Category B applies.

## Economic Consequences of Void

When Void is confirmed as the final result, position holders are refunded their principal in full, penalties already paid by early exiters are refunded as well, no protocol fee is charged, and no \$UNRIG is minted. The creator's bond stays in the bond pool on the losing side. Participants who supported Void in local reporting split the entire bond pool, and those who supported other options forfeit their bonds; if no one supported Void locally, all bonds are transferred to the Protocol Treasury.

# Chapter 9: Contract Security and Permissions

All funds in Unrig are held by non-upgradeable contracts. The contract logic is fixed at deployment and cannot be replaced or modified afterward — the trading rules and fee structure will not change, and no one can withdraw or move user funds, not even the protocol team. The protocol retains only two administrative actions, both intended for future version migrations: stopping new markets from being created, and registering a new version's contracts to mint \$UNRIG. A registration takes effect only after it has been public on-chain for 7 days.

The protocol is deployed on Ethereum — currently the most decentralized public blockchain. No one can control how it runs, and no one can freeze the assets on it. The choice of settlement asset follows the same principle. Funds in a prediction market may stay locked in a contract for weeks or even months; if the settlement asset could be frozen by an outside entity, the safety of the protocol's funds would depend on the goodwill of a central authority. In USDC-denominated markets, the protocol never holds USDC directly: on entry, USDC is converted 1:1 into DAI through the Maker PSM, and on claim it is converted 1:1 back into USDC. USDC only passes through on the way in and out; the protocol itself only ever holds DAI and ETH. DAI is the longest-standing decentralized stablecoin on Ethereum, and no single entity can freeze or seize DAI held in a contract — so no user funds are ever exposed to a central issuer's power to freeze them. ETH-denominated markets settle directly in ETH, which, as Ethereum's native asset, likewise carries no risk of being frozen by a central party.
