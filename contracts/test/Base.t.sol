// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {AgentGuard} from "../src/AgentGuard.sol";
import {AgentGuardFactory} from "../src/AgentGuardFactory.sol";
import {MockTurboEngine} from "../src/mocks/MockTurboEngine.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";
import {MockUSDG, MockStockToken} from "../src/mocks/MockTokens.sol";

/// @dev Shared fixture: SPY at $600, NVDA at $180, four series, one guard with one agent.
abstract contract BaseTest is Test {
    MockUSDG internal usdg;
    MockOracle internal oracle;
    MockStockToken internal spy;
    MockStockToken internal nvda;
    MockTurboEngine internal engine;
    AgentGuardFactory internal factory;
    AgentGuard internal guard;

    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant SPY_LONG_3X = 0; // F = 400, B = 420
    uint256 internal constant SPY_LONG_10X = 1; // F = 540, B = 567
    uint256 internal constant NVDA_LONG_3X = 2; // F = 120, B = 126
    uint256 internal constant SPY_SHORT_3X = 3; // F = 800, B = 760

    uint256 internal constant GUARD_FUNDS = 1_000e6;
    uint128 internal constant MAX_PER_TRADE = 50e6;
    uint128 internal constant DAILY_LIMIT = 100e6;

    function setUp() public virtual {
        vm.warp(1_767_225_600); // 2026-01-01 00:00 UTC, a clean day boundary

        usdg = new MockUSDG();
        oracle = new MockOracle();
        spy = new MockStockToken("SPDR S&P 500 ETF (mock)", "SPY");
        nvda = new MockStockToken("NVIDIA (mock)", "NVDA");
        oracle.setPrice(address(spy), 600e18);
        oracle.setPrice(address(nvda), 180e18);

        engine = new MockTurboEngine(usdg, oracle);
        engine.createSeries(address(spy), true, 1e18, 400e18, 420e18, 0.07e18);
        engine.createSeries(address(spy), true, 1e18, 540e18, 567e18, 0.07e18);
        engine.createSeries(address(nvda), true, 1e18, 120e18, 126e18, 0.07e18);
        engine.createSeries(address(spy), false, 1e18, 800e18, 760e18, 0.07e18);
        usdg.mint(address(engine), 1_000_000e6);

        factory = new AgentGuardFactory();
        vm.prank(owner);
        guard = factory.createGuard(engine);

        vm.startPrank(owner);
        guard.setUnderlyingAllowed(address(spy), true);
        guard.setUnderlyingAllowed(address(nvda), true);
        guard.setAgent(agent, _policy(50_000, true));
        vm.stopPrank();

        usdg.mint(address(guard), GUARD_FUNDS);
    }

    function _policy(uint32 maxLeverageBps, bool canClose) internal view returns (AgentGuard.Policy memory) {
        return AgentGuard.Policy({
            expiresAt: uint64(block.timestamp + 30 days),
            maxLeverageBps: maxLeverageBps,
            canClose: canClose,
            maxPerTrade: MAX_PER_TRADE,
            dailyLimit: DAILY_LIMIT
        });
    }

    function _open(uint256 seriesId, uint256 amount) internal returns (uint256) {
        vm.prank(agent);
        return guard.openTurbo(seriesId, amount, 0);
    }

    function _turboBalance(uint256 seriesId) internal view returns (uint256) {
        return MockStockToken(engine.getSeries(seriesId).turbo).balanceOf(address(guard));
    }
}
