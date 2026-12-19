// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IPriceFeed} from "../interfaces/IPriceFeed.sol";

/// @title RelayPriceFeed
/// @notice TESTNET ONLY. Robinhood Chain testnet has no Chainlink feeds for stock tokens, so a keeper copies the
///         mainnet round (price and timestamp) of Chainlink's RHSPY/USD here. Because the timestamp is copied too,
///         the engine's staleness checks behave exactly as they would against the real feed.
///         The owner can scale a price by `factor` to demonstrate a market move, and pause an asset the way the
///         issuer's `oraclePaused()` would.
contract RelayPriceFeed is IPriceFeed, Ownable {
    using SafeCast for uint256;

    uint256 public constant MIN_FACTOR = 0.5e18;
    uint256 public constant MAX_FACTOR = 2e18;

    struct Round {
        uint128 price; // USD per token, 18 decimals
        uint64 updatedAt; // the source round's timestamp
        bool paused;
    }

    address public updater;
    mapping(address asset => Round) internal _rounds;
    /// @notice Multiplier on the relayed price (1e18 = unchanged; 0 also means unchanged).
    mapping(address asset => uint256) public factor;

    event UpdaterSet(address indexed updater);
    event PriceRelayed(address indexed asset, uint256 price, uint256 updatedAt);
    event FactorSet(address indexed asset, uint256 factor);
    event PausedSet(address indexed asset, bool paused);

    error NotUpdater();
    error NoPrice(address asset);
    error InvalidPrice();
    error OlderRound(uint256 updatedAt, uint256 current);
    error InvalidFactor();

    constructor(address owner_) Ownable(owner_) {}

    modifier onlyUpdater() {
        if (msg.sender != updater && msg.sender != owner()) revert NotUpdater();
        _;
    }

    function setUpdater(address updater_) external onlyOwner {
        updater = updater_;
        emit UpdaterSet(updater_);
    }

    /// @notice Stores a source round. Rounds only move forward; a timestamp ahead of this chain's clock is clamped.
    function push(address asset, uint256 price, uint256 updatedAt) external onlyUpdater {
        if (price == 0) revert InvalidPrice();
        if (updatedAt > block.timestamp) updatedAt = block.timestamp;
        Round storage r = _rounds[asset];
        if (updatedAt < r.updatedAt) revert OlderRound(updatedAt, r.updatedAt);
        r.price = price.toUint128();
        r.updatedAt = updatedAt.toUint64();
        emit PriceRelayed(asset, price, updatedAt);
    }

    function setPaused(address asset, bool paused_) external onlyUpdater {
        _rounds[asset].paused = paused_;
        emit PausedSet(asset, paused_);
    }

    /// @notice Demo lever: scales the relayed price, e.g. 0.94e18 for a 6% drop. 1e18 goes back to the source.
    function setFactor(address asset, uint256 factor_) external onlyOwner {
        if (factor_ < MIN_FACTOR || factor_ > MAX_FACTOR) revert InvalidFactor();
        factor[asset] = factor_;
        emit FactorSet(asset, factor_);
    }

    /// @notice The last relayed round, without the demo factor.
    function latestRound(address asset) external view returns (uint256 price, uint256 updatedAt) {
        Round memory r = _rounds[asset];
        return (r.price, r.updatedAt);
    }

    function getPrice(address asset) external view returns (uint256 price, uint256 updatedAt) {
        Round memory r = _rounds[asset];
        if (r.price == 0) revert NoPrice(asset);
        uint256 f = factor[asset];
        price = f == 0 ? r.price : uint256(r.price) * f / 1e18;
        updatedAt = r.updatedAt;
    }

    function isPaused(address asset) external view returns (bool) {
        return _rounds[asset].paused;
    }
}
