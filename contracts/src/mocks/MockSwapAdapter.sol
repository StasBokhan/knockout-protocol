// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {IPriceFeed} from "../interfaces/IPriceFeed.sol";

interface IMintable {
    function mint(address to, uint256 amount) external;
}

/// @title MockSwapAdapter
/// @notice A fake DEX for local runs and tests. It fills every order at the oracle price, moved by
///         `deviationBps` (to simulate a DEX that drifts from the oracle) plus a `spreadBps` execution cost.
///         Output tokens are minted, so it only works with the mintable mock tokens.
contract MockSwapAdapter is ISwapAdapter, Ownable {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;
    int256 internal constant BPS_SIGNED = 10_000;

    IPriceFeed public immutable oracle;
    address public immutable usdg;
    uint256 internal immutable _usdgScale;

    uint256 public spreadBps;
    int256 public deviationBps;

    error UnsupportedPair(address tokenIn, address tokenOut);
    error TooMuchIn(uint256 amountIn, uint256 maxAmountIn);
    error TooLittleOut(uint256 amountOut, uint256 minAmountOut);
    error InvalidParams();

    constructor(IPriceFeed oracle_, address usdg_, uint256 spreadBps_) Ownable(msg.sender) {
        oracle = oracle_;
        usdg = usdg_;
        _usdgScale = 10 ** (18 - IERC20Metadata(usdg_).decimals());
        spreadBps = spreadBps_;
    }

    function setSpreadBps(uint256 bps) external onlyOwner {
        if (bps >= BPS) revert InvalidParams();
        spreadBps = bps;
    }

    function setDeviationBps(int256 bps) external onlyOwner {
        if (bps <= -BPS_SIGNED || bps >= BPS_SIGNED) revert InvalidParams();
        deviationBps = bps;
    }

    /// @notice Mid price of the fake DEX (USD per token, 1e18).
    function dexPrice(address stock) public view returns (uint256) {
        (uint256 p,) = oracle.getPrice(stock);
        // forge-lint: disable-next-line(unsafe-typecast)
        return p * uint256(BPS_SIGNED + deviationBps) / BPS; // |deviationBps| < BPS, so the sum is positive
    }

    function buyExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        address recipient
    ) external returns (uint256 amountIn) {
        if (tokenIn != usdg || tokenOut == usdg) {
            revert UnsupportedPair(tokenIn, tokenOut);
        }
        uint256 px = dexPrice(tokenOut) * (BPS + spreadBps) / BPS;
        amountIn = Math.mulDiv(amountOut, px, 1e18 * _usdgScale, Math.Rounding.Ceil);
        if (amountIn > maxAmountIn) revert TooMuchIn(amountIn, maxAmountIn);
        IERC20(usdg).safeTransferFrom(msg.sender, address(this), amountIn);
        IMintable(tokenOut).mint(recipient, amountOut);
    }

    function sellExactIn(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256 amountOut) {
        if (tokenOut != usdg || tokenIn == usdg) {
            revert UnsupportedPair(tokenIn, tokenOut);
        }
        uint256 px = dexPrice(tokenIn) * (BPS - spreadBps) / BPS;
        amountOut = Math.mulDiv(amountIn, px, 1e18 * _usdgScale);
        if (amountOut < minAmountOut) revert TooLittleOut(amountOut, minAmountOut);
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        IMintable(usdg).mint(recipient, amountOut);
    }
}
