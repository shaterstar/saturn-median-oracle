// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * @title  MockPulseXPair
 * @notice Test double mirroring a Uniswap-V2 / PulseX pair's cumulative-price
 *         accumulation, so the TWAP oracle can be exercised deterministically.
 *         `_update` matches V2 exactly: accrue price*timeElapsed, then set reserves.
 */
contract MockPulseXPair {
    address public token0;
    address public token1;

    uint112 private reserve0;
    uint112 private reserve1;
    uint32 public blockTimestampLast;

    uint256 public price0CumulativeLast;
    uint256 public price1CumulativeLast;

    constructor(address _token0, address _token1, uint112 _reserve0, uint112 _reserve1) {
        token0 = _token0;
        token1 = _token1;
        reserve0 = _reserve0;
        reserve1 = _reserve1;
        blockTimestampLast = uint32(block.timestamp % 2 ** 32);
    }

    function getReserves() external view returns (uint112, uint112, uint32) {
        return (reserve0, reserve1, blockTimestampLast);
    }

    /// @notice Force an accrual at the current timestamp (like V2 sync()).
    function sync() external {
        _update();
    }

    /// @notice Move the price by setting new reserves (accrues the old price first).
    function setReserves(uint112 _reserve0, uint112 _reserve1) external {
        _update();
        reserve0 = _reserve0;
        reserve1 = _reserve1;
    }

    function _update() internal {
        uint32 blockTimestamp = uint32(block.timestamp % 2 ** 32);
        uint32 timeElapsed;
        unchecked { timeElapsed = blockTimestamp - blockTimestampLast; }
        if (timeElapsed > 0 && reserve0 != 0 && reserve1 != 0) {
            unchecked {
                price0CumulativeLast += ((uint256(reserve1) << 112) / reserve0) * timeElapsed;
                price1CumulativeLast += ((uint256(reserve0) << 112) / reserve1) * timeElapsed;
            }
        }
        blockTimestampLast = blockTimestamp;
    }
}
