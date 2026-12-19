// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";

/// @dev Minimal Uniswap v4 types, ABI-compatible with v4-core (Currency and IHooks are addresses).
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified; // < 0: exact input, > 0: exact output
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    /// @return swapDelta BalanceDelta packed as int256: amount0 in the upper 128 bits, amount1 in the lower.
    ///         Negative amounts are owed by the caller, positive amounts are owed to the caller.
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256 swapDelta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

/// @title UniswapV4Adapter
/// @notice ISwapAdapter that trades single-hop through a curated Uniswap v4 pool per token pair.
///         On Robinhood Chain the SPY/USDG pool is (SPY, USDG, fee 3000, tickSpacing 60, no hooks),
///         pool id 0xfe2a80bb5618fd14984b92ca6d45bf5ba67443ddb1435e28b2e48df2fc1526cd.
/// @dev Tokens are pulled from the caller straight into the PoolManager inside the unlock callback, so the
///      adapter never holds balances. Only ERC-20 pairs are supported (no native ETH).
contract UniswapV4Adapter is ISwapAdapter, Ownable2Step {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using SafeCast for int256;

    uint160 internal constant MIN_SQRT_PRICE_PLUS_ONE = 4_295_128_740;
    uint160 internal constant MAX_SQRT_PRICE_MINUS_ONE =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_341;

    IPoolManager public immutable poolManager;

    mapping(bytes32 pairId => PoolKey) internal _pools;

    struct Order {
        address payer;
        address recipient;
        address tokenIn;
        address tokenOut;
        bool exactIn;
        uint256 amount; // exact input or exact output
        uint256 limit; // min output or max input
    }

    event PoolSet(
        address indexed currency0, address indexed currency1, uint24 fee, int24 tickSpacing, address hooks
    );

    error InvalidPool();
    error PoolNotSet(address tokenIn, address tokenOut);
    error NotPoolManager();
    error TooMuchIn(uint256 amountIn, uint256 maxAmountIn);
    error TooLittleOut(uint256 amountOut, uint256 minAmountOut);
    error PartialFill(uint256 filled, uint256 wanted);

    constructor(IPoolManager poolManager_, address owner_) Ownable(owner_) {
        poolManager = poolManager_;
    }

    function setPool(PoolKey calldata key) external onlyOwner {
        if (key.currency0 == address(0) || key.currency0 >= key.currency1 || key.tickSpacing <= 0) {
            revert InvalidPool();
        }
        _pools[_pairId(key.currency0, key.currency1)] = key;
        emit PoolSet(key.currency0, key.currency1, key.fee, key.tickSpacing, key.hooks);
    }

    function poolFor(address tokenA, address tokenB) public view returns (PoolKey memory key) {
        (address c0, address c1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        key = _pools[_pairId(c0, c1)];
        if (key.currency0 == address(0)) revert PoolNotSet(tokenA, tokenB);
    }

    function buyExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        address recipient
    ) external returns (uint256 amountIn) {
        Order memory o = Order({
            payer: msg.sender,
            recipient: recipient,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            exactIn: false,
            amount: amountOut,
            limit: maxAmountIn
        });
        amountIn = abi.decode(poolManager.unlock(abi.encode(o)), (uint256));
    }

    function sellExactIn(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256 amountOut) {
        Order memory o = Order({
            payer: msg.sender,
            recipient: recipient,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            exactIn: true,
            amount: amountIn,
            limit: minAmountOut
        });
        amountOut = abi.decode(poolManager.unlock(abi.encode(o)), (uint256));
    }

    /// @notice Called by the PoolManager while it is unlocked: swap, pay the input, take the output.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        Order memory o = abi.decode(data, (Order));
        PoolKey memory key = poolFor(o.tokenIn, o.tokenOut);
        bool zeroForOne = o.tokenIn == key.currency0;

        int256 specified = o.amount.toInt256();
        int256 delta = poolManager.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: o.exactIn ? -specified : specified,
                sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE_PLUS_ONE : MAX_SQRT_PRICE_MINUS_ONE
            }),
            ""
        );

        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount0 = int128(delta >> 128); // upper half, sign-extended by the arithmetic shift
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount1 = int128(delta); // lower half
        (int128 deltaIn, int128 deltaOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (deltaIn > 0 || deltaOut < 0) revert InvalidPool();
        uint256 amountIn = (-int256(deltaIn)).toUint256();
        uint256 amountOut = int256(deltaOut).toUint256();

        if (o.exactIn) {
            if (amountIn != o.amount) revert PartialFill(amountIn, o.amount);
            if (amountOut < o.limit) revert TooLittleOut(amountOut, o.limit);
        } else {
            if (amountOut != o.amount) revert PartialFill(amountOut, o.amount);
            if (amountIn > o.limit) revert TooMuchIn(amountIn, o.limit);
        }

        poolManager.sync(o.tokenIn);
        IERC20(o.tokenIn).safeTransferFrom(o.payer, address(poolManager), amountIn);
        poolManager.settle();
        poolManager.take(o.tokenOut, o.recipient, amountOut);

        return abi.encode(o.exactIn ? amountOut : amountIn);
    }

    function _pairId(address currency0, address currency1) internal pure returns (bytes32) {
        return keccak256(abi.encode(currency0, currency1));
    }
}
