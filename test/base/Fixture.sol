// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20Mock} from "../mocks/ERC20Mock.sol";
import {WETH9Mock} from "../mocks/WETH9Mock.sol";
import {PsmMock, PocketMock} from "../mocks/PsmMock.sol";
import {ChainlinkMock} from "../mocks/ChainlinkMock.sol";
import {UniswapV3PoolMock} from "../mocks/UniswapV3PoolMock.sol";
import {UmaOOv3Mock} from "../mocks/UmaOOv3Mock.sol";
import {PayIn, PayOut, CREATE_FEE, BOND} from "../../src/interfaces/UnrigTypes.sol";
import {Windows} from "../../src/lib/Windows.sol";

/// Shared external environment. Use this one Fixture everywhere instead of setting up mocks per test: if decimals,
/// PSM fees, feed prices, observation arrays or minimum bonds differ between tests, their gas numbers are not
/// comparable. For a different configuration, inherit from this contract and change it after setUp.
///
/// Defaults (matching the mainnet configuration):
///   STABLE = DAI-like, 18 decimals; USDC 6 decimals; ETHLIKE = WETH9 (NATIVE_WRAP = true);
///   TOKEN = $UNRIG, 18 decimals; PSM 1:1, tin = tout = 0, DAI buffer 100M, pocket USDC 100M;
///   Chainlink 8 decimals, $3,000, just updated; Uniswap pool with ETH = token1 (same orientation as the mainnet
///   ETH/USDC pool), raw average tick = +196,257 (PriceOracle negates it: s = −196,257, about $3,000/ETH);
///   OOv3 minimum bond = 0.1 WETH, identifier ASSERT_TRUTH.
contract Fixture {
    ERC20Mock public stable; // DAI-like, 18 decimals
    ERC20Mock public usdc; // 6 decimals
    ERC20Mock public token; // $UNRIG, 18 decimals
    // mockEth: the ETHLIKE token of the `NATIVE_WRAP = false` configuration (Converter passes it straight through)
    ERC20Mock public mockEth; // 18 decimals
    WETH9Mock public weth; // the ETHLIKE token of the `NATIVE_WRAP = true` configuration

    PsmMock public psm;
    PocketMock public pocket;

    ChainlinkMock public feed;
    UniswapV3PoolMock public pool;
    UmaOOv3Mock public oo;

    uint256 public constant TO18 = 1e12; // 10 ** (18 − 6)
    /// The pool's raw average tick (token1 per token0 = WETH-raw per USDC-raw ≈ 3.33e8); it is positive.
    /// PriceOracle negates it because ETH is token1, `s = −AVG_TICK`, which gives about $2,999.80/ETH.
    /// A negative value here would make the whole fixture read ETH as about $3.33e20, and every ETH-denominated
    /// reservation and buy-in would be wrong.
    int24 public constant AVG_TICK = 196257; // ETH ≈ $3,000; ETH is token1, so the negated tick is negative
    uint256 public constant MIN_BOND = 0.1 ether;

    function deployFixture() public virtual {
        stable = new ERC20Mock("Dai Stablecoin (mock)", "DAI", 18);
        usdc = new ERC20Mock("USD Coin (mock)", "USDC", 6);
        token = new ERC20Mock("Unrig (mock)", "UNRIG", 18);
        mockEth = new ERC20Mock("Mock Ether", "mETH", 18);
        weth = new WETH9Mock();

        // PSM and pocket refer to each other: precompute the pocket address, deploy the PSM, then the pocket, which
        // grants the approval
        address pocketAddr = computeCreateAddress(address(this), nonceHint() + 1);
        psm = new PsmMock(address(usdc), address(stable), pocketAddr, TO18);
        pocket = new PocketMock(address(usdc), address(psm));
        require(address(pocket) == pocketAddr, "Fixture: pocket addr");

        psm.fundDai(100_000_000e18);
        psm.fundPocket(100_000_000e6);

        feed = new ChainlinkMock(8, 3000e8);
        // Mainnet ETH/USDC pool: USDC is token0, ETH is token1
        pool = new UniswapV3PoolMock(address(usdc), address(weth), AVG_TICK);
        pool.increaseObservationCardinalityNext(1000);

        oo = new UmaOOv3Mock();
        oo.setMinimumBond(address(weth), MIN_BOND);
    }

    /// Funds an account with the four mock tokens
    function fund(address who, uint256 amount) public {
        stable.mint(who, amount);
        usdc.mint(who, amount / TO18 == 0 ? amount : amount / TO18);
        token.mint(who, amount);
        mockEth.mint(who, amount);
    }

    // ===== Shared conventions =====
    // Tests take these from here instead of writing their own: if key layouts, the minNet convention or timeline
    // endpoints drift between tests, their gas numbers and assertions stop matching.
    //
    // This section holds only shared conventions, no contracts; tests deploy Markets, Settlement etc. themselves.

    /// Promoter id in a position key: 0 = no promoter. If the address passed at buy-in is not registered in this
    /// version, the buy-in is also booked under 0 and does not revert.
    uint32 internal constant NO_PROMO = 0;

    /// Creation fee 50 and bond 100, both in STABLE with 18 decimals (WP Ch.3; WP Ch.4, "Backup Reporting Period
    /// (12 – 108 hours)"; WP Ch.4, "Closing Challenge Period (108 – 120 hours)").
    /// Re-exported from `UnrigTypes.sol`; do not write the literals in tests.
    function createFee() internal pure returns (uint256) {
        return CREATE_FEE;
    }

    function bondAmount() internal pure returns (uint256) {
        return BOND;
    }

    /// Position key `(user, option, promoter id)`. On-chain it is the nested mapping `pos[mid][user][i][pid]`;
    /// this hash is not an on-chain slot, only a dictionary key for tests (e.g. the set of keys touched this
    /// round). On-chain reads always go through `positionView(mid, user, i, pid)`.
    function posKey(uint256 mid, address user, uint8 i, uint32 pid) internal pure returns (bytes32) {
        return keccak256(abi.encode(mid, user, i, pid));
    }

    /// Exit-side lower bound `minNet` (it guards against same-block sandwiches, so it protects something real; the
    /// buy-in side has no slippage parameter at all, and tests must not invent a `maxSnap`).
    /// `tolBps` is the allowed shortfall in basis points; `minNet(expected, 0)` means "not a single wei less".
    function minNet(uint256 expectedNet, uint256 tolBps) internal pure returns (uint256) {
        return expectedNet - (expectedNet * tolBps) / 10_000;
    }

    /// Pass 0 for no lower bound (`minNet == 0` skips the check).
    uint256 internal constant NO_MIN_NET = 0;

    // ----- The three pay-in / payout channels (PayIn / PayOut member names are not part of the ABI) -----

    function payInStable() internal pure returns (PayIn) {
        return PayIn.STABLE;
    }

    function payInUsdc() internal pure returns (PayIn) {
        return PayIn.USDC;
    }

    function payInEth() internal pure returns (PayIn) {
        return PayIn.ETH;
    }

    /// Direct payout: STABLE pays out STABLE, ETHLIKE pays out ETHLIKE, without Converter (the cheapest route; use
    /// it for baselines)
    function outDirect() internal pure returns (PayOut memory) {
        return PayOut({convertStable: false, convertEth: false});
    }

    /// Pays STABLE out as USDC (via Converter + PSM; WP Ch.9: converted back 1:1 into USDC on claim)
    function outUsdc() internal pure returns (PayOut memory) {
        return PayOut({convertStable: true, convertEth: false});
    }

    /// Unwraps ETHLIKE into native ETH on payout (only taken when NATIVE_WRAP is true)
    function outNativeEth() internal pure returns (PayOut memory) {
        return PayOut({convertStable: false, convertEth: true});
    }

    // ----- Outcome-determination timeline endpoints (WP Ch.4, "Timeline Overview") -----
    // Always take them from Windows; never write literals such as `108 hours` in tests. The Closing Challenge Period
    // is 108 to 120 (WP Ch.4, "Closing Challenge Period (108 – 120 hours)"; WP Ch.4, "4. Community Sovereign Voting
    // (120 – 168 hours)").

    /// Absolute timestamp `hoursBase` after market expiry E (`hoursBase` is one of the Windows B* constants)
    function atOffset(uint256 E, uint256 hoursBase) internal pure returns (uint256) {
        return E + hoursBase;
    }

    /// Closing Challenge Period `[E+108h, E+120h)`: the right end is 120, not 168.
    /// The five instants endpoint tests need: 108−1 rejected, 108 accepted, 120−1 accepted, 120 rejected, 168 rejected
    /// (with a different error). "Accepted" requires a result submitted before 108h: on a market with no report, a
    /// closing challenge reverts NoReportBeforeClosingChallenge (the whitepaper does not state this precondition; see
    /// docs/known-issues.md).
    function closingChallengeStart(uint256 E) internal pure returns (uint256) {
        return atOffset(E, Windows.B108);
    }

    function closingChallengeEnd(uint256 E) internal pure returns (uint256) {
        return atOffset(E, Windows.B120);
    }

    // ----- No forge-std, so these two are written here -----

    function nonceHint() internal view virtual returns (uint64) {
        // If a subclass deploys other contracts before deployFixture, override this to return the real nonce.
        // Default: after stable, usdc, token, mockEth and weth, the next contract is the PSM (nonce 6; nonces
        // start at 1)
        return 6;
    }

    function computeCreateAddress(address deployer, uint64 nonce) internal pure returns (address) {
        bytes memory data;
        if (nonce <= 0x7f) {
            data = abi.encodePacked(bytes1(0xd6), bytes1(0x94), deployer, uint8(nonce));
        } else if (nonce <= type(uint8).max) {
            data = abi.encodePacked(bytes1(0xd7), bytes1(0x94), deployer, bytes1(0x81), uint8(nonce));
        } else if (nonce <= type(uint16).max) {
            data = abi.encodePacked(bytes1(0xd8), bytes1(0x94), deployer, bytes1(0x82), uint16(nonce));
        } else {
            data = abi.encodePacked(bytes1(0xd9), bytes1(0x94), deployer, bytes1(0x83), uint24(nonce));
        }
        return address(uint160(uint256(keccak256(data))));
    }
}
