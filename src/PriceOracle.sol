// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.26;

import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {SourceStatus} from "./interfaces/UnrigTypes.sol";
import {FixedPointMathLib} from "./lib/FixedPointMathLib.sol";
// FixedPointMathLib is an unmodified copy of Solady FixedPointMathLib v0.1.26
// (commit acd959aa4bd04720d640bf4e6a5c71037510cc4b).
import "./interfaces/UnrigErrors.sol";

/// @dev Local minimal interface: decimals() of the feed and the pool tokens.
interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @dev Local minimal interface: the pool's token0() and token1().
interface IUniswapV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/// @title PriceOracle
/// @notice `ethUsdValue` prices ETH at the lower of the Uniswap V3 TWAP and the Chainlink ETH/USD feed, and returns 0
/// if either source is unavailable (the buy-in then reserves no $UNRIG). WP Ch.6, "Total Supply and Issuance".
/// @dev Every rounding step biases the price low.
/// @custom:security-contact security@unrig.io
contract PriceOracle is IPriceOracle {
    // ----- Source constants -----
    uint256 internal constant G_UNI = 300_000; // gas forwarded to the Uniswap `observe` call
    uint256 internal constant G_CL = 150_000; // gas forwarded to the Chainlink `latestRoundData` call
    uint256 internal constant G_TAIL = 5_000; // gas that must remain for the work after the call
    int256 internal constant MAX_TICK = 887_272;
    int256 internal constant LN_LO = 99_995_000_333_308;
    int256 internal constant LN_HI = 99_995_000_333_309;
    // Relative margin in 1e-18 units (1e-12): _uniPrice subtracts ceil(r * EXP_REL_ERR / 1e18) + 1 from the expWad
    // result r; EXP_REL_ERR must bound expWad's relative error over the tick range, and the +1 covers its final 1-wei
    // truncation.
    uint256 internal constant EXP_REL_ERR = 1e6;

    // ----- Constructor parameters and values read at construction -----
    address internal immutable _FEED;
    uint256 internal immutable FEED_UP;
    address internal immutable _POOL;
    address internal immutable _POOL_ETH_TOKEN;
    bool internal immutable ETH_IS_TOKEN0;
    uint256 internal immutable DEC_UP;
    uint32 internal immutable _TWAP_WINDOW;
    uint256 internal immutable _MAX_STALENESS;

    // ----- Constructor -----
    /// @dev Reads decimals() of the feed, of poolEthToken_ and of the pool's other token, and the pool's token0() and
    /// token1(); emits no events.
    /// Reverts, in this order: ZeroAddress if feed_, pool_ or poolEthToken_ is the zero address; WindowZero if
    /// twapWindow_ is 0; StalenessZero if maxStaleness_ is 0; DecimalsUnsupported if the feed's decimals() is 0 or
    /// above 18; PoolLacksEthToken if poolEthToken_ is neither token0 nor token1; DecimalsUnsupported if
    /// poolEthToken_ does not have 18 decimals or the other token has more than 18.
    /// @param feed_ The Chainlink ETH/USD feed.
    /// @param pool_ The Uniswap V3 pool used for the TWAP.
    /// @param poolEthToken_ The pool token that stands for ETH.
    /// @param twapWindow_ The TWAP window.
    /// @param maxStaleness_ The largest accepted age of the Chainlink answer.
    constructor(address feed_, address pool_, address poolEthToken_, uint32 twapWindow_, uint256 maxStaleness_) {
        if (feed_ == address(0) || pool_ == address(0) || poolEthToken_ == address(0)) revert ZeroAddress();
        if (twapWindow_ == 0) revert WindowZero();
        if (maxStaleness_ == 0) revert StalenessZero();
        uint8 fd = IERC20Decimals(feed_).decimals();
        if (fd == 0 || fd > 18) revert DecimalsUnsupported(fd);
        FEED_UP = 10 ** (18 - fd);
        address t0 = IUniswapV3Pool(pool_).token0();
        address t1 = IUniswapV3Pool(pool_).token1();
        if (t0 != poolEthToken_ && t1 != poolEthToken_) revert PoolLacksEthToken();
        bool isT0 = (t0 == poolEthToken_);
        ETH_IS_TOKEN0 = isT0;
        address other = isT0 ? t1 : t0;
        uint8 ed = IERC20Decimals(poolEthToken_).decimals();
        if (ed != 18) revert DecimalsUnsupported(ed);
        uint8 od = IERC20Decimals(other).decimals();
        if (od > 18) revert DecimalsUnsupported(od);
        DEC_UP = 10 ** (18 - od);
        _FEED = feed_;
        _POOL = pool_;
        _POOL_ETH_TOKEN = poolEthToken_;
        _TWAP_WINDOW = twapWindow_;
        _MAX_STALENESS = maxStaleness_;
    }

    // ----- ethUsdValue -----
    /// @inheritdoc IPriceOracle
    function ethUsdValue(uint256 amount) external view returns (uint256 usd) {
        if (amount == 0) return 0;
        (uint8 su, uint256 pu) = _uniPrice();
        if (su != uint8(SourceStatus.OK)) return 0;
        (uint8 sc, uint256 pc) = _clPrice();
        if (sc != uint8(SourceStatus.OK)) return 0;
        uint256 p = pu < pc ? pu : pc;
        if (amount > type(uint256).max / p) return 0;
        return amount * p / 1e18;
    }

    // ----- sourceStatus -----
    /// @inheritdoc IPriceOracle
    function sourceStatus()
        external
        view
        returns (uint8 uniStatus, uint8 clStatus, uint256 uniPriceWad, uint256 clPriceWad)
    {
        (uniStatus, uniPriceWad) = _uniPrice();
        (clStatus, clPriceWad) = _clPrice();
    }

    // ----- Shared call rules for both sources -----
    function _read(address src, uint256 g, bytes memory cd, uint256 expectLen, uint256 outPtr)
        internal
        view
        returns (uint8)
    {
        unchecked {
            if (gasleft() < g + (g + 62) / 63 + G_TAIL) revert OracleGasShort();
        }
        bool ok;
        uint256 rds;
        assembly ("memory-safe") {
            ok := staticcall(g, src, add(cd, 0x20), mload(cd), outPtr, expectLen)
            rds := returndatasize()
        }
        if (!ok) return uint8(SourceStatus.CALL_FAILED);
        if (rds != expectLen) return uint8(SourceStatus.BAD_RETURN);
        return uint8(SourceStatus.OK);
    }

    function _uniPrice() internal view returns (uint8 st, uint256 priceWad) {
        uint32[] memory secs = new uint32[](2);
        secs[0] = _TWAP_WINDOW;
        secs[1] = 0;
        bytes memory cd = abi.encodeWithSelector(0x883bdbfd, secs); // observe(uint32[])
        uint256[8] memory buf;
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := buf
        }
        st = _read(_POOL, G_UNI, cd, 256, ptr);
        if (st != uint8(SourceStatus.OK)) return (st, 0);
        if (buf[0] != 0x40 || buf[1] != 0xa0 || buf[2] != 2 || buf[5] != 2) {
            return (uint8(SourceStatus.BAD_RETURN), 0);
        }
        int256 tc0 = int256(buf[3]);
        int256 tc1 = int256(buf[4]);
        if (tc0 != int256(int56(tc0)) || tc1 != int256(int56(tc1))) return (uint8(SourceStatus.BAD_RETURN), 0);
        int256 d = tc1 - tc0;
        int256 ds = ETH_IS_TOKEN0 ? d : -d;
        int256 w = int256(uint256(_TWAP_WINDOW));
        int256 s = ds / w;
        if (ds % w != 0 && ds < 0) s -= 1; // round toward negative infinity: the price errs low
        if (s > MAX_TICK || s < -MAX_TICK) return (uint8(SourceStatus.OUT_OF_RANGE), 0);
        int256 x = s >= 0 ? s * LN_LO : s * LN_HI; // lower bound on the exponent
        uint256 r = uint256(FixedPointMathLib.expWad(x));
        uint256 e;
        unchecked {
            e = (r * EXP_REL_ERR + 1e18 - 1) / 1e18 + 1; // expWad error margin, rounded up; subtracted below
        }
        if (r <= e) return (uint8(SourceStatus.OUT_OF_RANGE), 0);
        return (uint8(SourceStatus.OK), (r - e) * DEC_UP);
    }

    function _clPrice() internal view returns (uint8 st, uint256 priceWad) {
        bytes memory cd = abi.encodeWithSelector(0xfeaf968c); // latestRoundData()
        uint256[5] memory buf;
        uint256 ptr;
        assembly ("memory-safe") {
            ptr := buf
        }
        st = _read(_FEED, G_CL, cd, 160, ptr);
        if (st != uint8(SourceStatus.OK)) return (st, 0);
        int256 answer = int256(buf[1]);
        if (answer <= 0) return (uint8(SourceStatus.NON_POSITIVE), 0);
        if (buf[3] == 0 || buf[4] < buf[0]) return (uint8(SourceStatus.INCOMPLETE_ROUND), 0);
        if (buf[3] > block.timestamp) return (uint8(SourceStatus.BAD_RETURN), 0);
        if (block.timestamp - buf[3] > _MAX_STALENESS) return (uint8(SourceStatus.STALE), 0);
        if (uint256(answer) > type(uint256).max / FEED_UP) return (uint8(SourceStatus.OUT_OF_RANGE), 0);
        return (uint8(SourceStatus.OK), uint256(answer) * FEED_UP);
    }

    // ----- Constructor-parameter getters -----
    /// @inheritdoc IPriceOracle
    function FEED() external view returns (address) {
        return _FEED;
    }

    /// @inheritdoc IPriceOracle
    function POOL() external view returns (address) {
        return _POOL;
    }

    /// @inheritdoc IPriceOracle
    function POOL_ETH_TOKEN() external view returns (address) {
        return _POOL_ETH_TOKEN;
    }

    /// @inheritdoc IPriceOracle
    function TWAP_WINDOW() external view returns (uint32) {
        return _TWAP_WINDOW;
    }

    /// @inheritdoc IPriceOracle
    function MAX_STALENESS() external view returns (uint256) {
        return _MAX_STALENESS;
    }
}
