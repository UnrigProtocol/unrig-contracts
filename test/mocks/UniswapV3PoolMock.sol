// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Minimal mock of a Uniswap V3 pool, covering only what PriceOracle uses:
/// token0 / token1 and observe(uint32[] secondsAgos) → (int56[] tickCumulatives, uint160[] …).
///
/// observe is configurable:
///  - setTickCumulative(secondsAgo, value): sets the cumulative for one secondsAgo (default: linear in avgTick);
///  - setAvgTick(t): sets the average tick; observe generates the pair of cumulatives from it;
///  - setReverting(true): simulates the "OLD" revert when the observations do not reach back far enough
///    (PriceOracle reports CALL_FAILED);
///  - setReturnWords(n): returns only n words (PriceOracle reports BAD_RETURN; a normal return is exactly 8 words);
///  - setGasBurn(g): burns g gas on every call, to approximate the worst-case read cost with an observation
///    array of 65,535.
/// Test use only; not Uniswap's implementation.
contract UniswapV3PoolMock {
    address public immutable token0;
    address public immutable token1;

    int24 public avgTick;
    mapping(uint32 => int56) public tickCumulativeAt;
    mapping(uint32 => bool) public tickCumulativeSet;

    /// Well-formed, but the high bits of the `tickCumulatives[0]` word are dirty (tests PriceOracle's int56
    /// high-bit check). A normal `int56[]` ABI encoding can never produce this value: it sign-extends to 32 bytes.
    uint256 public rawTick0;
    bool public rawTick0Set;

    function setRawTick0(uint256 w) external {
        rawTick0 = w;
        rawTick0Set = true;
    }

    function clearRawTick0() external {
        rawTick0Set = false;
    }

    /// Raw return of all eight words. `setRawTick0` can only dirty word 3 (tc0) and fixes word 4 (tc1) at 0,
    /// so the right half of the "tc0 or tc1 does not fit in int56" check is never reached, and the four
    /// layout words (0x40 / 0xa0 / 2 / 2) can only be wrong all together, not one at a time.
    /// This setter lets the caller set each of the eight words and change one at a time, so the four
    /// sub-checks can be told apart.
    uint256[8] public rawWords;
    bool public rawWordsSet;

    function setRawWords(uint256[8] calldata w) external {
        for (uint256 i; i < 8; ++i) {
            rawWords[i] = w[i];
        }
        rawWordsSet = true;
    }

    function clearRawWords() external {
        rawWordsSet = false;
    }

    bool public reverting;
    uint256 public returnWords; // 0 = normal, 8 words
    uint256 public gasBurn;

    /// Same name as on the real pool, so test scripts can raise the observation array size
    uint16 public observationCardinalityNext = 1;

    constructor(address t0, address t1, int24 avgTick_) {
        token0 = t0;
        token1 = t1;
        avgTick = avgTick_;
    }

    function setAvgTick(int24 t) external {
        avgTick = t;
    }

    function setTickCumulative(uint32 secondsAgo, int56 v) external {
        tickCumulativeAt[secondsAgo] = v;
        tickCumulativeSet[secondsAgo] = true;
    }

    function setReverting(bool v) external {
        reverting = v;
    }

    function setReturnWords(uint256 n) external {
        returnWords = n;
    }

    function setGasBurn(uint256 g) external {
        gasBurn = g;
    }

    function increaseObservationCardinalityNext(uint16 n) external {
        if (n > observationCardinalityNext) observationCardinalityNext = n;
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        require(!reverting, "OLD");
        _burn();

        if (rawWordsSet) {
            uint256[8] memory w = rawWords;
            assembly {
                return(w, 0x100)
            }
        }

        if (rawTick0Set) {
            uint256 w0 = rawTick0;
            assembly {
                mstore(0x00, 0x40)
                mstore(0x20, 0xa0)
                mstore(0x40, 2)
                mstore(0x60, w0)
                mstore(0x80, 0)
                mstore(0xa0, 2)
                mstore(0xc0, 0)
                mstore(0xe0, 0)
                return(0x00, 0x100)
            }
        }

        if (returnWords != 0) {
            uint256 n = returnWords * 32;
            assembly {
                return(0x00, n)
            }
        }

        uint256 len = secondsAgos.length;
        tickCumulatives = new int56[](len);
        secondsPerLiquidityCumulativeX128s = new uint160[](len);
        for (uint256 i = 0; i < len; ++i) {
            uint32 ago = secondsAgos[i];
            // Signed arithmetic, so there is no underflow when block.timestamp < secondsAgo (forge starts at 1);
            // the difference between the two points = avgTick · secondsAgo, which is what PriceOracle needs
            int256 t = int256(uint256(block.timestamp)) - int256(uint256(ago));
            if (tickCumulativeSet[ago]) {
                tickCumulatives[i] = tickCumulativeAt[ago];
            } else {
                // Linear: tickCumulative(−ago) = avgTick · (now − ago)
                tickCumulatives[i] = int56(int256(avgTick) * t);
            }
            secondsPerLiquidityCumulativeX128s[i] = uint160(uint256(t + int256(uint256(type(uint32).max))));
        }
    }

    function _burn() internal view {
        uint256 target = gasBurn;
        if (target == 0) return;
        uint256 start = gasleft();
        while (start - gasleft() < target) {}
    }
}
