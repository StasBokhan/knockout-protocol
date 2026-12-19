// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {CoreBase} from "./CoreBase.t.sol";
import {TurboEngine} from "../../src/core/TurboEngine.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";
import {ISwapAdapter} from "../../src/interfaces/ISwapAdapter.sol";
import {MockStockToken} from "../../src/mocks/MockTokens.sol";

/// @notice Rolling between series: the stock stays, only the debt difference changes hands, no DEX trade.
contract RollTest is CoreBase {
    uint256 internal constant SPY_2X = 2; // F 300 / B 315 at spot 600

    function setUp() public override {
        super.setUp();
        engine.createSeries(address(spy), 300e18, 315e18, 0.07e18);
    }

    // ------------------------------------------------------------- economics

    function test_Roll_ToMoreLeveragePaysOutTheExtraLoan() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        uint256 idleBefore = vault.idle();
        uint256 aliceBefore = usdg.balanceOf(alice);
        uint256 stockBefore = spy.balanceOf(address(engine));
        uint256 feesBefore = engine.insuranceFund() + engine.treasury();

        uint256 repay = _debt(units, 400e18);
        uint256 borrow = _debt(units, 540e18);
        uint256 fee = _fee(units, 600e18);
        _expectNoDexTrade();
        vm.prank(alice);
        (uint256 usdgOut, uint256 usdgIn) = engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);

        assertEq(usdgOut, borrow - repay - fee, "pays out the debt difference less one fee");
        assertEq(usdgIn, 0);
        assertEq(usdg.balanceOf(alice) - aliceBefore, usdgOut);
        assertEq(_turbo(SPY_3X).balanceOf(alice), 0);
        assertEq(_turbo(SPY_10X).balanceOf(alice), units, "same size in the underlying");
        assertEq(idleBefore - vault.idle(), borrow - repay, "the vault lends the difference");
        assertEq(engine.debtOf(SPY_3X), 0);
        assertEq(engine.debtOf(SPY_10X), borrow);
        assertEq(spy.balanceOf(address(engine)), stockBefore, "the stock never moves");
        assertEq(engine.marketOf(address(spy)).openInterest, units);
        assertEq(engine.insuranceFund() + engine.treasury() - feesBefore, fee, "one fee on the notional");
    }

    function test_Roll_ToLessLeverageTakesTheRepayment() public {
        uint256 units = _mint(alice, SPY_10X, 1_000e6);
        uint256 idleBefore = vault.idle();
        uint256 aliceBefore = usdg.balanceOf(alice);

        uint256 repay = _debt(units, 540e18);
        uint256 borrow = _debt(units, 300e18);
        uint256 cost = repay - borrow + _fee(units, 600e18);
        _expectNoDexTrade();
        vm.prank(alice);
        (uint256 usdgOut, uint256 usdgIn) = engine.roll(SPY_10X, SPY_2X, units, cost, 0, alice);

        assertEq(usdgOut, 0);
        assertEq(usdgIn, cost);
        assertEq(aliceBefore - usdg.balanceOf(alice), cost);
        assertEq(vault.idle() - idleBefore, repay - borrow, "the vault is repaid the difference");
        assertEq(engine.debtOf(SPY_10X), 0);
        assertEq(engine.debtOf(SPY_2X), borrow);
        assertEq(_turbo(SPY_2X).balanceOf(alice), units);
    }

    function test_Roll_KeepsTheHoldersValueMinusTheFee() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        vm.warp(block.timestamp + 20 days); // financing accrues on both series
        _setPrice(640e18);
        (uint256 f3,) = engine.levels(SPY_3X);
        (uint256 f10,) = engine.levels(SPY_10X);
        uint256 valueBefore = Math.mulDiv(units, 640e18 - f3, 1e30);

        vm.prank(alice);
        (uint256 usdgOut,) = engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);
        uint256 valueAfter = Math.mulDiv(units, 640e18 - f10, 1e30) + usdgOut;
        assertApproxEqAbs(
            valueAfter + _fee(units, 640e18), valueBefore, 2, "value is conserved up to rounding"
        );
    }

    function test_Roll_PartialMovesOnlyThatShare() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        uint256 half = units / 2;
        vm.prank(alice);
        engine.roll(SPY_3X, SPY_10X, half, 0, 0, bob);

        assertEq(_turbo(SPY_3X).balanceOf(alice), units - half);
        assertEq(_turbo(SPY_10X).balanceOf(bob), half, "the new turbos can go to another address");
        assertEq(engine.seriesInfo(SPY_3X).units, units - half);
        assertEq(engine.seriesInfo(SPY_10X).units, half);
        assertEq(
            engine.debtOf(SPY_3X), _debt(units, 400e18) - (_debt(units, 400e18) - _debt(units - half, 400e18))
        );
        assertEq(engine.totalDebt(), engine.debtOf(SPY_3X) + engine.debtOf(SPY_10X));

        // Both halves still redeem cleanly and the vault is repaid in full.
        _redeemAll(alice, SPY_3X);
        _redeemAll(bob, SPY_10X);
        assertEq(engine.totalDebt(), 0);
        assertEq(spy.balanceOf(address(engine)), 0);
    }

    function test_Roll_QuoteIsExact() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        vm.warp(block.timestamp + 3 days);
        _setPrice(610e18);

        (uint256 qOut, uint256 qIn, uint256 qFee, string memory reason) =
            engine.quoteRoll(SPY_3X, SPY_10X, units);
        assertEq(reason, "");
        assertEq(qIn, 0);
        assertEq(qFee, _fee(units, 610e18));
        vm.prank(alice);
        (uint256 usdgOut,) = engine.roll(SPY_3X, SPY_10X, units, 0, qOut, alice);
        assertEq(usdgOut, qOut);

        (qOut, qIn,, reason) = engine.quoteRoll(SPY_10X, SPY_2X, units);
        assertEq(reason, "");
        assertEq(qOut, 0);
        vm.prank(alice);
        (, uint256 usdgIn) = engine.roll(SPY_10X, SPY_2X, units, qIn, 0, alice);
        assertEq(usdgIn, qIn);
    }

    function test_Roll_EmitsEvents() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        (uint256 qOut,,,) = engine.quoteRoll(SPY_3X, SPY_10X, units);
        uint256 repay = _debt(units, 400e18);
        uint256 borrow = _debt(units, 540e18);
        vm.expectEmit(address(engine));
        emit ITurboEngine.Rolled(SPY_3X, SPY_10X, alice, alice, units, qOut, 0);
        vm.expectEmit(address(engine));
        emit TurboEngine.RollExecuted(SPY_3X, SPY_10X, units, repay, borrow, _fee(units, 600e18));
        vm.prank(alice);
        engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);
    }

    // ---------------------------------------------------------------- limits

    function test_Roll_RespectsTheCallersLimits() public {
        uint256 units = _mint(alice, SPY_10X, 1_000e6);
        (, uint256 cost,,) = engine.quoteRoll(SPY_10X, SPY_2X, units);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.RollCostTooHigh.selector, cost, cost - 1));
        engine.roll(SPY_10X, SPY_2X, units, cost - 1, 0, alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.Slippage.selector, 0, 1));
        engine.roll(SPY_10X, SPY_2X, units, cost, 1, alice);

        engine.roll(SPY_10X, SPY_2X, units, cost, 0, alice);
        (uint256 out,,,) = engine.quoteRoll(SPY_2X, SPY_10X, units);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.Slippage.selector, out, out + 1));
        engine.roll(SPY_2X, SPY_10X, units, 0, out + 1, alice);
        vm.stopPrank();
    }

    function test_Roll_RevertsOnBadPairs() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        MockStockToken qqq = new MockStockToken("Invesco QQQ (mock)", "QQQ");
        oracle.setPrice(address(qqq), 500e18);
        engine.setMarket(address(qqq), 1 days, COST_BPS, BAND_BPS, KO_BAND_BPS, 10_000e18);
        uint256 qqqSeries = engine.createSeries(address(qqq), 300e18, 315e18, 0.07e18);

        vm.startPrank(alice);
        _expectRejected("amount is zero");
        engine.roll(SPY_3X, SPY_10X, 0, 0, 0, alice);
        _expectRejected("source and target are the same series");
        engine.roll(SPY_3X, SPY_3X, units, 0, 0, alice);
        _expectRejected("series have different underlyings");
        engine.roll(SPY_3X, qqqSeries, units, 0, 0, alice);
        _expectRejected("amount exceeds the source series' open turbos");
        engine.roll(SPY_3X, SPY_10X, units + 1, 0, 0, alice);
        vm.stopPrank();

        (,,, string memory reason) = engine.quoteRoll(SPY_3X, qqqSeries, units);
        assertEq(reason, "series have different underlyings");
        (,,, reason) = engine.quoteRoll(SPY_3X, SPY_3X, units);
        assertEq(reason, "source and target are the same series");
        (,,, reason) = engine.quoteRoll(SPY_3X, SPY_10X, units + 1);
        assertEq(reason, "amount exceeds the source series' open turbos");

        _mint(bob, SPY_3X, 1_000e6);
        vm.prank(bob);
        vm.expectRevert(); // the series has enough turbos now, but bob holds fewer than he asks to roll
        engine.roll(SPY_3X, SPY_10X, units + 1, 0, 0, bob);
    }

    function test_Roll_RevertsWhenTheSourceHasTouchedItsBarrier() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        _setPrice(410e18); // below the 3x barrier (420), above the 2x one (315)
        (,,, string memory reason) = engine.quoteRoll(SPY_3X, SPY_2X, units);
        assertEq(reason, "source series has touched its barrier and will be knocked out");
        vm.prank(alice);
        _expectRejected("source series has touched its barrier and will be knocked out");
        engine.roll(SPY_3X, SPY_2X, units, type(uint256).max, 0, alice);

        engine.knockOut(SPY_3X);
        (,,, reason) = engine.quoteRoll(SPY_3X, SPY_2X, units);
        assertEq(reason, "source series is knocked out");
    }

    function test_Roll_TargetMustBeTradableAndClearOfTheBand() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        // Barrier 594 sits exactly at the 1% band below 600: no fill confirms the oracle, so it is refused.
        uint256 tight = engine.createSeries(address(spy), 570e18, 594e18, 0.07e18);
        (,,, string memory reason) = engine.quoteRoll(SPY_3X, tight, units);
        assertEq(reason, "target barrier is too close to the price");
        vm.prank(alice);
        _expectRejected("target barrier is too close to the price");
        engine.roll(SPY_3X, tight, units, 0, 0, alice);

        engine.setActive(SPY_10X, false);
        (,,, reason) = engine.quoteRoll(SPY_3X, SPY_10X, units);
        assertEq(reason, "target series is inactive");
        vm.prank(alice);
        _expectRejected("target series is inactive");
        engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);
        engine.setActive(SPY_10X, true);

        vm.prank(guardian);
        engine.setMarketPaused(address(spy), true);
        (,,, reason) = engine.quoteRoll(SPY_3X, SPY_10X, units);
        assertEq(reason, "target market is paused");
        vm.prank(alice);
        _expectRejected("target market is paused");
        engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);
        engine.setMarketPaused(address(spy), false);

        oracle.setPriceAt(address(spy), 600e18, block.timestamp - 2 days);
        (,,, reason) = engine.quoteRoll(SPY_3X, SPY_10X, units);
        assertEq(reason, "target oracle price is stale");
    }

    function test_Roll_LeveragingUpNeedsVaultLiquidity() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        // Cap utilization at the current debt: the vault cannot lend another cent.
        uint256 debt = engine.totalDebt();
        vault.setMaxUtilizationBps(debt * 10_000 / (vault.idle() + debt));
        (,,, string memory reason) = engine.quoteRoll(SPY_3X, SPY_10X, units);
        assertEq(reason, "LP vault has not enough free liquidity");
        vm.prank(alice);
        vm.expectRevert();
        engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);
    }

    function test_Roll_DeleveragingWorksWhenTheVaultAndOpenInterestAreFull() public {
        uint256 units = _mint(alice, SPY_10X, 1_000e6);
        // forge-lint: disable-next-line(unsafe-typecast)
        engine.setMarket(address(spy), 1 days, COST_BPS, BAND_BPS, KO_BAND_BPS, uint128(units)); // cap reached
        uint256 debt = engine.totalDebt();
        vault.setMaxUtilizationBps(debt * 10_000 / (vault.idle() + debt)); // no free liquidity

        (bool mintable,) = engine.canMint(SPY_2X);
        assertFalse(mintable, "new positions are blocked");
        vm.prank(alice);
        (, uint256 usdgIn) = engine.roll(SPY_10X, SPY_2X, units, type(uint256).max, 0, alice);
        assertGt(usdgIn, 0, "but de-risking an existing one still works");
        assertEq(_turbo(SPY_2X).balanceOf(alice), units);
    }

    function test_Roll_RetiresAnEmptyInactiveSource() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        engine.setActive(SPY_3X, false);
        vm.prank(alice);
        engine.roll(SPY_3X, SPY_10X, units, 0, 0, alice);
        uint256[] memory live = engine.liveSeries();
        for (uint256 i; i < live.length; i++) {
            assertTrue(live[i] != SPY_3X, "empty inactive series leaves the live set");
        }
    }

    function testFuzz_RollThenRedeem_VaultIsAlwaysRepaid(uint256 usdgIn, uint256 newPrice, bool up) public {
        usdgIn = bound(usdgIn, 10e6, 20_000e6);
        (uint256 fromId, uint256 toId) = up ? (SPY_3X, SPY_10X) : (SPY_10X, SPY_2X);
        uint256 units = _mint(alice, fromId, usdgIn);
        vm.warp(block.timestamp + 5 days);
        _setPrice(600e18); // a fresh oracle round
        vm.prank(alice);
        engine.roll(fromId, toId, units, type(uint256).max, 0, alice);

        (, uint256 barrier) = engine.levels(toId);
        newPrice = bound(newPrice, barrier + 1e18, 900e18);
        _setPrice(newPrice);
        uint256 vaultAssets = vault.totalAssets();
        _redeemAll(alice, toId);
        assertEq(engine.totalDebt(), 0);
        assertEq(spy.balanceOf(address(engine)), 0);
        assertGe(vault.totalAssets(), vaultAssets, "redeeming never costs the vault");
    }

    // --------------------------------------------------------------- helpers

    function _fee(uint256 units, uint256 spot) internal view returns (uint256) {
        return Math.mulDiv(Math.mulDiv(units, spot, 1e30), engine.mintFeeBps(), 10_000, Math.Rounding.Ceil);
    }

    function _expectRejected(string memory reason) internal {
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.RollRejected.selector, reason));
    }

    function _expectNoDexTrade() internal {
        vm.expectCall(address(dex), abi.encodeWithSelector(ISwapAdapter.buyExactOut.selector), 0);
        vm.expectCall(address(dex), abi.encodeWithSelector(ISwapAdapter.sellExactIn.selector), 0);
    }
}
