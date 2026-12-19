// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RobinhoodMainnet as RH} from "../../script/RobinhoodMainnet.sol";
import {ChainlinkPriceFeed, AggregatorV3Interface} from "../../src/oracles/ChainlinkPriceFeed.sol";
import {UniswapV4Adapter, IPoolManager, PoolKey} from "../../src/swap/UniswapV4Adapter.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";
import {TurboEngine, ILendingVault} from "../../src/core/TurboEngine.sol";

/// @notice Runs against a fork of Robinhood Chain mainnet: real SPY token, real USDG, the three real Uniswap v4
///         SPY/USDG pools the adapter routes across and the real Chainlink RHSPY/USD feed.
///         Skipped unless RH_RPC_URL is set, e.g. RH_RPC_URL=https://rpc.mainnet.chain.robinhood.com
contract RobinhoodForkTest is Test {
    bool internal forked;

    function setUp() public {
        string memory rpc = vm.envOr("RH_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        uint256 blockNumber = vm.envOr("RH_FORK_BLOCK", uint256(0));
        if (blockNumber == 0) vm.createSelectFork(rpc);
        else vm.createSelectFork(rpc, blockNumber);
        forked = true;
    }

    modifier onlyFork() {
        if (!forked) vm.skip(true);
        _;
    }

    // ---------------------------------------------------------------- oracle

    function test_Fork_ChainlinkReadsRhSpy() public onlyFork {
        ChainlinkPriceFeed feed = _feed();
        (uint256 price, uint256 updatedAt) = feed.getPrice(RH.SPY);
        emit log_named_decimal_uint("RHSPY/USD (token price, incl. multiplier)", price, 18);
        emit log_named_uint("seconds since last update", block.timestamp - updatedAt);
        assertGt(price, 300e18);
        assertLt(price, 3_000e18);
        assertFalse(feed.isPaused(RH.SPY), "issuer oracle pause flag");
    }

    /// @notice The feed's first rounds (June 2026) were 18-decimal answers under an 8-decimal feed.
    ///         The sanity band turns that into a revert instead of a 10^10 price error.
    function test_Fork_SanityBandRejectsMisScaledAnswer() public onlyFork {
        ChainlinkPriceFeed feed = _feed();
        _mockFeedAnswer(int256(742.44e18));
        vm.expectRevert(
            abi.encodeWithSelector(
                ChainlinkPriceFeed.PriceOutOfBounds.selector, RH.SPY, uint256(742.44e18) * 1e10
            )
        );
        feed.getPrice(RH.SPY);
    }

    // ------------------------------------------------------------------- dex

    function test_Fork_UniswapV4RoundTripOnSpyUsdg() public onlyFork {
        UniswapV4Adapter dex = _dex();
        deal(RH.USDG, address(this), 5_000e6);
        IERC20(RH.USDG).approve(address(dex), type(uint256).max);

        uint256 paid = dex.buyExactOut(RH.USDG, RH.SPY, 1e18, 2_000e6, address(this));
        assertEq(IERC20(RH.SPY).balanceOf(address(this)), 1e18, "exact output");
        (uint256 oraclePrice,) = _feed().getPrice(RH.SPY);
        emit log_named_decimal_uint("paid for 1 SPY", paid, 6);
        assertApproxEqRel(paid * 1e12, oraclePrice, 0.02e18, "within 2% of the oracle");

        IERC20(RH.SPY).approve(address(dex), 1e18);
        uint256 got = dex.sellExactIn(RH.SPY, RH.USDG, 1e18, 0, address(this));
        emit log_named_decimal_uint("got for 1 SPY", got, 6);
        assertLt(got, paid);
        assertGt(got, paid * 9_990 / 10_000, "routed round trip under 0.1%");

        vm.expectPartialRevert(UniswapV4Adapter.TooMuchIn.selector);
        dex.buyExactOut(RH.USDG, RH.SPY, 1e18, 100e6, address(this));

        vm.expectRevert(UniswapV4Adapter.NotPoolManager.selector);
        dex.unlockCallback("");
    }

    function test_Fork_RouterQuoteMatchesExecution() public onlyFork {
        UniswapV4Adapter dex = _dex();
        deal(RH.USDG, address(this), 100_000e6);
        IERC20(RH.USDG).approve(address(dex), type(uint256).max);
        IERC20(RH.SPY).approve(address(dex), type(uint256).max);

        (uint256 quotedIn, uint256 quotedOut) = dex.quote(RH.USDG, RH.SPY, false, 12e18);
        assertEq(quotedOut, 12e18);
        uint256 paid = dex.buyExactOut(RH.USDG, RH.SPY, 12e18, quotedIn, address(this));
        assertEq(paid, quotedIn, "exact-out quote is exact");

        (uint256 sellIn, uint256 sellOut) = dex.quote(RH.SPY, RH.USDG, true, 12e18);
        assertEq(sellIn, 12e18);
        uint256 got = dex.sellExactIn(RH.SPY, RH.USDG, 12e18, sellOut, address(this));
        assertEq(got, sellOut, "exact-in quote is exact");
    }

    function test_Fork_RouteAcceptsOnlyHooklessStaticFeePools() public onlyFork {
        UniswapV4Adapter dex = new UniswapV4Adapter(IPoolManager(RH.POOL_MANAGER), address(this));
        PoolKey[] memory pools = RH.spyUsdgPools();

        pools[1].hooks = address(0xA0E8);
        vm.expectRevert(UniswapV4Adapter.InvalidPool.selector);
        dex.setRoute(pools, 1e18, 500e6, 8);

        pools = RH.spyUsdgPools();
        pools[2].fee = 0x800000; // dynamic-fee flag
        vm.expectRevert(UniswapV4Adapter.InvalidPool.selector);
        dex.setRoute(pools, 1e18, 500e6, 8);

        pools = RH.spyUsdgPools();
        pools[2] = pools[0];
        vm.expectRevert(UniswapV4Adapter.InvalidRoute.selector);
        dex.setRoute(pools, 1e18, 500e6, 8); // duplicate pool

        pools = RH.spyUsdgPools();
        vm.expectRevert(UniswapV4Adapter.InvalidRoute.selector);
        dex.setRoute(pools, 1e18, 500e6, 17); // too many chunks

        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        dex.setRoute(pools, 1e18, 500e6, 8);

        dex.setRoute(pools, 1e18, 500e6, 8);
        UniswapV4Adapter.Route memory route = dex.routeFor(RH.USDG, RH.SPY);
        assertEq(route.pools.length, 3);
        assertEq(route.maxChunks, 8);
    }

    // ---------------------------------------------------------------- engine

    function test_Fork_TurboLifecycleOnRealSpy() public onlyFork {
        ChainlinkPriceFeed feed = _feed();
        LPVault vault = new LPVault(IERC20(RH.USDG), address(this), type(uint256).max, 9_000);
        TurboEngine engine =
            new TurboEngine(IERC20(RH.USDG), ILendingVault(address(vault)), feed, _dex(), address(this));
        vault.setEngine(ILendingEngine(address(engine)));
        engine.setMarketHours(0, 0, true); // the fork may run while the US market is closed
        // Cost and bands leave room for the weekend gap between the pools and Friday's oracle close.
        engine.setMarket(RH.SPY, 7 days, 100, 150, 400, 1_000e18);
        (uint256 spot,) = feed.getPrice(RH.SPY);
        uint256 f = spot * 9 / 10; // 10x
        uint256 id = engine.createSeries(RH.SPY, f, f * 105 / 100, 0.07e18);

        address lp = makeAddr("lp");
        deal(RH.USDG, lp, 200_000e6);
        vm.startPrank(lp);
        IERC20(RH.USDG).approve(address(vault), type(uint256).max);
        vault.deposit(200_000e6, lp);
        vm.stopPrank();

        address alice = makeAddr("alice");
        deal(RH.USDG, alice, 1_000e6);
        vm.prank(alice);
        IERC20(RH.USDG).approve(address(engine), type(uint256).max);

        (uint256 quoted,) = engine.quoteMint(id, 1_000e6);
        vm.prank(alice);
        uint256 turbos = engine.mint(id, 1_000e6, quoted, alice);
        uint256 paid = 1_000e6 - IERC20(RH.USDG).balanceOf(alice);
        emit log_named_decimal_uint("turbos = SPY held by the engine", turbos, 18);
        emit log_named_decimal_uint("USDG paid incl. fee (rest refunded)", paid, 6);
        emit log_named_decimal_uint("USDG lent by the vault", engine.totalDebt(), 6);
        assertEq(turbos, quoted, "quote is exact");
        assertEq(IERC20(RH.SPY).balanceOf(address(engine)), turbos, "backed by real SPY");

        vm.prank(alice);
        uint256 out = engine.redeem(id, turbos / 2, 0, alice);
        emit log_named_decimal_uint("USDG for closing half", out, 6);
        assertGt(out, paid * 40 / 100);

        // Knock-out: the oracle reports a price under the barrier; the engine sells real SPY into the pool.
        (, uint256 barrier) = engine.levels(id);
        _mockFeedAnswer(int256((barrier - 1e18) / 1e10));
        assertTrue(vault.lossPending());
        engine.knockOut(id);
        assertEq(IERC20(RH.SPY).balanceOf(address(engine)), 0);
        assertEq(engine.totalDebt(), 0);
        assertGe(vault.totalAssets(), 200_000e6, "LPs repaid in full");

        IERC20 turbo = IERC20(engine.getSeries(id).turbo);
        uint256 rest = turbo.balanceOf(alice);
        vm.prank(alice);
        uint256 residual = engine.redeem(id, rest, 0, alice);
        emit log_named_decimal_uint("residual paid after knock-out", residual, 6);
        assertEq(turbo.totalSupply(), 0);
    }

    function test_Fork_RollChangesLeverageWithoutTouchingThePools() public onlyFork {
        ChainlinkPriceFeed feed = _feed();
        LPVault vault = new LPVault(IERC20(RH.USDG), address(this), type(uint256).max, 9_000);
        TurboEngine engine =
            new TurboEngine(IERC20(RH.USDG), ILendingVault(address(vault)), feed, _dex(), address(this));
        vault.setEngine(ILendingEngine(address(engine)));
        engine.setMarketHours(0, 0, true);
        engine.setMarket(RH.SPY, 7 days, 100, 150, 400, 1_000e18);
        (uint256 spot,) = feed.getPrice(RH.SPY);
        uint256 tenX = engine.createSeries(RH.SPY, spot * 9 / 10, spot * 9 / 10 * 105 / 100, 0.07e18);
        uint256 fiveX = engine.createSeries(RH.SPY, spot * 4 / 5, spot * 4 / 5 * 105 / 100, 0.07e18);

        deal(RH.USDG, address(this), 300_000e6);
        IERC20(RH.USDG).approve(address(vault), type(uint256).max);
        vault.deposit(200_000e6, address(this));
        IERC20(RH.USDG).approve(address(engine), type(uint256).max);
        uint256 turbos = engine.mint(tenX, 1_000e6, 0, address(this));

        uint256 poolBalance = IERC20(RH.SPY).balanceOf(RH.POOL_MANAGER);
        (, uint256 cost, uint256 fee,) = engine.quoteRoll(tenX, fiveX, turbos);
        (, uint256 usdgIn) = engine.roll(tenX, fiveX, turbos, cost, 0, address(this));
        emit log_named_decimal_uint("USDG to move 10x -> 5x", usdgIn, 6);
        emit log_named_decimal_uint("of which fee", fee, 6);
        assertEq(usdgIn, cost);
        assertEq(IERC20(RH.SPY).balanceOf(RH.POOL_MANAGER), poolBalance, "no SPY moved through the pools");
        assertEq(IERC20(RH.SPY).balanceOf(address(engine)), turbos);
        assertEq(engine.totalDebt(), engine.debtOf(fiveX));
    }

    // --------------------------------------------------------------- helpers

    function _feed() internal returns (ChainlinkPriceFeed feed) {
        feed = new ChainlinkPriceFeed(address(this), AggregatorV3Interface(address(0)), 0);
        feed.setFeed(RH.SPY, AggregatorV3Interface(RH.RHSPY_USD_FEED), 100e18, 5_000e18, true);
    }

    /// @dev The production route: all three hookless SPY/USDG pools.
    function _dex() internal returns (UniswapV4Adapter dex) {
        dex = new UniswapV4Adapter(IPoolManager(RH.POOL_MANAGER), address(this));
        dex.setRoute(
            RH.spyUsdgPools(),
            RH.SPY_ROUTE_MIN_CHUNK_SPY,
            RH.SPY_ROUTE_MIN_CHUNK_USDG,
            RH.SPY_ROUTE_MAX_CHUNKS
        );
    }

    function _mockFeedAnswer(int256 answer) internal {
        vm.mockCall(
            RH.RHSPY_USD_FEED,
            abi.encodeWithSelector(AggregatorV3Interface.latestRoundData.selector),
            abi.encode(uint80(1), answer, block.timestamp, block.timestamp, uint80(1))
        );
    }
}
