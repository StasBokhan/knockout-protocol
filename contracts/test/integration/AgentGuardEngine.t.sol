// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CoreBase} from "../core/CoreBase.t.sol";
import {AgentGuard} from "../../src/AgentGuard.sol";
import {AgentGuardFactory} from "../../src/AgentGuardFactory.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";

/// @notice The agent layer on top of the real engine: refunds, engine reasons and knock-outs.
contract AgentGuardEngineTest is CoreBase {
    AgentGuard internal guard;
    address internal agent = makeAddr("agent");

    function setUp() public override {
        super.setUp();
        guard = new AgentGuardFactory().createGuard(ITurboEngine(address(engine)));
        guard.setUnderlyingAllowed(address(spy), true);
        guard.setAgent(
            agent,
            AgentGuard.Policy({
                expiresAt: uint64(block.timestamp + 30 days),
                maxLeverageBps: 50_000,
                canClose: true,
                maxPerTrade: 50e6,
                dailyLimit: 100e6
            })
        );
        usdg.mint(address(guard), 1_000e6);
    }

    function test_Open_BooksWhatTheEngineActuallyTook() public {
        dex.setSpreadBps(10); // cheaper fill than budgeted: the engine refunds the difference
        vm.prank(agent);
        uint256 turbos = guard.openTurbo(SPY_3X, 50e6, 0);

        uint256 paid = 1_000e6 - usdg.balanceOf(address(guard));
        assertLt(paid, 50e6);
        assertEq(guard.spentToday(agent), paid);
        assertEq(guard.remainingToday(agent), 100e6 - paid);
        assertEq(guard.costBasis(SPY_3X), paid);
        assertEq(_turbo(SPY_3X).balanceOf(address(guard)), turbos);
        assertEq(usdg.allowance(address(guard), address(engine)), 0, "no leftover approval");
    }

    function test_CheckOpen_SurfacesEngineReasons() public {
        vm.prank(guardian);
        engine.setMarketPaused(address(spy), true);
        (bool ok, string memory why) = guard.checkOpen(agent, SPY_3X, 10e6);
        assertFalse(ok);
        assertEq(why, "engine: market is paused");

        engine.setMarketPaused(address(spy), false);
        oracle.setPriceAt(address(spy), 600e18, block.timestamp - 2 days);
        (ok, why) = guard.checkOpen(agent, SPY_3X, 10e6);
        assertEq(why, "engine: oracle price is stale");
    }

    function test_DailyLimitHoldsAgainstTheRealEngine() public {
        vm.startPrank(agent);
        guard.openTurbo(SPY_3X, 50e6, 0);
        guard.openTurbo(SPY_3X, 50e6, 0);
        vm.expectPartialRevert(AgentGuard.ExceedsDailyLimit.selector);
        guard.openTurbo(SPY_3X, 1e6, 0);
        vm.stopPrank();
    }

    function test_CloseAfterKnockOut_ReturnsResidualAndCapsLoss() public {
        vm.prank(agent);
        guard.openTurbo(SPY_3X, 50e6, 0);
        _setPrice(415e18);

        uint256 turbos = _turbo(SPY_3X).balanceOf(address(guard));
        vm.prank(agent);
        uint256 out = guard.closeTurbo(SPY_3X, turbos, 0);
        assertGt(out, 0);
        assertLt(out, 50e6 / 5);
        assertGt(usdg.balanceOf(address(guard)), 950e6, "loss never exceeds the premium");
        assertEq(guard.costBasis(SPY_3X), 0);
    }
}
