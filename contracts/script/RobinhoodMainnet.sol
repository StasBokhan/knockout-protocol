// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Robinhood Chain mainnet (chain id 4663) addresses used by Knockout, verified on-chain on 2026-12-19.
/// @dev Sources: token metadata via eth_call; the pool id is keccak256(abi.encode(SPY, USDG, 3000, 60, 0)) and
///      matches the SPY/USDG 0.3% Uniswap v4 pool shown on Blockscout; the feed proxies were found through
///      the RHSPY/USD DualAggregator's AddedAccess events.
///      Before mainnet: confirm which RHSPY proxy is the standard feed and which is the SVR variant on
///      Chainlink's address page, and add the L2 sequencer uptime feed.
library RobinhoodMainnet {
    uint256 internal constant CHAIN_ID = 4663;

    /// @notice "SPDR S&P 500 ETF Trust • Robinhood Token", 18 decimals, upgradeable proxy.
    ///         Exposes uiMultiplier() and oraclePaused() for corporate actions.
    address internal constant SPY = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
    /// @notice Global Dollar, 6 decimals.
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;

    /// @notice Uniswap v4 PoolManager.
    address internal constant POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    /// @notice SPY/USDG pool: currency0 = SPY, currency1 = USDG, lpFee 3000 (+ 500 pips protocol fee),
    ///         tickSpacing 60, no hooks.
    uint24 internal constant SPY_USDG_FEE = 3000;
    int24 internal constant SPY_USDG_TICK_SPACING = 60;
    bytes32 internal constant SPY_USDG_POOL_ID =
        0xfe2a80bb5618fd14984b92ca6d45bf5ba67443ddb1435e28b2e48df2fc1526cd;

    /// @notice Chainlink "RHSPY / USD", 8 decimals, 0.5% deviation, 24h heartbeat during market hours,
    ///         no updates on weekends. Proxy whose only phase is the current DualAggregator.
    address internal constant RHSPY_USD_FEED = 0x319724394D3A0e3669269846abE664Cd621f9f6A;
    /// @notice Second proxy on the same aggregator (phase 2); possibly the SVR variant.
    address internal constant RHSPY_USD_FEED_ALT = 0xa68CA83408bE3f78d1c58a82081c619e9d21486d;
    /// @notice Chainlink "USDG / USD" aggregator (8 decimals).
    address internal constant USDG_USD_AGGREGATOR = 0x8bEeE3503F6860D5dac4cE26b5eEe92982951c2e;
}
