// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IPriceFeed} from "../../src/interfaces/IPriceFeed.sol";
import {PoolKey, SwapParams} from "../../src/swap/UniswapV4Adapter.sol";

interface IPoolManagerDemo {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData)
        external
        returns (int256);
    function sync(address currency) external;
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// @title ForkDemoMarket
/// @notice FORK DEMO ONLY. Never deploy on a live network.
///         Lets a demo move the SPY market on a local fork of Robinhood Chain mainnet. The real Chainlink price
///         is scaled by `factor`, and every move also trades each real Uniswap v4 SPY/USDG pool the protocol
///         routes through to the same price, with this contract's own inventory. Oracle and pools stay together,
///         so the engine's price bands accept the fills exactly as they would after a real market move.
contract ForkDemoMarket is IPriceFeed, Ownable {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6)); // Uniswap v4 PoolManager storage layout

    IPriceFeed public immutable chainlink;
    IPoolManagerDemo public immutable poolManager;
    address public immutable stock; // currency0 of the pools (SPY)
    address public immutable usdg; // currency1 of the pools

    PoolKey[] internal _keys;

    /// @notice Multiplier on the Chainlink price, 1e18 = unchanged.
    uint256 public factor = 1e18;
    uint256 public lastMove;

    event Moved(int256 bps, uint256 newPrice);

    error MoveTooLarge();
    error NotPoolManager();
    error InvalidPools();

    constructor(IPriceFeed chainlink_, IPoolManagerDemo poolManager_, PoolKey[] memory keys)
        Ownable(msg.sender)
    {
        if (keys.length == 0) revert InvalidPools();
        chainlink = chainlink_;
        poolManager = poolManager_;
        stock = keys[0].currency0;
        usdg = keys[0].currency1;
        for (uint256 i; i < keys.length; i++) {
            if (keys[i].currency0 != stock || keys[i].currency1 != usdg) revert InvalidPools();
            _keys.push(keys[i]);
        }
    }

    // ----------------------------------------------------------------- IPriceFeed

    function getPrice(address asset) external view returns (uint256 price, uint256 updatedAt) {
        return _price(asset);
    }

    function isPaused(address asset) external view returns (bool) {
        return chainlink.isPaused(asset);
    }

    // ------------------------------------------------------------------ controls

    /// @notice Moves SPY by `bps` (+300 = +3%, -600 = -6%) on the oracle and in the pools.
    function move(int256 bps) external onlyOwner {
        if (bps <= -5_000 || bps >= 5_000) revert MoveTooLarge();
        // forge-lint: disable-next-line(unsafe-typecast)
        factor = factor * uint256(10_000 + bps) / 10_000; // |bps| < 5000
        _sync();
        emit Moved(bps, _spot());
    }

    /// @notice Back to the real Chainlink price, with the pools aligned to it.
    function reset() external onlyOwner {
        factor = 1e18;
        _sync();
        emit Moved(0, _spot());
    }

    /// @notice Aligns the pools to the current demo price without moving it (also refreshes the timestamp).
    function align() external onlyOwner {
        _sync();
    }

    /// @notice Mid price of the deepest pool, USD per stock token (1e18).
    function poolPrice() external view returns (uint256) {
        return _midPrice(_keys[0]);
    }

    /// @notice Mid prices of all pools, in the order they were given.
    function poolPrices() external view returns (uint256[] memory prices) {
        prices = new uint256[](_keys.length);
        for (uint256 i; i < _keys.length; i++) {
            prices[i] = _midPrice(_keys[i]);
        }
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        uint160 target = abi.decode(data, (uint160));
        for (uint256 i; i < _keys.length; i++) {
            _moveTo(_keys[i], target);
        }
        return "";
    }

    // ----------------------------------------------------------------- internals

    /// @dev Trades one pool until its mid price equals `target`, paying from inventory.
    function _moveTo(PoolKey storage key, uint160 target) internal {
        uint160 current = _sqrtPriceX96(key);
        if (target == current) return;
        bool zeroForOne = target < current; // price down: sell stock into the pool
        (address tokenIn, address tokenOut) = zeroForOne ? (stock, usdg) : (usdg, stock);
        uint256 inventory = IERC20(tokenIn).balanceOf(address(this));
        int256 delta = poolManager.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne, amountSpecified: -inventory.toInt256(), sqrtPriceLimitX96: target
            }),
            ""
        );
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount0 = int128(delta >> 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        int128 amount1 = int128(delta);
        (int128 dIn, int128 dOut) = zeroForOne ? (amount0, amount1) : (amount1, amount0);

        poolManager.sync(tokenIn);
        IERC20(tokenIn).safeTransfer(address(poolManager), SafeCast.toUint256(-int256(dIn)));
        poolManager.settle();
        poolManager.take(tokenOut, address(this), SafeCast.toUint256(int256(dOut)));
    }

    function _price(address asset) internal view returns (uint256 price, uint256 updatedAt) {
        (price, updatedAt) = chainlink.getPrice(asset);
        if (asset != stock) return (price, updatedAt);
        price = price * factor / 1e18;
        updatedAt = Math.max(updatedAt, lastMove);
    }

    function _spot() internal view returns (uint256 price) {
        (price,) = _price(stock);
    }

    /// @dev Trades every pool until its mid price equals the demo oracle price.
    function _sync() internal {
        lastMove = block.timestamp;
        // currency0 = stock (18 decimals), currency1 = USDG (6 decimals): sqrtPrice = sqrt(usdg units per stock unit)
        uint160 target = Math.sqrt(Math.mulDiv(_spot(), 1 << 192, 1e30)).toUint160();
        poolManager.unlock(abi.encode(target));
    }

    function _midPrice(PoolKey storage key) internal view returns (uint256) {
        uint256 sqrtPriceX96 = _sqrtPriceX96(key);
        return Math.mulDiv(sqrtPriceX96 * sqrtPriceX96, 1e30, 1 << 192);
    }

    function _sqrtPriceX96(PoolKey storage key) internal view returns (uint160) {
        bytes32 stateSlot = keccak256(abi.encodePacked(keccak256(abi.encode(key)), POOLS_SLOT));
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160(uint256(poolManager.extsload(stateSlot))); // slot0: sqrtPriceX96 in the lowest 160 bits
    }
}
