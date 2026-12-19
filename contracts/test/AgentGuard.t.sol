// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {BaseTest} from "./Base.t.sol";
import {AgentGuard} from "../src/AgentGuard.sol";

contract AgentGuardTest is BaseTest {
    // ------------------------------------------------------------- happy path

    function test_AgentOpensWithinLimits() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);

        // 50 USDG - 0.3% fee = 49.85 USDG at $200 per turbo = 0.24925 turbo
        assertEq(turbos, 0.24925e18);
        assertEq(_turboBalance(SPY_LONG_3X), turbos);
        assertEq(usdg.balanceOf(address(guard)), GUARD_FUNDS - 50e6);
        assertEq(guard.costBasis(SPY_LONG_3X), 50e6);
        assertEq(guard.spentToday(agent), 50e6);
        assertEq(guard.remainingToday(agent), 50e6);
    }

    function test_AgentClosesWithProfitWhenPriceRises() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        oracle.setPrice(address(spy), 660e18); // +10% -> turbo $200 -> $260 (+30%)

        vm.prank(agent);
        uint256 out = guard.closeTurbo(SPY_LONG_3X, turbos, 0);

        assertGt(out, 64e6);
        assertLt(out, 65e6);
        assertEq(guard.costBasis(SPY_LONG_3X), 0);
        assertEq(_turboBalance(SPY_LONG_3X), 0);
    }

    function test_ShortTurboGainsWhenPriceFalls() public {
        uint256 turbos = _open(SPY_SHORT_3X, 50e6);
        oracle.setPrice(address(spy), 540e18); // -10% -> turbo $200 -> $260

        vm.prank(agent);
        uint256 out = guard.closeTurbo(SPY_SHORT_3X, turbos, 0);
        assertGt(out, 64e6);
    }

    function test_PartialCloseReducesCostBasisProRata() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        vm.prank(agent);
        guard.closeTurbo(SPY_LONG_3X, turbos / 2, 0);
        assertEq(guard.costBasis(SPY_LONG_3X), 25e6);
    }

    // ----------------------------------------------------------------- limits

    function test_RevertWhen_CallerIsNotAgent() public {
        vm.prank(stranger);
        vm.expectRevert(AgentGuard.NotAgent.selector);
        guard.openTurbo(SPY_LONG_3X, 10e6, 0);
    }

    function test_RevertWhen_AmountIsZero() public {
        vm.prank(agent);
        vm.expectRevert(AgentGuard.ZeroAmount.selector);
        guard.openTurbo(SPY_LONG_3X, 0, 0);
    }

    function test_RevertWhen_ExceedsPerTrade() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsPerTrade.selector, 51e6, MAX_PER_TRADE));
        guard.openTurbo(SPY_LONG_3X, 51e6, 0);
    }

    function test_RevertWhen_ExceedsDailyLimit() public {
        _open(SPY_LONG_3X, 50e6);
        _open(NVDA_LONG_3X, 50e6);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsDailyLimit.selector, 1e6, 0));
        guard.openTurbo(SPY_LONG_3X, 1e6, 0);
    }

    function test_ClosingDoesNotRefundTheDailyLimit() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        vm.prank(agent);
        guard.closeTurbo(SPY_LONG_3X, turbos, 0);
        // churning open/close cannot be used to bypass the cap
        assertEq(guard.remainingToday(agent), 50e6);
    }

    function test_DailyLimitResetsOnNextUtcDay() public {
        _open(SPY_LONG_3X, 50e6);
        _open(SPY_LONG_3X, 50e6);
        vm.warp((block.timestamp / 1 days + 1) * 1 days);
        assertEq(guard.remainingToday(agent), DAILY_LIMIT);
        _open(SPY_LONG_3X, 50e6);
    }

    function test_RevertWhen_LeverageTooHigh() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.LeverageTooHigh.selector, 100_000, 50_000));
        guard.openTurbo(SPY_LONG_10X, 10e6, 0);
    }

    function test_RevertWhen_UnderlyingNotAllowed() public {
        vm.prank(owner);
        guard.setUnderlyingAllowed(address(nvda), false);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.UnderlyingNotAllowed.selector, address(nvda)));
        guard.openTurbo(NVDA_LONG_3X, 10e6, 0);
    }

    function test_RevertWhen_AgentExpired() public {
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        vm.expectRevert(AgentGuard.AgentExpired.selector);
        guard.openTurbo(SPY_LONG_3X, 10e6, 0);
    }

    function test_RevertWhen_Revoked() public {
        vm.prank(owner);
        guard.revokeAgent(agent);
        vm.prank(agent);
        vm.expectRevert(AgentGuard.NotAgent.selector);
        guard.openTurbo(SPY_LONG_3X, 10e6, 0);
    }

    function test_PauseBlocksAgentButNotOwner() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        vm.prank(owner);
        guard.setPaused(true);

        vm.startPrank(agent);
        vm.expectRevert(AgentGuard.GuardPaused.selector);
        guard.openTurbo(SPY_LONG_3X, 10e6, 0);
        vm.expectRevert(AgentGuard.GuardPaused.selector);
        guard.closeTurbo(SPY_LONG_3X, turbos, 0);
        vm.stopPrank();

        vm.prank(owner);
        uint256 out = guard.ownerClose(SPY_LONG_3X, turbos, 0);
        assertGt(out, 0);
    }

    function test_RevertWhen_CloseNotAllowed() public {
        vm.prank(owner);
        guard.setAgent(agent, _policy(50_000, false));
        uint256 turbos = _open(SPY_LONG_3X, 50e6);

        vm.prank(agent);
        vm.expectRevert(AgentGuard.CloseNotAllowed.selector);
        guard.closeTurbo(SPY_LONG_3X, turbos, 0);
    }

    function test_RevertWhen_PolicyInvalid() public {
        AgentGuard.Policy memory p = _policy(50_000, true);
        vm.startPrank(owner);

        p.expiresAt = uint64(block.timestamp);
        vm.expectRevert(AgentGuard.InvalidPolicy.selector);
        guard.setAgent(agent, p);

        p = _policy(9_999, true); // below 1x
        vm.expectRevert(AgentGuard.InvalidPolicy.selector);
        guard.setAgent(agent, p);

        p = _policy(50_000, true);
        p.maxPerTrade = p.dailyLimit + 1;
        vm.expectRevert(AgentGuard.InvalidPolicy.selector);
        guard.setAgent(agent, p);

        vm.stopPrank();
    }

    // ------------------------------------------------------- custody & owner

    function test_AgentCannotWithdraw() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, agent));
        guard.withdraw(address(usdg), 1, agent);
    }

    function test_AgentCannotMoveTurbos() public {
        _open(SPY_LONG_3X, 50e6);
        IERC20 turbo = IERC20(engine.getSeries(SPY_LONG_3X).turbo);
        uint256 bal = turbo.balanceOf(address(guard));

        vm.prank(agent);
        vm.expectRevert();
        bool moved = turbo.transferFrom(address(guard), agent, bal);
        moved; // unreachable: the call reverts
    }

    function test_OwnerWithdrawsEverything() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        address turbo = engine.getSeries(SPY_LONG_3X).turbo;

        vm.startPrank(owner);
        guard.withdraw(address(usdg), usdg.balanceOf(address(guard)), owner);
        guard.withdraw(turbo, turbos, owner);
        vm.stopPrank();

        assertEq(usdg.balanceOf(owner), GUARD_FUNDS - 50e6);
        assertEq(IERC20(turbo).balanceOf(owner), turbos);
    }

    function test_RenounceOwnershipIsDisabled() public {
        vm.prank(owner);
        vm.expectRevert(AgentGuard.RenounceDisabled.selector);
        guard.renounceOwnership();
    }

    function test_FactoryTracksGuards() public view {
        address[] memory guards = factory.guardsOf(owner);
        assertEq(guards.length, 1);
        assertEq(guards[0], address(guard));
        assertEq(guard.owner(), owner);
    }

    // ------------------------------------------------------------- knock-out

    function test_KnockOutLosesAtMostThePremium() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        oracle.setPrice(address(spy), 415e18); // below barrier 420

        assertTrue(engine.getSeries(SPY_LONG_3X).knockedOut);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.SeriesNotTradable.selector, SPY_LONG_3X));
        guard.openTurbo(SPY_LONG_3X, 10e6, 0);

        vm.prank(agent);
        uint256 residual = guard.closeTurbo(SPY_LONG_3X, turbos, 0); // $15 per turbo left
        assertGt(residual, 3.7e6);
        assertLt(residual, 3.8e6);
        assertGe(usdg.balanceOf(address(guard)), GUARD_FUNDS - 50e6);
    }

    function test_GapThroughFinancingLevelLosesExactlyThePremium() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        oracle.setPrice(address(spy), 300e18); // gap far below F = 400

        vm.prank(agent);
        uint256 residual = guard.closeTurbo(SPY_LONG_3X, turbos, 0);
        assertEq(residual, 0);
        assertEq(usdg.balanceOf(address(guard)), GUARD_FUNDS - 50e6);
    }

    /// @notice Whatever the agent tries and wherever the price goes, one day can cost at most the daily limit.
    function testFuzz_DailyLossNeverExceedsLimit(
        uint256 a1,
        uint256 a2,
        uint256 a3,
        uint256 a4,
        uint256 crash
    ) public {
        uint256[4] memory amounts = [a1, a2, a3, a4];
        for (uint256 i; i < 4; ++i) {
            uint256 amount = bound(amounts[i], 1, MAX_PER_TRADE);
            vm.prank(agent);
            try guard.openTurbo(i % 2 == 0 ? SPY_LONG_3X : SPY_SHORT_3X, amount, 0) {} catch {}
        }

        oracle.setPrice(address(spy), bound(crash, 1e18, 2_000e18));

        for (uint256 id = 0; id < 4; ++id) {
            uint256 bal = _turboBalance(id);
            if (bal > 0) {
                vm.prank(agent);
                guard.closeTurbo(id, bal, 0);
            }
        }

        assertGe(usdg.balanceOf(address(guard)) + DAILY_LIMIT, GUARD_FUNDS);
    }

    // ------------------------------------------------------------- checkOpen

    function test_CheckOpenExplainsDecisions() public {
        (bool ok, string memory reason) = guard.checkOpen(agent, SPY_LONG_3X, 50e6);
        assertTrue(ok);
        assertEq(reason, "");

        (ok, reason) = guard.checkOpen(stranger, SPY_LONG_3X, 50e6);
        assertFalse(ok);
        assertEq(reason, "address is not an authorized agent");

        (ok, reason) = guard.checkOpen(agent, SPY_LONG_10X, 10e6);
        assertEq(reason, "leverage is above the agent's maximum");

        (ok, reason) = guard.checkOpen(agent, SPY_LONG_3X, 60e6);
        assertEq(reason, "amount exceeds the per-trade limit");

        _open(SPY_LONG_3X, 50e6);
        _open(SPY_LONG_3X, 50e6);
        (ok, reason) = guard.checkOpen(agent, SPY_LONG_3X, 1e6);
        assertEq(reason, "amount exceeds the remaining daily limit");
    }

    // ------------------------------------------------------------------ roll

    function test_Roll_ToMoreLeveragePaysIntoTheGuard() public {
        vm.prank(owner);
        guard.setAgent(agent, _policy(100_000, true));
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        uint256 spent = guard.spentToday(agent);
        uint256 cashBefore = usdg.balanceOf(address(guard));

        vm.prank(agent);
        (uint256 usdgOut, uint256 usdgIn) = guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);

        assertGt(usdgOut, 0);
        assertEq(usdgIn, 0);
        assertEq(usdg.balanceOf(address(guard)) - cashBefore, usdgOut, "the payout stays in the guard");
        assertEq(_turboBalance(SPY_LONG_3X), 0);
        assertEq(_turboBalance(SPY_LONG_10X), turbos);
        assertEq(guard.spentToday(agent), spent, "receiving USDG spends nothing");
        assertEq(guard.costBasis(SPY_LONG_3X), 0);
        assertEq(
            guard.costBasis(SPY_LONG_10X), 50e6 - usdgOut, "basis follows the position, net of the payout"
        );
    }

    function test_Roll_ToLessLeverageCountsAgainstTheLimits() public {
        vm.prank(owner);
        guard.setAgent(agent, _policy(100_000, true));
        uint256 turbos = _open(SPY_LONG_10X, 50e6);
        _open(SPY_LONG_3X, 30e6); // 20 USDG left for today
        uint256 part = turbos / 8;
        (, uint256 cost,, string memory reason) = engine.quoteRoll(SPY_LONG_10X, SPY_LONG_3X, part);
        assertEq(reason, "");
        assertLt(cost, 20e6);

        vm.startPrank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsPerTrade.selector, 51e6, 50e6));
        guard.rollTurbo(SPY_LONG_10X, SPY_LONG_3X, part, 51e6, 0);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.ExceedsDailyLimit.selector, 25e6, 20e6));
        guard.rollTurbo(SPY_LONG_10X, SPY_LONG_3X, part, 25e6, 0);
        (, uint256 paid) = guard.rollTurbo(SPY_LONG_10X, SPY_LONG_3X, part, cost, 0);
        vm.stopPrank();

        assertEq(paid, cost);
        assertEq(guard.spentToday(agent), 80e6 + cost, "a paid roll uses the daily limit");
        assertEq(usdg.allowance(address(guard), address(engine)), 0, "no leftover approval");
        assertEq(_turboBalance(SPY_LONG_10X), turbos - part);
    }

    function test_Roll_TargetMustPassTheOpenChecks() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.LeverageTooHigh.selector, 100_000, 50_000));
        guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);

        engine.setActive(SPY_LONG_10X, false);
        vm.prank(owner);
        guard.setAgent(agent, _policy(100_000, true));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentGuard.SeriesNotTradable.selector, SPY_LONG_10X));
        guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);
    }

    function test_Roll_NeedsClosePermissionAndAnUnpausedGuard() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        vm.prank(owner);
        guard.setAgent(agent, _policy(100_000, false));
        vm.prank(agent);
        vm.expectRevert(AgentGuard.CloseNotAllowed.selector);
        guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);

        vm.startPrank(owner);
        guard.setAgent(agent, _policy(100_000, true));
        guard.setPaused(true);
        vm.stopPrank();
        vm.prank(agent);
        vm.expectRevert(AgentGuard.GuardPaused.selector);
        guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);

        vm.prank(stranger);
        vm.expectRevert(AgentGuard.GuardPaused.selector);
        guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);
    }

    function test_CheckRollExplainsDecisions() public {
        uint256 turbos = _open(SPY_LONG_3X, 50e6);
        (bool ok, string memory reason) = guard.checkRoll(agent, SPY_LONG_3X, SPY_LONG_10X, turbos, 0);
        assertFalse(ok);
        assertEq(reason, "leverage is above the agent's maximum");

        vm.prank(owner);
        guard.setAgent(agent, _policy(100_000, true));
        (ok, reason) = guard.checkRoll(agent, SPY_LONG_3X, SPY_LONG_10X, turbos, 0);
        assertTrue(ok);
        assertEq(reason, "");

        (ok, reason) = guard.checkRoll(agent, SPY_LONG_3X, SPY_LONG_10X, turbos + 1, 0);
        assertEq(reason, "guard holds fewer turbos of the source series");
        (ok, reason) = guard.checkRoll(agent, SPY_LONG_3X, NVDA_LONG_3X, turbos, 0);
        assertEq(reason, "engine: series are not interchangeable");
        (ok, reason) = guard.checkRoll(agent, SPY_LONG_3X, SPY_LONG_10X, turbos, 60e6);
        assertEq(reason, "amount exceeds the per-trade limit");

        vm.prank(agent);
        guard.rollTurbo(SPY_LONG_3X, SPY_LONG_10X, turbos, 0, 0);
        (ok, reason) = guard.checkRoll(agent, SPY_LONG_10X, SPY_LONG_3X, turbos, 1e6);
        assertEq(reason, "roll costs more than maxUsdgIn");

        vm.prank(owner);
        guard.setAgent(agent, _policy(100_000, false));
        (ok, reason) = guard.checkRoll(agent, SPY_LONG_10X, SPY_LONG_3X, turbos, 1e6);
        assertEq(reason, "agent may not close or roll positions");
    }

    function test_LeverageView() public view {
        assertEq(guard.leverageBps(SPY_LONG_3X), 30_000);
        assertEq(guard.leverageBps(SPY_LONG_10X), 100_000);
        assertEq(guard.leverageBps(SPY_SHORT_3X), 30_000);
    }
}
