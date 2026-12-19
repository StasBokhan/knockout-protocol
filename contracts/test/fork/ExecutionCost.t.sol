// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RobinhoodMainnet as RH} from "../../script/RobinhoodMainnet.sol";
import {ChainlinkPriceFeed, AggregatorV3Interface} from "../../src/oracles/ChainlinkPriceFeed.sol";
import {UniswapV4Adapter, IPoolManager, PoolKey} from "../../src/swap/UniswapV4Adapter.sol";

/// @notice Research on a mainnet fork: what does it cost to open and close a SPY position, per pool and routed?
///         Each leg runs against the live pool state (the market re-levels between open and close), so a round
///         trip is `paid on the buy - received on the sell` and does not depend on a reference price.
///         Run with: RH_RESEARCH=1 RH_RPC_URL=https://rpc.mainnet.chain.robinhood.com forge test --mc ExecutionCost -vv
contract ExecutionCostForkTest is Test {
    bool internal forked;
    uint256 internal oracle;

    function setUp() public {
        string memory rpc = vm.envOr("RH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        forked = true;
        ChainlinkPriceFeed feed = new ChainlinkPriceFeed(address(this), AggregatorV3Interface(address(0)), 0);
        feed.setFeed(RH.SPY, AggregatorV3Interface(RH.RHSPY_USD_FEED), 100e18, 5_000e18, true);
        (oracle,) = feed.getPrice(RH.SPY);
    }

    /// @dev The full cost table takes a few minutes of RPC reads; it runs only with RH_RESEARCH=1.
    function test_Fork_ExecutionCostByPoolAndSize() public {
        if (!forked || !vm.envOr("RH_RESEARCH", false)) vm.skip(true);
        console2.log("oracle price (cents)", oracle / 1e16);
        uint256[6] memory sizes = [uint256(1e18), 5e18, 15e18, 40e18, 100e18, 250e18];
        string[4] memory names =
            ["0.35% pool only  ", "0.0625% pool only", "0.0125% pool only", "routed, 3 pools  "];
        for (uint256 k; k < names.length; k++) {
            for (uint256 i; i < sizes.length; i++) {
                (bool ok, uint256 paid, uint256 got, uint256 gasBuy) = _roundTrip(k, sizes[i]);
                if (!ok) {
                    console2.log(
                        string.concat(names[k], " | ", vm.toString(sizes[i] / 1e18), " SPY | cannot fill")
                    );
                    continue;
                }
                uint256 fair = sizes[i] * oracle / 1e30; // USDG at the oracle price
                // forge-lint: disable-next-line(unsafe-typecast)
                int256 cost = (int256(paid) - int256(got)) * 100_000 / int256(fair); // tenths of a bp
                console2.log(
                    string.concat(
                        names[k],
                        " | ",
                        vm.toString(sizes[i] / 1e18),
                        " SPY | round trip ",
                        _tenths(cost),
                        " bps | buy gas ",
                        vm.toString(gasBuy)
                    )
                );
            }
        }
    }

    /// @notice The router never does worse than the best single pool by more than rounding, at any size.
    function test_Fork_RoutedNeverWorseThanBestPool() public {
        if (!forked) vm.skip(true);
        uint256[5] memory sizes = [uint256(0.3e18), 3e18, 20e18, 60e18, 150e18];
        for (uint256 i; i < sizes.length; i++) {
            uint256 bestBuy = type(uint256).max;
            uint256 bestSell;
            for (uint256 k; k < 3; k++) {
                (uint256 paid, uint256 got) = _legs(k, sizes[i]);
                if (paid < bestBuy) bestBuy = paid;
                if (got > bestSell) bestSell = got;
            }
            (uint256 routedPaid, uint256 routedGot) = _legs(3, sizes[i]);
            assertLe(routedPaid, bestBuy + bestBuy / 100_000, "routed buy costs more than the best pool");
            assertGe(routedGot, bestSell - bestSell / 100_000, "routed sell returns less than the best pool");
        }
    }

    // ---------------------------------------------------------------- helpers

    function _dex(uint256 config) internal returns (UniswapV4Adapter dex) {
        dex = new UniswapV4Adapter(IPoolManager(RH.POOL_MANAGER), address(this));
        PoolKey[3] memory keys = [
            _key(RH.SPY_USDG_FEE, RH.SPY_USDG_TICK_SPACING),
            _key(RH.SPY_USDG_005_FEE, RH.SPY_USDG_005_TICK_SPACING),
            _key(RH.SPY_USDG_001_FEE, RH.SPY_USDG_001_TICK_SPACING)
        ];
        if (config < 3) {
            dex.setPool(keys[config]);
        } else {
            dex.setRoute(
                RH.spyUsdgPools(),
                RH.SPY_ROUTE_MIN_CHUNK_SPY,
                RH.SPY_ROUTE_MIN_CHUNK_USDG,
                RH.SPY_ROUTE_MAX_CHUNKS
            );
        }
        IERC20(RH.USDG).approve(address(dex), type(uint256).max);
        IERC20(RH.SPY).approve(address(dex), type(uint256).max);
    }

    function _key(uint24 fee, int24 tickSpacing) internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: RH.SPY, currency1: RH.USDG, fee: fee, tickSpacing: tickSpacing, hooks: address(0)
        });
    }

    /// @dev Buy `size` SPY exact-out and, from the same starting state, sell `size` SPY exact-in.
    function _legs(uint256 config, uint256 size) internal returns (uint256 paid, uint256 got) {
        bool ok;
        (ok, paid, got,) = _roundTrip(config, size);
        assertTrue(ok, "cannot fill");
    }

    function _roundTrip(uint256 config, uint256 size)
        internal
        returns (bool ok, uint256 paid, uint256 got, uint256 gasBuy)
    {
        uint256 snap = vm.snapshotState();
        UniswapV4Adapter dex = _dex(config);
        deal(RH.USDG, address(this), 10_000_000e6);
        uint256 gasBefore = gasleft();
        try dex.buyExactOut(RH.USDG, RH.SPY, size, type(uint128).max, address(this)) returns (
            uint256 amountIn
        ) {
            gasBuy = gasBefore - gasleft();
            paid = amountIn;
            ok = true;
        } catch {}
        vm.revertToState(snap);
        if (!ok) return (false, 0, 0, 0);

        snap = vm.snapshotState();
        dex = _dex(config);
        deal(RH.SPY, address(this), size);
        try dex.sellExactIn(RH.SPY, RH.USDG, size, 0, address(this)) returns (uint256 amountOut) {
            got = amountOut;
        } catch {
            ok = false;
        }
        vm.revertToState(snap);
    }

    function _tenths(int256 x) internal pure returns (string memory) {
        string memory sign = x < 0 ? "-" : "";
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 a = uint256(x < 0 ? -x : x);
        return string.concat(sign, vm.toString(a / 10), ".", vm.toString(a % 10));
    }
}
