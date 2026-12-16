// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Fresh deployer: the only account that issues CREATE for the whole batch;
/// it never owns any contract and never holds any protocol token.
/// Generic `create`: a deployment script assembles the initcode and sends it, and this does the same.
///
/// It lives in its own file for a reason other than tidiness:
/// the deployer for the split layout as deployed (`DeploySplit.sol`) needs a compiler guarantee that it never
/// deploys `Markets` / `Staking` / `Lens` (three of the four contracts over EIP-170, which are never deployed;
/// the fourth is `StakingSplit`).
/// As long as it does not import those contracts, a slip like `type(Markets).creationCode` does not compile.
/// That is stronger than an assertion in a test (whatever the compiler can stop should not be left to an
/// assertion). If `Deployer` lived in `DeployOne.sol`, importing it would pull in those three as well and
/// the guarantee would be gone. Both sides share this one declaration rather than a copy (a copy would drift).
///
/// Only the creator may call it: `deploy` uses the Deployer's own nonce, so if anyone could call it,
/// someone else could not just take a slot but put their own contract in it:
/// taking pre[4] makes them the active minter, pre[16] lets them mint Early Rewards, and pre[17] takes the
/// Ecosystem Fund's 2.5B.
contract Deployer {
    address public immutable CREATOR;

    constructor() {
        CREATOR = msg.sender;
    }

    function deploy(bytes memory initcode) external returns (address a) {
        require(msg.sender == CREATOR, "Deployer: not creator");
        assembly ("memory-safe") {
            a := create(0, add(initcode, 0x20), mload(initcode))
        }
        require(a != address(0), "Deployer: create failed");
    }
}
