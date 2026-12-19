// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockUSDG, MockStockToken} from "../../src/mocks/MockTokens.sol";
import {MockOracle} from "../../src/mocks/MockOracle.sol";
import {MockSwapAdapter} from "../../src/mocks/MockSwapAdapter.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";
import {TurboEngine, ILendingVault} from "../../src/core/TurboEngine.sol";

/// @notice Real engine + LP vault on mock tokens, a mock oracle and a mock DEX that fills at the oracle
///         price plus a 30 bps spread (equal to the market's expected execution cost).
abstract contract CoreBase is Test {
    uint256 internal constant MONDAY_NOON = 1_767_614_400; // Mon 2026-01-05 12:00 UTC
    uint256 internal constant LP_DEPOSIT = 1_000_000e6;
    uint256 internal constant SPY_3X = 0; // F 400 / B 420 at spot 600
    uint256 internal constant SPY_10X = 1; // F 540 / B 567 at spot 600

    uint16 internal constant COST_BPS = 30;
    uint16 internal constant BAND_BPS = 100;
    uint16 internal constant KO_BAND_BPS = 300;

    MockUSDG internal usdg;
    MockStockToken internal spy;
    MockOracle internal oracle;
    MockSwapAdapter internal dex;
    LPVault internal vault;
    TurboEngine internal engine;

    address internal lp = makeAddr("lp");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal keeper = makeAddr("keeper");
    address internal guardian = makeAddr("guardian");

    function setUp() public virtual {
        vm.warp(MONDAY_NOON);
        usdg = new MockUSDG();
        spy = new MockStockToken("SPDR S&P 500 ETF (mock)", "SPY");
        oracle = new MockOracle();
        oracle.setPrice(address(spy), 600e18);
        dex = new MockSwapAdapter(oracle, address(usdg), COST_BPS);

        vault = new LPVault(usdg, address(this), 10_000_000e6, 9_000);
        engine = new TurboEngine(usdg, ILendingVault(address(vault)), oracle, dex, address(this));
        vault.setEngine(ILendingEngine(address(engine)));

        engine.setMarketHours(0, 0, true);
        engine.setMarket(address(spy), 1 days, COST_BPS, BAND_BPS, KO_BAND_BPS, 10_000e18);
        engine.setGuardian(guardian);
        engine.createSeries(address(spy), 400e18, 420e18, 0.07e18);
        engine.createSeries(address(spy), 540e18, 567e18, 0.07e18);

        _lpDeposit(lp, LP_DEPOSIT);
        _fund(alice, 100_000e6);
        _fund(bob, 100_000e6);
    }

    // ---------------------------------------------------------------- helpers

    function _fund(address who, uint256 amount) internal {
        usdg.mint(who, amount);
        vm.prank(who);
        usdg.approve(address(engine), type(uint256).max);
    }

    function _lpDeposit(address who, uint256 amount) internal returns (uint256 shares) {
        usdg.mint(who, amount);
        vm.startPrank(who);
        usdg.approve(address(vault), amount);
        shares = vault.deposit(amount, who);
        vm.stopPrank();
    }

    function _mint(address who, uint256 seriesId, uint256 usdgIn) internal returns (uint256 turbos) {
        vm.prank(who);
        turbos = engine.mint(seriesId, usdgIn, 0, who);
    }

    function _redeemAll(address who, uint256 seriesId) internal returns (uint256 out) {
        uint256 bal = _turbo(seriesId).balanceOf(who);
        vm.prank(who);
        out = engine.redeem(seriesId, bal, 0, who);
    }

    function _setPrice(uint256 price) internal {
        oracle.setPrice(address(spy), price);
    }

    function _turbo(uint256 seriesId) internal view returns (IERC20) {
        return IERC20(engine.getSeries(seriesId).turbo);
    }

    /// @dev Expected turbos for a budget, mirroring the engine's sizing formula.
    function _expectedUnits(uint256 usdgIn, uint256 spot, uint256 f) internal view returns (uint256) {
        uint256 ask = spot * (10_000 + COST_BPS) / 10_000;
        uint256 perUnit = ask * (10_000 + engine.mintFeeBps()) / 10_000 - f;
        return Math.mulDiv(usdgIn * 1e12, 1e18, perUnit);
    }

    function _debt(uint256 units, uint256 f) internal pure returns (uint256) {
        return Math.mulDiv(units, f, 1e30, Math.Rounding.Ceil);
    }
}
