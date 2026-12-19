// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title IPriceFeed
/// @notice Price source for the turbo engine.
/// @dev Prices are USD per 1 whole token with 18 decimals (1e18 = $1). For Robinhood Stock Tokens this is
///      the token price, which already includes the token's corporate-action multiplier.
interface IPriceFeed {
    /// @notice Latest price and the time it was last updated.
    /// @dev Reverts when no price can be trusted: unknown asset, L2 sequencer down, or an answer outside
    ///      the configured sanity band.
    function getPrice(address asset) external view returns (uint256 price, uint256 updatedAt);

    /// @notice True while the issuer flags the price as unreliable, e.g. during a corporate action.
    function isPaused(address asset) external view returns (bool);
}
