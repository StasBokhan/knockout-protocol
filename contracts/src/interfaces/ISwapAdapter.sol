// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title ISwapAdapter
/// @notice Executes the engine's stock-token trades on a DEX.
/// @dev The adapter pulls `tokenIn` from msg.sender with transferFrom, so the caller approves at least the
///      maximum input beforehand and should reset the approval afterwards. Output goes to `recipient`.
interface ISwapAdapter {
    /// @notice Buys exactly `amountOut` of `tokenOut`, paying at most `maxAmountIn` of `tokenIn`.
    /// @return amountIn The `tokenIn` actually paid.
    function buyExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        address recipient
    ) external returns (uint256 amountIn);

    /// @notice Sells exactly `amountIn` of `tokenIn` for at least `minAmountOut` of `tokenOut`.
    /// @return amountOut The `tokenOut` actually received by `recipient`.
    function sellExactIn(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256 amountOut);
}
