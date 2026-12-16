// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Live} from "./Live.sol";
import {LensCore} from "../../src/split/LensCore.sol";
import {LensMarkets} from "../../src/split/LensMarkets.sol";
import {LensStake} from "../../src/split/LensStake.sol";

/// Attaches the three Lens contracts to the real 13-contract chain (`test/base/Live.sol`).
///
/// This is not "just queries": Lens is tied to Markets' storage layout and recomputes from raw slots / forwarded
/// calls. Change one Markets slot or field width without updating Lens's decoding, and every query silently returns
/// wrong data: not a single wei goes missing on chain, but the front end is all wrong.
/// Deploying at all is itself a gate: each of the three constructors cross-checks its wiring, so one wrong address
/// should revert at deploy time.
///
/// Single-contract layout conventions: `claims == settlement`, `stakeLedger == staking`.
/// The wiring here follows them, so `LensMarkets`'s `SETTLEMENT` and `CLAIMS` both point to the real Settlement.
abstract contract LensLive is Live {
    LensCore public lensCore;
    LensMarkets public lensMkt;
    LensStake public lensStk;

    /// ⚠️ `lensStk` here can only be used as an address; any of its queries reverts.
    /// `LensStake` goes through `StakeRaw → IExtsload(STAKING).extsloadMany`, and `extsloadMany` /
    /// `settleAndRevert` / `boostSnapshot` exist only in `src/split/StakeFund.sol`. `STAKING` here is the
    /// single-contract `Staking`, which has none of these three functions and no fallback.
    /// Adding an `extsloadMany` to `Staking` would not help either: `StakeRaw`'s slot table is `StakeFund`'s layout,
    /// while slot 0 of the single-contract `Staking` is `StakingGlobal`'s `cut`, so everything decodes to garbage.
    /// The constructor does not catch this (it only checks `VOTING()` and reads `ORIGIN()`), so this miswiring only
    /// blows up at run time.
    ///
    /// No test in the tree calls a `lensStk.` function today, so it is only latent, but the next person who tests
    /// staking queries on Live will run into it. The right approach is to attach the unsplit `src/Lens.sol` (it uses
    /// `IStaking`'s named getters and four previews that revert with custom errors, all present on the
    /// single-contract layout). That base already exists: `test/base/LensOne.sol`, with tests in
    /// `test/integration/LensOne.t.sol`.
    /// `lensStk` is kept only because `LensCore`'s constructor needs a non-zero address and the manifest needs
    /// the name.
    ///
    /// Deploy the 13 real contracts first, then the three Lens contracts. The order cannot be reversed: all three
    /// constructors query the protocol contracts they are wired to.
    function deployLensOnLive() internal {
        deployLive();

        lensMkt = new LensMarkets(
            address(admin),
            address(markets),
            address(settlement),
            address(settlement), // unsplit: claims == settlement
            address(outcome),
            address(conv),
            address(oracle)
        );

        // Unsplit: stakeLedger == staking. VOTE is only used by previewQuota (only the split layout has a vote
        // ledger), which this base never calls; the `LensStake` constructor only requires it to be non-zero.
        lensStk = new LensStake(address(markets), address(voting), address(staking), address(staking), address(staking));

        lensCore = new LensCore(
            LensCore.CoreArgs({
                token: address(unrig),
                admin: address(admin),
                markets: address(markets),
                factory: address(factory),
                settlement: address(settlement),
                claims: address(settlement),
                outcome: address(outcome),
                voting: address(voting),
                staking: address(staking),
                stakeLedger: address(staking),
                oracle: address(oracle),
                converter: address(conv),
                umaAdapter0: address(uma),
                lensMarkets: address(lensMkt),
                lensStake: address(lensStk),
                minterIndex: 0 // in Live this version's Markets is the genesis minter, index 0
            })
        );
    }
}
