// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {StakeFund} from "../../src/split/StakeFund.sol";
import {StakingCfg} from "../../src/base/StakingBase.sol";

/// Test-only: a few state-setting views on the split layout's personal fund ledger, identical to the same-named
/// ones on `StakingOracleHarness`.
///
/// Why it exists: the lookback cap from the next minter's effective time is implemented twice across the two
/// layouts. The single-contract layout has it in `StakingPersonal._nextEffective` + `_quota`; the split layout has a
/// separate copy in `StakeVote`, which reads the fund ledger's raw slots. The single-contract tests
/// (`QuotaCells.t.sol`) set up state through these views; to catch the same defects on the split layout, it needs
/// the same views. Does not change a line of `src/`.
contract StakeFundHarness is StakeFund {
    constructor(StakingCfg memory c, address vote_) StakeFund(c, vote_) {}

    function xSetAcct1(address u, uint96 stake_, uint40 lastAt) external {
        acct1[u] = Acct1(stake_, lastAt);
    }

    function xSetAcct2(address u, uint32 keyTail, uint32 unreadyHead) external {
        Acct2 memory a = acct2[u];
        acct2[u] = Acct2(keyTail, unreadyHead, a.nCkpt);
    }

    function xSetKey(address u, uint32 j, uint32 g, uint96 c, uint96 W, uint32 nB, uint32 nD, uint96 X, bool ready)
        external
    {
        keyList[u][j] = g;
        uk1[u][g] = UKey1(c, W, nB, nD);
        uk2[u][g] = UKey2(X, 0, ready);
    }

    function xCheckpoint(address u, uint40 nowTs, uint96 bal) external {
        _checkpoint(u, nowTs, bal);
    }

    function xBallot(address u, uint256 mid) external view returns (uint96 amount, uint8 state, uint40 R) {
        PBallot memory b = pballot[u][mid];
        return (b.amount, b.state, b.R);
    }

    function xKeyTail(address u) external view returns (uint32) {
        return acct2[u].keyTail;
    }
}
