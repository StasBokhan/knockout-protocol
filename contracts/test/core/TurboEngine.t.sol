// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CoreBase} from "./CoreBase.t.sol";
import {TurboEngine} from "../../src/core/TurboEngine.sol";
import {LPVault} from "../../src/core/LPVault.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";
import {MockSwapAdapter} from "../../src/mocks/MockSwapAdapter.sol";
import {MockStockToken, MockUSDG} from "../../src/mocks/MockTokens.sol";
import {ISwapAdapter} from "../../src/interfaces/ISwapAdapter.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice An adapter that reports full fills but delivers one wei short.
contract ShortChangingAdapter is ISwapAdapter {
    using SafeERC20 for IERC20;

    function buyExactOut(
        address tokenIn,
        address tokenOut,
        uint256 amountOut,
        uint256 maxAmountIn,
        address recipient
    ) external returns (uint256) {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), maxAmountIn);
        MockStockToken(tokenOut).mint(recipient, amountOut - 1);
        return maxAmountIn;
    }

    function sellExactIn(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        address recipient
    ) external returns (uint256) {
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        MockUSDG(tokenOut).mint(recipient, minAmountOut - 1);
        return minAmountOut;
    }
}

contract TurboEngineTest is CoreBase {
    // ------------------------------------------------------------- creation

    function test_CreateSeries_DeploysTokenAndTracksLiveSeries() public view {
        ITurboEngine.Series memory s = engine.getSeries(SPY_3X);
        assertEq(IERC20Metadata(s.turbo).name(), "Turbo Long SPY #0");
        assertEq(IERC20Metadata(s.turbo).symbol(), "TL-SPY-0");
        assertTrue(s.isLong);
        assertEq(s.ratio, 1e18);
        assertEq(s.financingLevel, 400e18);
        assertEq(s.barrier, 420e18);
        assertTrue(s.active);
        assertFalse(s.knockedOut);
        assertEq(engine.liveSeries().length, 2);
    }

    function test_CreateSeries_RevertsOnBadParams() public {
        vm.expectRevert(TurboEngine.InvalidParams.selector);
        engine.createSeries(address(spy), 500e18, 500e18, 0.07e18); // barrier not above F

        vm.expectRevert(TurboEngine.BarrierBufferTooSmall.selector);
        engine.createSeries(address(spy), 540e18, 550e18, 0.07e18); // 550 * 0.97 < 540

        vm.expectRevert(TurboEngine.InvalidParams.selector);
        engine.createSeries(address(spy), 400e18, 420e18, 0.6e18); // rate above 50%

        vm.expectRevert(TurboEngine.InvalidParams.selector);
        engine.createSeries(address(spy), 590e18, 610e18, 0.07e18); // spot 600 already below the barrier

        MockStockToken other = new MockStockToken("Other", "OTH");
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.MarketNotEnabled.selector, address(other)));
        engine.createSeries(address(other), 400e18, 420e18, 0.07e18);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        engine.createSeries(address(spy), 400e18, 420e18, 0.07e18);
    }

    function test_LiveSeriesAreCapped() public {
        for (uint256 i = 2; i < engine.MAX_LIVE_SERIES(); i++) {
            engine.createSeries(address(spy), 400e18, 420e18, 0.07e18);
        }
        vm.expectRevert(TurboEngine.TooManyLiveSeries.selector);
        engine.createSeries(address(spy), 400e18, 420e18, 0.07e18);
    }

    // ----------------------------------------------------------------- mint

    function test_Mint_QuoteIsExactAndVaultLendsF() public {
        uint256 usdgIn = 1_000e6;
        uint256 units = _expectedUnits(usdgIn, 600e18, 400e18);
        (uint256 quoted, uint256 quotedFee) = engine.quoteMint(SPY_3X, usdgIn);
        assertEq(quoted, units);
        assertApproxEqAbs(units, 4.94067e18, 0.0001e18); // 1000 / (601.8 * 1.001 - 400)

        uint256 aliceBefore = usdg.balanceOf(alice);
        uint256 turbos = _mint(alice, SPY_3X, usdgIn);

        assertEq(turbos, units);
        assertEq(_turbo(SPY_3X).balanceOf(alice), units);
        assertEq(spy.balanceOf(address(engine)), units, "engine holds the stock");
        assertEq(engine.marketOf(address(spy)).openInterest, units);

        uint256 borrowed = _debt(units, 400e18);
        assertEq(engine.totalDebt(), borrowed);
        assertEq(vault.idle(), LP_DEPOSIT - borrowed);
        assertEq(vault.totalAssets(), LP_DEPOSIT, "lending does not change LP assets");

        uint256 cost = Math.mulDiv(units, 600e18 * 10_030 / 10_000, 1e30, Math.Rounding.Ceil);
        uint256 fee = Math.mulDiv(cost, 10, 10_000, Math.Rounding.Ceil);
        uint256 paid = aliceBefore - usdg.balanceOf(alice);
        assertEq(paid, cost - borrowed + fee, "pays premium + fee");
        assertLe(paid, usdgIn);
        assertApproxEqAbs(paid, usdgIn, 2, "the budget is used up when the fill matches the expected cost");
        assertApproxEqAbs(quotedFee, fee, 1);
        assertEq(engine.insuranceFund() + engine.treasury(), fee);
    }

    function test_Mint_RefundsWhatTheFillDidNotUse() public {
        dex.setSpreadBps(10); // the DEX fills cheaper than the 30 bps the engine budgets for
        uint256 usdgIn = 1_000e6;
        uint256 units = _expectedUnits(usdgIn, 600e18, 400e18);
        uint256 aliceBefore = usdg.balanceOf(alice);
        _mint(alice, SPY_3X, usdgIn);

        uint256 cost = Math.mulDiv(units, 600e18 * 10_010 / 10_000, 1e30, Math.Rounding.Ceil);
        uint256 fee = Math.mulDiv(cost, 10, 10_000, Math.Rounding.Ceil);
        uint256 paid = aliceBefore - usdg.balanceOf(alice);
        assertEq(paid, cost - _debt(units, 400e18) + fee);
        // refund = the 20 bps the fill saved on the notional, plus the fee on that saving
        assertApproxEqRel(usdgIn - paid, units * 600 * 20 / 10_000 / 1e12, 0.002e18);
    }

    function test_Mint_RevertsOnSlippageAndZero() public {
        uint256 units = _expectedUnits(1_000e6, 600e18, 400e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.Slippage.selector, units, units + 1));
        engine.mint(SPY_3X, 1_000e6, units + 1, alice);

        vm.prank(alice);
        vm.expectRevert(TurboEngine.ZeroAmount.selector);
        engine.mint(SPY_3X, 0, 0, alice);
    }

    function test_Mint_RevertsWhenDexIsOutOfBand() public {
        dex.setDeviationBps(-200); // DEX 2% below the oracle: oracle stale or pool off
        vm.prank(alice);
        vm.expectPartialRevert(TurboEngine.ExecutionOutOfBand.selector);
        engine.mint(SPY_3X, 1_000e6, 0, alice);

        dex.setDeviationBps(50); // DEX above oracle + expected cost: the exact-out buy cannot be afforded
        vm.prank(alice);
        vm.expectPartialRevert(MockSwapAdapter.TooMuchIn.selector);
        engine.mint(SPY_3X, 1_000e6, 0, alice);
    }

    function test_Mint_RevertsAtOpenInterestCap() public {
        engine.setMarket(address(spy), 1 days, COST_BPS, BAND_BPS, KO_BAND_BPS, 5e18);
        _mint(alice, SPY_3X, 1_000e6); // ~4.94 units
        vm.prank(alice);
        vm.expectPartialRevert(TurboEngine.OpenInterestCapExceeded.selector);
        engine.mint(SPY_3X, 100e6, 0, alice);
    }

    function test_Mint_RevertsWhenVaultHasNoRoom() public {
        vault.setMaxUtilizationBps(100); // 1%: at most 10k USDG of debt
        _mint(alice, SPY_10X, 1_000e6); // borrows ~8.65k
        vm.prank(alice);
        vm.expectPartialRevert(LPVault.ExceedsLendable.selector);
        engine.mint(SPY_10X, 1_000e6, 0, alice); // another ~8.65k does not fit
    }

    // --------------------------------------------------------------- redeem

    function test_Redeem_PaysProceedsMinusDebtMinusFee() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        _setPrice(660e18); // +10%

        (uint256 quoted,) = engine.quoteRedeem(SPY_3X, units);
        uint256 aliceBefore = usdg.balanceOf(alice);
        uint256 out = _redeemAll(alice, SPY_3X);

        uint256 proceeds = Math.mulDiv(units, 660e18 * 9_970 / 10_000, 1e30);
        uint256 repay = _debt(units, 400e18);
        uint256 fee = Math.mulDiv(proceeds, 10, 10_000, Math.Rounding.Ceil);
        assertEq(out, proceeds - repay - fee);
        assertEq(out, quoted, "quote matches when the fill matches the expected cost");
        assertEq(usdg.balanceOf(alice) - aliceBefore, out);

        assertEq(engine.totalDebt(), 0);
        assertEq(spy.balanceOf(address(engine)), 0);
        assertEq(vault.idle(), LP_DEPOSIT, "vault is repaid in full");
        // ~2.96x effective leverage on +10%, minus spread and fees on both legs
        assertApproxEqAbs(out, 1_271.5e6, 0.1e6);
    }

    function test_RoundTrip_CostsOnlyFeesAndSpread() public {
        uint256 aliceBefore = usdg.balanceOf(alice);
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        _redeemAll(alice, SPY_3X);
        uint256 loss = aliceBefore - usdg.balanceOf(alice);
        uint256 notional = units * 600 / 1e12; // USDG
        // 2 x 30 bps spread + 2 x 10 bps fee on the notional
        assertApproxEqRel(loss, notional * 80 / 10_000, 0.01e18);
        assertEq(vault.totalAssets(), LP_DEPOSIT);
    }

    function test_Redeem_RevertsWhenDexIsBelowBand() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        dex.setDeviationBps(-200);
        vm.prank(alice);
        vm.expectPartialRevert(MockSwapAdapter.TooLittleOut.selector);
        engine.redeem(SPY_3X, units, 0, alice);
    }

    function test_Redeem_RevertsOnInsufficientTurbos() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        vm.prank(bob);
        vm.expectRevert();
        engine.redeem(SPY_3X, units, 0, bob);
    }

    // ------------------------------------------------------------ financing

    function test_Financing_AccruesToTheVault() public {
        uint256 lpShares = vault.balanceOf(lp);
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        uint256 borrowed = engine.totalDebt();

        vm.warp(block.timestamp + 365 days);
        _setPrice(600e18);
        (uint256 f, uint256 b) = engine.levels(SPY_3X);
        assertEq(f, 428e18, "F drifts up 7% a year");
        assertEq(b, 449.4e18, "B drifts with F");
        assertApproxEqAbs(engine.totalDebt(), borrowed * 107 / 100, 1);
        assertApproxEqAbs(vault.totalAssets(), LP_DEPOSIT + borrowed * 7 / 100, 1);

        _redeemAll(alice, SPY_3X);
        assertEq(engine.totalDebt(), 0);
        assertApproxEqAbs(vault.idle(), LP_DEPOSIT + _debt(units, 428e18) - borrowed, 1);

        vm.prank(lp);
        uint256 assets = vault.redeem(lpShares, lp, lp);
        assertGt(assets, LP_DEPOSIT + 138e6, "LPs earned ~7% on ~1976 USDG lent");
    }

    // ------------------------------------------------------------ knock-out

    function test_KnockOut_SellsStockRepaysVaultAndPaysResidualProRata() public {
        uint256 a = _mint(alice, SPY_3X, 1_000e6);
        uint256 b = _mint(bob, SPY_3X, 500e6);
        uint256 units = a + b;
        _setPrice(415e18); // below the 420 barrier

        assertTrue(engine.getSeries(SPY_3X).knockedOut, "flagged before execution");
        (bool ok, string memory why) = engine.canMint(SPY_3X);
        assertFalse(ok);
        assertEq(why, "knock-out barrier has been touched");
        assertTrue(vault.lossPending());
        assertEq(vault.maxWithdraw(lp), 0, "LPs cannot exit ahead of the knock-out");

        vm.prank(keeper);
        engine.knockOut(SPY_3X);

        uint256 proceeds = Math.mulDiv(units, 415e18 * 9_970 / 10_000, 1e30);
        uint256 debt = _debt(units, 400e18);
        uint256 residual = proceeds - debt;
        TurboEngine.SeriesState memory s = engine.seriesInfo(SPY_3X);
        assertTrue(s.knockedOut);
        assertFalse(s.active);
        assertEq(s.units, 0);
        assertEq(s.residual, residual);
        assertEq(spy.balanceOf(address(engine)), 0);
        assertEq(engine.totalDebt(), 0);
        assertEq(vault.totalAssets(), LP_DEPOSIT, "vault made whole");
        assertFalse(vault.lossPending());
        assertEq(engine.liveSeries().length, 1);

        uint256 aliceOut = _redeemAll(alice, SPY_3X);
        uint256 bobOut = _redeemAll(bob, SPY_3X);
        assertEq(aliceOut, residual * a / units);
        assertEq(aliceOut + bobOut, residual, "last holder takes the dust");
        assertEq(engine.seriesInfo(SPY_3X).residual, 0);
        assertLt(aliceOut, 1_000e6 / 5, "most of the premium is gone, never more than all of it");

        (uint256 f0, uint256 b0) = engine.levels(SPY_3X);
        vm.warp(block.timestamp + 30 days);
        (uint256 f1, uint256 b1) = engine.levels(SPY_3X);
        assertEq(f0, f1, "levels freeze at knock-out");
        assertEq(b0, b1);
    }

    function test_KnockOut_GapBelowFIsCoveredByInsurance() public {
        usdg.mint(address(this), 1_000e6);
        usdg.approve(address(engine), 1_000e6);
        engine.fundInsurance(1_000e6);

        uint256 units = _mint(alice, SPY_10X, 1_000e6);
        uint256 insuranceBefore = engine.insuranceFund();
        _setPrice(530e18); // gaps through the 567 barrier and below F = 540
        engine.knockOut(SPY_10X);

        uint256 proceeds = Math.mulDiv(units, 530e18 * 9_970 / 10_000, 1e30);
        uint256 shortfall = _debt(units, 540e18) - proceeds;
        assertGt(shortfall, 150e6);
        assertEq(engine.insuranceFund(), insuranceBefore - shortfall);
        assertEq(engine.badDebtTotal(), 0);
        assertEq(vault.totalAssets(), LP_DEPOSIT, "insurance absorbed the gap");
        assertEq(_redeemAll(alice, SPY_10X), 0, "holder loses the premium, nothing more");
    }

    function test_KnockOut_UncoveredGapIsBadDebtForTheVault() public {
        uint256 units = _mint(alice, SPY_10X, 1_000e6);
        uint256 insurance = engine.insuranceFund(); // only the mint fee share
        _setPrice(530e18);
        engine.knockOut(SPY_10X);

        uint256 proceeds = Math.mulDiv(units, 530e18 * 9_970 / 10_000, 1e30);
        uint256 badDebt = _debt(units, 540e18) - proceeds - insurance;
        assertEq(engine.badDebtTotal(), badDebt);
        assertEq(engine.insuranceFund(), 0);
        assertEq(vault.totalAssets(), LP_DEPOSIT - badDebt);
    }

    function test_KnockOut_RevertsAboveBarrierAndTwice() public {
        _mint(alice, SPY_3X, 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.BarrierNotTouched.selector, SPY_3X));
        engine.knockOut(SPY_3X);

        _setPrice(420e18); // touching counts
        engine.knockOut(SPY_3X);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.SeriesKnockedOut.selector, SPY_3X));
        engine.knockOut(SPY_3X);
    }

    function test_Redeem_KnocksOutFirstWhenBarrierTouched() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        _setPrice(415e18);
        (uint256 quoted,) = engine.quoteRedeem(SPY_3X, units);
        uint256 out = _redeemAll(alice, SPY_3X);
        assertTrue(engine.seriesInfo(SPY_3X).knockedOut);
        assertEq(out, Math.mulDiv(units, 415e18 * 9_970 / 10_000, 1e30) - _debt(units, 400e18));
        assertApproxEqAbs(out, quoted, 2);
    }

    function test_Mint_RevertsOnceBarrierTouched() public {
        _setPrice(419e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.SeriesKnockedOut.selector, SPY_3X));
        engine.mint(SPY_3X, 1_000e6, 0, alice);
    }

    function test_ForceKnockOut_WhenDexCannotFillTheBand() public {
        _mint(alice, SPY_3X, 1_000e6);
        _setPrice(415e18);
        dex.setDeviationBps(-500); // the pool is 5% below the oracle, beyond the 3% knock-out band
        vm.expectPartialRevert(MockSwapAdapter.TooLittleOut.selector);
        engine.knockOut(SPY_3X);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        engine.forceKnockOut(SPY_3X, 0);

        engine.forceKnockOut(SPY_3X, 0);
        assertTrue(engine.seriesInfo(SPY_3X).knockedOut);
    }

    // ------------------------------------------------------- market controls

    function test_MarketHours_BlockTradingOutsideTheWindow() public {
        engine.setMarketHours(1 hours, 5 days + 1 hours, false); // Sun 20:00 - Fri 20:00 New York (winter)
        uint256 units = _mint(alice, SPY_3X, 1_000e6);

        vm.warp(MONDAY_NOON + 5 days); // Saturday 12:00 UTC
        _setPrice(600e18);
        assertFalse(engine.isMarketOpen());
        (, string memory why) = engine.canMint(SPY_3X);
        assertEq(why, "market is closed (stock tokens trade 24/5)");
        vm.prank(alice);
        vm.expectRevert(TurboEngine.MarketClosed.selector);
        engine.mint(SPY_3X, 1_000e6, 0, alice);
        vm.prank(alice);
        vm.expectRevert(TurboEngine.MarketClosed.selector);
        engine.redeem(SPY_3X, units, 0, alice);

        _setPrice(415e18); // a touched barrier is final, even on a weekend
        engine.knockOut(SPY_3X);

        vm.warp(MONDAY_NOON + 7 days - 11 hours); // Monday 01:00 UTC
        assertTrue(engine.isMarketOpen());
    }

    function test_StalePrice_BlocksMintAndRedeem() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        oracle.setPriceAt(address(spy), 600e18, block.timestamp - 1 days - 1);
        (, string memory why) = engine.canMint(SPY_3X);
        assertEq(why, "oracle price is stale");
        vm.prank(alice);
        vm.expectPartialRevert(TurboEngine.StalePrice.selector);
        engine.mint(SPY_3X, 1_000e6, 0, alice);
        vm.prank(alice);
        vm.expectPartialRevert(TurboEngine.StalePrice.selector);
        engine.redeem(SPY_3X, units, 0, alice);
    }

    function test_IssuerOraclePause_BlocksEverything() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        oracle.setPaused(address(spy), true);
        (, string memory why) = engine.canMint(SPY_3X);
        assertEq(why, "oracle is paused by the issuer (corporate action)");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.OraclePaused.selector, address(spy)));
        engine.mint(SPY_3X, 1_000e6, 0, alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.OraclePaused.selector, address(spy)));
        engine.redeem(SPY_3X, units, 0, alice);

        _setPrice(415e18); // a price during a corporate action must not knock anyone out
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.OraclePaused.selector, address(spy)));
        engine.knockOut(SPY_3X);
    }

    function test_GuardianCanPauseOnlyOwnerCanResume() public {
        vm.prank(alice);
        vm.expectRevert(TurboEngine.NotGuardian.selector);
        engine.setMarketPaused(address(spy), true);

        vm.prank(guardian);
        engine.setMarketPaused(address(spy), true);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.MarketIsPaused.selector, address(spy)));
        engine.mint(SPY_3X, 1_000e6, 0, alice);

        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, guardian));
        engine.setMarketPaused(address(spy), false);

        engine.setMarketPaused(address(spy), false);
        _mint(alice, SPY_3X, 1_000e6);
    }

    function test_KeeperCanListAndRetireButNothingElse() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        engine.setKeeper(alice);

        vm.expectEmit(address(engine));
        emit TurboEngine.KeeperSet(keeper);
        engine.setKeeper(keeper);
        assertEq(engine.keeper(), keeper);

        vm.startPrank(keeper);
        uint256 id = engine.createSeries(address(spy), 450e18, 472.5e18, 0.07e18);
        engine.setActive(id, false);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        engine.setActive(id, true); // only the owner reopens a series
        vm.expectRevert(TurboEngine.BarrierBufferTooSmall.selector); // listing checks bind the keeper too
        engine.createSeries(address(spy), 540e18, 550e18, 0.07e18);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        engine.setMarket(address(spy), 1 days, COST_BPS, BAND_BPS, KO_BAND_BPS, type(uint128).max);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        engine.withdrawTreasury(keeper, 0);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        engine.setKeeper(alice);
        vm.stopPrank();

        engine.setActive(id, true);
        engine.setKeeper(address(0)); // revoked
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        engine.createSeries(address(spy), 450e18, 472.5e18, 0.07e18);
    }

    function test_SetMarket_KeepsBandsNestedAndBarriersSafe() public {
        vm.expectRevert(TurboEngine.InvalidParams.selector);
        engine.setMarket(address(spy), 1 days, 200, 100, 300, 1e24); // cost above band

        vm.expectRevert(TurboEngine.BarrierBufferTooSmall.selector);
        engine.setMarket(address(spy), 1 days, COST_BPS, BAND_BPS, 600, 1e24); // 567 * 0.94 < 540
    }

    function test_SetActive_StopsMintsAndRetiresEmptySeries() public {
        engine.setActive(SPY_10X, false);
        assertEq(engine.liveSeries().length, 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(TurboEngine.SeriesInactive.selector, SPY_10X));
        engine.mint(SPY_10X, 1_000e6, 0, alice);

        engine.setActive(SPY_10X, true);
        assertEq(engine.liveSeries().length, 2);
        _mint(alice, SPY_10X, 1_000e6);
    }

    function test_InactiveSeriesCanStillBeRedeemed() public {
        _mint(alice, SPY_3X, 1_000e6);
        engine.setActive(SPY_3X, false);
        assertEq(engine.liveSeries().length, 2, "still live while it holds stock");
        _redeemAll(alice, SPY_3X);
        assertEq(engine.liveSeries().length, 1, "retired once empty");
    }

    // ----------------------------------------------------------------- fees

    function test_Fees_SplitBetweenInsuranceAndTreasury() public {
        _mint(alice, SPY_3X, 1_000e6);
        _redeemAll(alice, SPY_3X);
        uint256 treasury = engine.treasury();
        uint256 insurance = engine.insuranceFund();
        assertGt(treasury, 0);
        assertApproxEqAbs(insurance, treasury, 2);
        assertEq(usdg.balanceOf(address(engine)), treasury + insurance);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        engine.withdrawTreasury(alice, treasury);
        vm.expectRevert(TurboEngine.InvalidParams.selector);
        engine.withdrawTreasury(address(this), treasury + 1);
        engine.withdrawTreasury(address(this), treasury);
        assertEq(engine.treasury(), 0);

        vm.expectRevert(TurboEngine.InvalidParams.selector);
        engine.setFees(101, 10, 5_000);
    }

    function test_LyingAdapterIsCaughtByBalanceChecks() public {
        uint256 units = _mint(alice, SPY_3X, 1_000e6);
        ShortChangingAdapter liar = new ShortChangingAdapter();
        engine.setSwapAdapter(liar);

        vm.prank(alice);
        vm.expectRevert(TurboEngine.SwapMismatch.selector);
        engine.mint(SPY_3X, 1_000e6, 0, alice);

        vm.prank(alice);
        vm.expectRevert(TurboEngine.SwapMismatch.selector);
        engine.redeem(SPY_3X, units, 0, alice);
    }

    function test_RenounceOwnershipDisabled() public {
        vm.expectRevert(TurboEngine.RenounceDisabled.selector);
        engine.renounceOwnership();
    }

    // ----------------------------------------------------------------- fuzz

    /// @notice Whatever the size and the move (as long as the barrier holds), the vault is repaid in full,
    ///         the holder gets exactly the quote, and the engine keeps only fees.
    function testFuzz_MintMoveRedeem_VaultIsAlwaysRepaid(uint256 usdgIn, uint256 newPrice, bool tenX) public {
        usdgIn = bound(usdgIn, 1e6, 20_000e6);
        uint256 id = tenX ? SPY_10X : SPY_3X;
        newPrice = bound(newPrice, (tenX ? 567e18 : 420e18) + 1e18, 1_200e18);

        uint256 units = _mint(alice, id, usdgIn);
        _setPrice(newPrice);
        (uint256 quoted,) = engine.quoteRedeem(id, units);
        uint256 out = _redeemAll(alice, id);

        assertEq(out, quoted);
        assertEq(vault.totalAssets(), LP_DEPOSIT);
        assertEq(engine.totalDebt(), 0);
        assertEq(usdg.balanceOf(address(engine)), engine.insuranceFund() + engine.treasury());
    }
}
