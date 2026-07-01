// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPriceOracle {
    /// @return price USD price with 18 decimals (WAD)
    function getPrice(address asset) external view returns (uint256 price);
}
