// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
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
    function extsload(bytes32 slot) external view returns (bytes32 value);
}

/// @title UniswapV4Adapter
/// @notice ISwapAdapter that routes every order across a curated set of hookless Uniswap v4 pools for the pair.
///         The order is cut into chunks. Each chunk goes to the pool that pays the most at the margin after fees,
///         and stops early if that pool's price reaches the next-best pool's, so cheap pools fill first and the
///         pools' marginal prices meet as the order grows. All swaps run inside one unlock and settle net: one
///         transfer in from the payer, one transfer out to the recipient.
///
///         On Robinhood Chain SPY/USDG trades in three useful hookless pools with fees of 0.35%, 0.0625% and
///         0.0125%; routing across them cuts the cost of a typical trade several times over the deepest pool alone.
/// @dev Tokens move from the payer straight into the PoolManager inside the unlock callback, so the adapter never
///      holds balances. `quote` simulates a route and reverts with the result, for off-chain callers (eth_call).
contract UniswapV4Adapter is ISwapAdapter, Ownable2Step {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using SafeCast for int256;

    uint160 internal constant MIN_SQRT_PRICE = 4_295_128_739;
    uint160 internal constant MAX_SQRT_PRICE =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342;
    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6)); // v4-core PoolManager: mapping(PoolId => Pool.State)
    uint256 internal constant LIQUIDITY_OFFSET = 3; // Pool.State: slot0, feeGrowth0, feeGrowth1, liquidity
    uint256 internal constant PIPS = 1_000_000;
    /// @dev Pools whose marginal prices are within 1 bp of each other count as level (scores are square roots).
    uint256 internal constant LEVEL_TOLERANCE = 20_000;

    uint256 public constant MAX_POOLS = 4;
    uint256 public constant MAX_CHUNKS = 16;

    IPoolManager public immutable poolManager;

    struct Route {
        PoolKey[] pools;
        uint128 minChunk0; // smallest chunk when the order's specified amount is in currency0
        uint128 minChunk1; // smallest chunk when it is in currency1
        uint8 maxChunks;
    }

    mapping(bytes32 pairId => Route) internal _routes;

    struct Order {
        address payer;
        address recipient;
        address tokenIn;
        address tokenOut;
        bool exactIn;
        uint256 amount; // exact input or exact output
        uint256 limit; // min output or max input
        bool quoteOnly;
    }

    /// @dev A pool's marginal state for one swap direction.
    struct Mark {
        uint256 index;
        uint256 sqrtPrice;
        uint256 rootKeep; // sqrt((1 - fee) * 2^64), fee including the protocol fee
        uint256 score; // output per unit of input at the margin, after fees (square-root scale)
    }

    event RouteSet(
        address indexed currency0,
        address indexed currency1,
        uint256 pools,
        uint128 minChunk0,
        uint128 minChunk1,
        uint8 maxChunks
    );

    error InvalidPool();
    error InvalidRoute();
    error PoolNotSet(address tokenIn, address tokenOut);
    error NotPoolManager();
    error TooMuchIn(uint256 amountIn, uint256 maxAmountIn);
    error TooLittleOut(uint256 amountOut, uint256 minAmountOut);
    error PartialFill(uint256 filled, uint256 wanted);
    error NoLiquidity();
    error QuoteResult(uint256 amountIn, uint256 amountOut);

    constructor(IPoolManager poolManager_, address owner_) Ownable(owner_) {
        poolManager = poolManager_;
    }

    // ------------------------------------------------------------------ admin

    /// @notice Sets the pools a pair is routed through. All pools must share currency0/currency1 and be hookless with
    ///         a static fee, so the marginal price after fees can be read from storage.
    /// @param minChunk0 Smallest chunk for orders specified in currency0 (for SPY/USDG: SPY units).
    /// @param minChunk1 Smallest chunk for orders specified in currency1 (USDG units).
    /// @param maxChunks Most chunks an order is cut into; more chunks route closer to optimal and cost more gas.
    function setRoute(PoolKey[] calldata pools, uint128 minChunk0, uint128 minChunk1, uint8 maxChunks)
        external
        onlyOwner
    {
        if (pools.length == 0 || pools.length > MAX_POOLS) revert InvalidRoute();
        if (minChunk0 == 0 || minChunk1 == 0 || maxChunks == 0 || maxChunks > MAX_CHUNKS) {
            revert InvalidRoute();
        }
        (address c0, address c1) = (pools[0].currency0, pools[0].currency1);
        Route storage r = _routes[_pairId(c0, c1)];
        delete r.pools;
        for (uint256 i; i < pools.length; i++) {
            PoolKey calldata k = pools[i];
            _checkPool(k);
            if (k.currency0 != c0 || k.currency1 != c1) revert InvalidRoute();
            for (uint256 j; j < i; j++) {
                if (_poolId(pools[j]) == _poolId(k)) revert InvalidRoute();
            }
            r.pools.push(k);
        }
        (r.minChunk0, r.minChunk1, r.maxChunks) = (minChunk0, minChunk1, maxChunks);
        emit RouteSet(c0, c1, pools.length, minChunk0, minChunk1, maxChunks);
    }

    /// @notice Routes every order for the pair to one pool, in one swap.
    function setPool(PoolKey calldata key) external onlyOwner {
        _checkPool(key);
        Route storage r = _routes[_pairId(key.currency0, key.currency1)];
        delete r.pools;
        r.pools.push(key);
        (r.minChunk0, r.minChunk1, r.maxChunks) = (type(uint128).max, type(uint128).max, 1);
        emit RouteSet(key.currency0, key.currency1, 1, type(uint128).max, type(uint128).max, 1);
    }

    function routeFor(address tokenA, address tokenB) external view returns (Route memory route) {
        (address c0, address c1) = _sort(tokenA, tokenB);
        route = _routes[_pairId(c0, c1)];
        if (route.pools.length == 0) revert PoolNotSet(tokenA, tokenB);
    }

    // ------------------------------------------------------------------ swaps

    function buyExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        address recipient
    ) external returns (uint256 amountIn) {
        Order memory o = _order(tokenIn, tokenOut, false, amountOut, maxAmountIn, recipient, false);
        amountIn = abi.decode(poolManager.unlock(abi.encode(o)), (uint256));
    }

    function sellExactIn(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256 amountOut) {
        Order memory o = _order(tokenIn, tokenOut, true, amountIn, minAmountOut, recipient, false);
        amountOut = abi.decode(poolManager.unlock(abi.encode(o)), (uint256));
    }

    /// @notice What a routed order would pay and receive right now. Not a view: call it with eth_call.
    ///         An exact-output quote that cannot be filled in full returns the partial amounts.
    function quote(address tokenIn, address tokenOut, bool exactIn, uint256 amount)
        external
        returns (uint256 amountIn, uint256 amountOut)
    {
        Order memory o = _order(tokenIn, tokenOut, exactIn, amount, 0, address(0), true);
        try poolManager.unlock(abi.encode(o)) {
            revert InvalidRoute(); // unreachable: the quote callback always reverts
        } catch (bytes memory reason) {
            // forge-lint: disable-next-line(unsafe-typecast)
            if (reason.length != 68 || bytes4(reason) != QuoteResult.selector) {
                assembly ("memory-safe") {
                    revert(add(reason, 32), mload(reason))
                }
            }
            assembly ("memory-safe") {
                amountIn := mload(add(reason, 36))
                amountOut := mload(add(reason, 68))
            }
        }
    }

    /// @notice Called by the PoolManager while it is unlocked: route the chunks, then settle the net amounts.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        Order memory o = abi.decode(data, (Order));
        (address c0, address c1) = _sort(o.tokenIn, o.tokenOut);
        Route storage r = _routes[_pairId(c0, c1)];
        if (r.pools.length == 0) revert PoolNotSet(o.tokenIn, o.tokenOut);

        (uint256 amountIn, uint256 amountOut) = _route(r, o, o.tokenIn == c0);
        if (o.quoteOnly) revert QuoteResult(amountIn, amountOut);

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

    // -------------------------------------------------------------- internals

    function _order(
        address tokenIn,
        address tokenOut,
        bool exactIn,
        uint256 amount,
        uint256 limit,
        address recipient,
        bool quoteOnly
    ) internal view returns (Order memory) {
        return Order({
            payer: msg.sender,
            recipient: recipient,
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            exactIn: exactIn,
            amount: amount,
            limit: limit,
            quoteOnly: quoteOnly
        });
    }

    /// @dev Water-filling. Each chunk goes to the best pool, with a price limit at the level where the next-best pool
    ///      would take over. A chunk that stops at that limit leaves the two pools level, and the rest of it goes out
    ///      in the next step. A pool that cannot fill a chunk without a limit is out of liquidity and is dropped.
    function _route(Route storage r, Order memory o, bool zeroForOne)
        internal
        returns (uint256 totalIn, uint256 totalOut)
    {
        uint256 n = r.pools.length;
        bool[] memory dropped = new bool[](n);
        uint256 chunks = 1;
        if (n > 1) {
            bool inCurrency0 = (o.exactIn == zeroForOne); // the specified amount's token is currency0
            uint256 minChunk = inCurrency0 ? r.minChunk0 : r.minChunk1;
            chunks = Math.min(r.maxChunks, Math.max(1, o.amount / minChunk));
        }
        uint256 chunk = Math.ceilDiv(o.amount, chunks);
        uint256 remaining = o.amount;
        // Every step fills a chunk, drops a pool, or levels two pools (after which the next step fills a chunk).
        for (uint256 steps = 2 * (chunks + n); remaining > 0; steps--) {
            if (steps == 0) revert NoLiquidity();
            (uint256 amountIn, uint256 amountOut) =
                _step(r, zeroForOne, o.exactIn, Math.min(chunk, remaining), dropped);
            totalIn += amountIn;
            totalOut += amountOut;
            remaining -= o.exactIn ? amountIn : amountOut;
        }
    }

    function _step(Route storage r, bool zeroForOne, bool exactIn, uint256 size, bool[] memory dropped)
        internal
        returns (uint256 amountIn, uint256 amountOut)
    {
        (Mark memory best, Mark memory next) = _rank(r, zeroForOne, dropped);
        uint160 priceLimit = _priceLimit(best, next, zeroForOne);
        (amountIn, amountOut) = _swap(r.pools[best.index], zeroForOne, exactIn, size, priceLimit);
        if ((exactIn ? amountIn : amountOut) < size && priceLimit == _extremeLimit(zeroForOne)) {
            dropped[best.index] = true;
        }
    }

    /// @dev The best and second-best usable pools for this direction. `next.score` is 0 if there is no second pool.
    function _rank(Route storage r, bool zeroForOne, bool[] memory dropped)
        internal
        view
        returns (Mark memory best, Mark memory next)
    {
        for (uint256 i; i < r.pools.length; i++) {
            if (dropped[i]) continue;
            Mark memory m = _mark(r.pools[i], zeroForOne);
            if (m.score == 0) continue;
            m.index = i;
            if (m.score > best.score) (next, best) = (best, m);
            else if (m.score > next.score) next = m;
        }
        if (best.score == 0) revert NoLiquidity();
    }

    /// @dev Marginal output per unit of input after fees is price * keep (selling currency0) or keep / price (selling
    ///      currency1), with price = sqrtPrice^2 and keep = 1 - fee. Scores compare square roots of those, which keeps
    ///      full precision at any price without overflow: sqrtPrice * sqrt(keep) or sqrt(keep) / sqrtPrice.
    ///      Uninitialized pools and pools without in-range liquidity score 0.
    function _mark(PoolKey storage key, bool zeroForOne) internal view returns (Mark memory m) {
        bytes32 stateSlot = keccak256(abi.encodePacked(_poolId(key), POOLS_SLOT));
        uint256 slot0 = uint256(poolManager.extsload(stateSlot));
        m.sqrtPrice = slot0 & type(uint160).max;
        if (m.sqrtPrice == 0) return m;
        if (
            uint256(poolManager.extsload(bytes32(uint256(stateSlot) + LIQUIDITY_OFFSET))) & type(uint128).max
                == 0
        ) {
            return m;
        }
        uint256 protocolFees = (slot0 >> 184) & 0xFFFFFF;
        uint256 protocolFee = zeroForOne ? protocolFees & 0xFFF : protocolFees >> 12;
        uint256 lpFee = (slot0 >> 208) & 0xFFFFFF;
        uint256 fee = protocolFee + lpFee - protocolFee * lpFee / PIPS; // v4-core ProtocolFeeLibrary.calculateSwapFee
        m.rootKeep = Math.sqrt((PIPS - fee) << 64);
        m.score = zeroForOne ? m.sqrtPrice * m.rootKeep : Math.mulDiv(m.rootKeep, 1 << 200, m.sqrtPrice);
    }

    /// @dev The price at which `best` would pay exactly what `next` pays now, or the extreme limit if the pools are
    ///      already level or there is no second pool.
    function _priceLimit(Mark memory best, Mark memory next, bool zeroForOne)
        internal
        pure
        returns (uint160)
    {
        if (next.score == 0 || best.score - best.score / LEVEL_TOLERANCE <= next.score) {
            return _extremeLimit(zeroForOne);
        }
        // Selling currency0 lowers the price: stop where sqrtPrice * rootKeep(best) == next.score.
        // Selling currency1 raises it: stop where rootKeep(best) * 2^200 / sqrtPrice == next.score.
        uint256 limit = zeroForOne
            ? next.score / best.rootKeep
            : Math.mulDiv(best.rootKeep, 1 << 200, next.score, Math.Rounding.Ceil);
        bool valid = zeroForOne
            ? limit < best.sqrtPrice && limit > MIN_SQRT_PRICE
            : limit > best.sqrtPrice && limit < MAX_SQRT_PRICE;
        // forge-lint: disable-next-line(unsafe-typecast)
        return valid ? uint160(limit) : _extremeLimit(zeroForOne); // valid limits are below MAX_SQRT_PRICE
    }

    function _extremeLimit(bool zeroForOne) internal pure returns (uint160) {
        return zeroForOne ? MIN_SQRT_PRICE + 1 : MAX_SQRT_PRICE - 1;
    }

    function _swap(PoolKey storage key, bool zeroForOne, bool exactIn, uint256 amount, uint160 priceLimit)
        internal
        returns (uint256 amountIn, uint256 amountOut)
    {
        int256 specified = amount.toInt256();
        int256 delta = poolManager.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: exactIn ? -specified : specified,
                sqrtPriceLimitX96: priceLimit
            }),
            ""
        );
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount0 = int128(delta >> 128); // upper half, sign-extended by the arithmetic shift
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount1 = int128(delta); // lower half
        (int128 deltaIn, int128 deltaOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);
        if (deltaIn > 0 || deltaOut < 0) revert InvalidPool();
        amountIn = (-int256(deltaIn)).toUint256();
        amountOut = int256(deltaOut).toUint256();
    }

    function _checkPool(PoolKey calldata key) internal pure {
        // A fee of 100% or more is either invalid or the dynamic-fee flag (0x800000); hooks could change the swap.
        if (key.currency0 == address(0) || key.currency0 >= key.currency1) revert InvalidPool();
        if (key.hooks != address(0) || key.fee >= PIPS || key.tickSpacing <= 0) revert InvalidPool();
    }

    function _poolId(PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    function _sort(address a, address b) internal pure returns (address, address) {
        return a < b ? (a, b) : (b, a);
    }

    function _pairId(address currency0, address currency1) internal pure returns (bytes32) {
        return keccak256(abi.encode(currency0, currency1));
    }
}
