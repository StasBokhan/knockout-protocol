// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPriceFeed} from "../interfaces/IPriceFeed.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @notice Corporate-action flag on Robinhood Stock Token contracts. While true, Chainlink holds the
///         last good price, so the price must not be used to open, close or knock out positions.
interface IStockTokenOracleFlags {
    function oraclePaused() external view returns (bool);
}

/// @title ChainlinkPriceFeed
/// @notice IPriceFeed backed by Chainlink feeds, with the checks Robinhood Chain needs:
///         - L2 sequencer uptime and grace period (optional, skipped if no uptime feed is configured),
///         - positive answer and a timestamp that is not in the future,
///         - a per-asset sanity band. The RHSPY/USD feed reported 18-decimal answers while declaring
///           8 decimals during its first rounds (June 2026); the band turns that kind of misconfiguration
///           into a revert instead of a 10^10 price error,
///         - the issuer's `oraclePaused()` flag on the stock token.
/// @dev Staleness is not checked here: the engine applies its own per-market staleness limit, and
///      knock-outs may use the last price even when it is old.
contract ChainlinkPriceFeed is IPriceFeed, Ownable2Step {
    struct Feed {
        AggregatorV3Interface aggregator;
        uint8 decimals;
        bool checkIssuerPause;
        uint256 minPrice; // USD, 1e18
        uint256 maxPrice; // USD, 1e18
    }

    AggregatorV3Interface public immutable sequencerUptimeFeed;
    uint256 public immutable sequencerGracePeriod;

    mapping(address asset => Feed) internal _feeds;

    event FeedSet(
        address indexed asset,
        address indexed aggregator,
        uint256 minPrice,
        uint256 maxPrice,
        bool checkIssuerPause
    );

    error FeedNotSet(address asset);
    error InvalidFeed();
    error SequencerDown();
    error SequencerGracePeriod();
    error InvalidAnswer(address asset, int256 answer, uint256 updatedAt);
    error PriceOutOfBounds(address asset, uint256 price);

    constructor(address owner_, AggregatorV3Interface sequencerUptimeFeed_, uint256 sequencerGracePeriod_)
        Ownable(owner_)
    {
        sequencerUptimeFeed = sequencerUptimeFeed_;
        sequencerGracePeriod = sequencerGracePeriod_;
    }

    /// @notice Configures the feed for `asset`. Use the feed's proxy address, never the aggregator.
    function setFeed(
        address asset,
        AggregatorV3Interface aggregator,
        uint256 minPrice,
        uint256 maxPrice,
        bool checkIssuerPause
    ) external onlyOwner {
        if (asset == address(0) || address(aggregator) == address(0) || minPrice == 0 || maxPrice <= minPrice)
        {
            revert InvalidFeed();
        }
        uint8 dec = aggregator.decimals();
        if (dec > 18) revert InvalidFeed();
        _feeds[asset] = Feed({
            aggregator: aggregator,
            decimals: dec,
            checkIssuerPause: checkIssuerPause,
            minPrice: minPrice,
            maxPrice: maxPrice
        });
        emit FeedSet(asset, address(aggregator), minPrice, maxPrice, checkIssuerPause);
    }

    function feedOf(address asset) external view returns (Feed memory) {
        return _feeds[asset];
    }

    function getPrice(address asset) external view returns (uint256 price, uint256 updatedAt) {
        Feed memory f = _feed(asset);
        _checkSequencer();
        (, int256 answer,, uint256 ts,) = f.aggregator.latestRoundData();
        if (answer <= 0 || ts == 0 || ts > block.timestamp) revert InvalidAnswer(asset, answer, ts);
        // forge-lint: disable-next-line(unsafe-typecast)
        price = uint256(answer) * 10 ** (18 - f.decimals); // answer > 0 checked above
        if (price < f.minPrice || price > f.maxPrice) revert PriceOutOfBounds(asset, price);
        updatedAt = ts;
    }

    function isPaused(address asset) external view returns (bool) {
        Feed memory f = _feed(asset);
        return f.checkIssuerPause && IStockTokenOracleFlags(asset).oraclePaused();
    }

    function _feed(address asset) internal view returns (Feed memory f) {
        f = _feeds[asset];
        if (address(f.aggregator) == address(0)) revert FeedNotSet(asset);
    }

    function _checkSequencer() internal view {
        if (address(sequencerUptimeFeed) == address(0)) return;
        (, int256 status, uint256 startedAt,,) = sequencerUptimeFeed.latestRoundData();
        if (status != 0) revert SequencerDown();
        if (startedAt == 0 || block.timestamp - startedAt <= sequencerGracePeriod) {
            revert SequencerGracePeriod();
        }
    }
}
