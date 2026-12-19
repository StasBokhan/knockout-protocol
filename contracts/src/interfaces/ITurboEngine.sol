// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ITurboEngine
/// @notice The surface of the turbo core that the agent layer depends on.
///         The real core (LP vault + stock-token backing) must implement exactly this.
/// @dev Units
///      - Prices and levels: USD per 1 underlying token, 18 decimals (1e18 = $1).
///      - USDG amounts: USDG native units (6 decimals on Robinhood Chain).
///      - Turbo tokens: 18 decimals.
///      - Value of 1e18 turbo (long)  = max(spot - financingLevel, 0) * ratio / 1e18
///        Value of 1e18 turbo (short) = max(financingLevel - spot, 0) * ratio / 1e18
///      - Effective leverage (long) = spot / (spot - financingLevel); (short) = spot / (financingLevel - spot).
///      A turbo can never be worth less than zero, so the purchase price is the maximum loss.
interface ITurboEngine {
    struct Series {
        address turbo; // ERC-20 turbo token of the series (18 decimals)
        address underlying; // stock token backing the series, e.g. SPY
        bool isLong; // true = turbo long, false = turbo short
        uint256 ratio; // underlying units per 1 turbo (1e18 = 1 underlying per turbo)
        uint256 financingLevel; // current financing level F (USD, 1e18)
        uint256 barrier; // current knock-out barrier B (USD, 1e18)
        uint256 financingRate; // annual financing rate (1e18 = 100%)
        bool knockedOut; // true once the barrier has been touched
        bool active; // false = new mints disabled
    }

    event SeriesCreated(uint256 indexed seriesId, address turbo, address indexed underlying, bool isLong);
    /// @dev `usdgIn` is the USDG actually paid (premium + fee); any unused budget was refunded to the payer.
    event Minted(
        uint256 indexed seriesId, address indexed payer, address indexed to, uint256 usdgIn, uint256 turbosOut
    );
    event Redeemed(
        uint256 indexed seriesId, address indexed from, address indexed to, uint256 turbosIn, uint256 usdgOut
    );
    event KnockedOut(uint256 indexed seriesId, uint256 price, uint256 residualPerTurbo);
    /// @dev Exactly one of `usdgOut` (paid to `to`) and `usdgIn` (paid by `holder`) is non-zero, or both are 0.
    event Rolled(
        uint256 indexed fromId,
        uint256 indexed toId,
        address indexed holder,
        address to,
        uint256 turbos,
        uint256 usdgOut,
        uint256 usdgIn
    );

    function usdg() external view returns (address);

    function seriesCount() external view returns (uint256);

    function getSeries(uint256 seriesId) external view returns (Series memory);

    /// @notice Oracle price of the series' underlying (USD, 1e18).
    function spotPrice(uint256 seriesId) external view returns (uint256);

    /// @notice Whether new turbos of the series can be minted right now and, if not, a readable reason
    ///         (knocked out, market closed, stale price, open-interest cap, LP liquidity, ...).
    function canMint(uint256 seriesId) external view returns (bool ok, string memory reason);

    /// @return turbosOut Turbos received for `usdgIn` (0 if the series cannot be minted).
    /// @return fee USDG fee included in `usdgIn`.
    function quoteMint(uint256 seriesId, uint256 usdgIn)
        external
        view
        returns (uint256 turbosOut, uint256 fee);

    /// @return usdgOut USDG paid for `turbosIn`, after fee.
    /// @return fee USDG fee deducted.
    function quoteRedeem(uint256 seriesId, uint256 turbosIn)
        external
        view
        returns (uint256 usdgOut, uint256 fee);

    /// @notice Pulls `usdgIn` from msg.sender and mints turbos to `to`. Reverts if knocked out or inactive.
    function mint(uint256 seriesId, uint256 usdgIn, uint256 minTurbosOut, address to)
        external
        returns (uint256 turbosOut);

    /// @notice Burns `turbosIn` from msg.sender (no approval needed) and pays USDG to `to`.
    ///         Also works after a knock-out and then pays the residual value.
    function redeem(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut, address to)
        external
        returns (uint256 usdgOut);

    /// @notice Anyone may trigger the knock-out once the barrier has been touched.
    function knockOut(uint256 seriesId) external;

    /// @notice Moves `turbosIn` turbos from series `fromId` into series `toId` on the same underlying: the position
    ///         keeps its size in the underlying and only its leverage changes. Burns from msg.sender, mints the same
    ///         number of target turbos to `to`. Moving to a higher financing level (more leverage) pays the holder
    ///         the difference; moving to a lower one (less leverage) takes it from msg.sender. No DEX trade.
    /// @param maxUsdgIn Most USDG msg.sender agrees to pay if the roll costs money.
    /// @param minUsdgOut Least USDG `to` must receive if the roll pays out (0 to accept paying).
    /// @return usdgOut USDG paid to `to`.
    /// @return usdgIn USDG taken from msg.sender.
    function roll(
        uint256 fromId,
        uint256 toId,
        uint256 turbosIn,
        uint256 maxUsdgIn,
        uint256 minUsdgOut,
        address to
    ) external returns (uint256 usdgOut, uint256 usdgIn);

    /// @return usdgOut USDG a roll would pay out right now.
    /// @return usdgIn USDG a roll would cost right now.
    /// @return fee USDG fee included in either.
    /// @return reason Why the roll is not possible right now, or "" if it is.
    function quoteRoll(uint256 fromId, uint256 toId, uint256 turbosIn)
        external
        view
        returns (uint256 usdgOut, uint256 usdgIn, uint256 fee, string memory reason);
}
