// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// Minimal mock of a Chainlink aggregator proxy.
/// All five returned words are settable, plus three switches (revert, wrong return length, burn gas), so every
/// one of PriceOracle's CALL_FAILED / BAD_RETURN / NON_POSITIVE / INCOMPLETE_ROUND / STALE / OUT_OF_RANGE cases
/// and the G_CL full-forwarding check can be exercised. Test use only.
contract ChainlinkMock {
    uint8 public decimals;
    string public constant description = "ETH / USD (mock)";
    uint256 public constant version = 4;

    uint80 public roundId;
    int256 public answer;
    uint256 public startedAt;
    uint256 public updatedAt;
    uint80 public answeredInRound;

    /// true: latestRoundData reverts outright
    bool public reverting;
    /// Nonzero: return only this many 32-byte words (tests BAD_RETURN's returndatasize check)
    uint256 public shortReturnWords;
    /// Gas burned at the start of every call (tests the G_CL / OracleGasShort boundary)
    uint256 public gasBurn;

    constructor(uint8 d, int256 a) {
        decimals = d;
        answer = a;
        roundId = 1;
        answeredInRound = 1;
        startedAt = block.timestamp;
        updatedAt = block.timestamp;
    }

    function setDecimals(uint8 v) external {
        decimals = v;
    }

    function setAnswer(int256 v) external {
        answer = v;
        updatedAt = block.timestamp;
    }

    function setRound(uint80 rid, int256 a, uint256 sAt, uint256 uAt, uint80 air) external {
        roundId = rid;
        answer = a;
        startedAt = sAt;
        updatedAt = uAt;
        answeredInRound = air;
    }

    function setReverting(bool v) external {
        reverting = v;
    }

    function setShortReturnWords(uint256 v) external {
        shortReturnWords = v;
    }

    function setGasBurn(uint256 v) external {
        gasBurn = v;
    }

    function latestRoundData() external view returns (uint80 rid, int256 a, uint256 sAt, uint256 uAt, uint80 air) {
        require(!reverting, "ChainlinkMock: down");
        _burn();
        if (shortReturnWords != 0) {
            uint256 n = shortReturnWords * 32;
            assembly {
                return(0x00, n)
            }
        }
        return (roundId, answer, startedAt, updatedAt, answeredInRound);
    }

    function _burn() internal view {
        uint256 target = gasBurn;
        if (target == 0) return;
        uint256 start = gasleft();
        while (start - gasleft() < target) {}
    }
}
