// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IPriceFeed} from "../interfaces/IPriceFeed.sol";

/// @notice Settable price source for local testing. Mainnet uses ChainlinkPriceFeed instead.
contract MockOracle is IPriceFeed, Ownable {
    /// @notice USD price per 1 token, 18 decimals.
    mapping(address token => uint256) public price;
    /// @notice When the price was last set.
    mapping(address token => uint256) public updatedAt;
    /// @notice Simulated issuer pause (corporate action).
    mapping(address token => bool) public paused;

    event PriceSet(address indexed token, uint256 price, uint256 updatedAt);
    event PausedSet(address indexed token, bool paused);

    error NoPrice(address token);

    constructor() Ownable(msg.sender) {}

    function setPrice(address token, uint256 newPrice) external onlyOwner {
        _set(token, newPrice, block.timestamp);
    }

    /// @notice Sets a price with an explicit timestamp, to simulate stale or delayed updates.
    function setPriceAt(address token, uint256 newPrice, uint256 timestamp) external onlyOwner {
        _set(token, newPrice, timestamp);
    }

    function setPaused(address token, bool isPaused_) external onlyOwner {
        paused[token] = isPaused_;
        emit PausedSet(token, isPaused_);
    }

    function getPrice(address asset) external view returns (uint256, uint256) {
        uint256 p = price[asset];
        if (p == 0) revert NoPrice(asset);
        return (p, updatedAt[asset]);
    }

    function isPaused(address asset) external view returns (bool) {
        return paused[asset];
    }

    function _set(address token, uint256 newPrice, uint256 timestamp) internal {
        price[token] = newPrice;
        updatedAt[token] = timestamp;
        emit PriceSet(token, newPrice, timestamp);
    }
}
