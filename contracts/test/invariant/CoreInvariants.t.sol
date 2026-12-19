// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MockUSDG, MockStockToken} from "../../src/mocks/MockTokens.sol";
import {MockOracle} from "../../src/mocks/MockOracle.sol";
import {MockSwapAdapter} from "../../src/mocks/MockSwapAdapter.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";
import {TurboEngine, ILendingVault} from "../../src/core/TurboEngine.sol";

/// @notice Owns the whole system and drives it with random traders, LP flows, price moves, time and a keeper
///         that knocks out touched series right away and lists fresh ones at the current price.
contract CoreHandler is Test {
    MockUSDG public usdg;
    MockStockToken public spy;
    MockOracle public oracle;
    LPVault public vault;
    TurboEngine public engine;

    address[] internal _actors;
    address public lp = makeAddr("lp");
    uint256[] public slots; // series ids currently offered: 3x, 5x, 10x
    uint256 public price = 600e18;

    uint256 public lastSharePrice;
    bool public sharePriceDropped;
    bool public redeemFailed;
    bool public rollFailed;
    uint256 public mints;
    uint256 public redeems;
    uint256 public rolls;
    uint256 public knockOuts;

    uint256[3] internal _leverage = [uint256(3), 5, 10];

    constructor() {
        vm.warp(1_767_614_400);
        usdg = new MockUSDG();
        spy = new MockStockToken("SPDR S&P 500 ETF (mock)", "SPY");
        oracle = new MockOracle();
        oracle.setPrice(address(spy), price);
        MockSwapAdapter dex = new MockSwapAdapter(oracle, address(usdg), 30);
        vault = new LPVault(usdg, address(this), type(uint256).max, 9_000);
        engine = new TurboEngine(usdg, ILendingVault(address(vault)), oracle, dex, address(this));
        vault.setEngine(ILendingEngine(address(engine)));
        engine.setMarketHours(0, 0, true);
        engine.setMarket(address(spy), 1 days, 30, 100, 300, 50_000e18);
        for (uint256 i; i < 3; i++) {
            slots.push(_list(_leverage[i]));
        }

        usdg.mint(lp, 20_000_000e6);
        vm.startPrank(lp);
        usdg.approve(address(vault), type(uint256).max);
        vault.deposit(5_000_000e6, lp);
        vm.stopPrank();

        for (uint256 i; i < 3; i++) {
            address a = makeAddr(string.concat("trader", vm.toString(i)));
            _actors.push(a);
            usdg.mint(a, 10_000_000e6);
            vm.prank(a);
            usdg.approve(address(engine), type(uint256).max);
        }
        lastSharePrice = _sharePrice();
    }

    // ---------------------------------------------------------------- actions

    function mint(uint256 actorSeed, uint256 slotSeed, uint256 amount) external {
        address a = _actors[actorSeed % _actors.length];
        uint256 id = slots[slotSeed % slots.length];
        amount = bound(amount, 1e6, 5_000e6);
        (bool ok,) = engine.canMint(id);
        if (!ok) return;
        vm.prank(a);
        try engine.mint(id, amount, 0, a) {
            mints++;
        } catch {} // the open-interest cap or the vault's utilization cap may refuse
        _checkpoint();
    }

    function redeem(uint256 actorSeed, uint256 seriesSeed, uint256 pct) external {
        address a = _actors[actorSeed % _actors.length];
        (uint256 id, uint256 bal) = _held(a, seriesSeed);
        if (bal == 0) return;
        uint256 amount = bal * bound(pct, 1, 100) / 100;
        if (amount == 0) amount = bal;
        vm.prank(a);
        try engine.redeem(id, amount, 0, a) {
            redeems++;
        } catch {
            redeemFailed = true; // market open, price fresh, DEX in band: a redeem must always work
        }
        _checkpoint();
    }

    /// @notice Moves part of a position into one of the offered series, whichever way the leverage goes.
    function roll(uint256 actorSeed, uint256 seriesSeed, uint256 slotSeed, uint256 pct) external {
        address a = _actors[actorSeed % _actors.length];
        (uint256 fromId, uint256 bal) = _held(a, seriesSeed);
        uint256 toId = slots[slotSeed % slots.length];
        if (bal == 0 || fromId == toId) return;
        uint256 amount = bal * bound(pct, 1, 100) / 100;
        if (amount == 0) amount = bal;
        (,,, string memory reason) = engine.quoteRoll(fromId, toId, amount);
        if (bytes(reason).length != 0) return;
        vm.prank(a);
        try engine.roll(fromId, toId, amount, type(uint256).max, 0, a) {
            rolls++;
        } catch {
            rollFailed = true; // a roll the engine quoted must go through
        }
        _checkpoint();
    }

    function movePrice(int256 bps) external {
        bps = bound(bps, -200, 200);
        if (price < 200e18 && bps < 0) bps = -bps;
        if (price > 2_000e18 && bps > 0) bps = -bps;
        // forge-lint: disable-next-line(unsafe-typecast)
        price = price * uint256(10_000 + bps) / 10_000; // |bps| <= 200
        oracle.setPrice(address(spy), price);
        _keeper();
        _checkpoint();
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1 minutes, 2 days));
        oracle.setPrice(address(spy), price);
        _keeper();
        _checkpoint();
    }

    function lpDeposit(uint256 amount) external {
        amount = bound(amount, 1e6, 200_000e6);
        if (vault.maxDeposit(lp) < amount || usdg.balanceOf(lp) < amount) return;
        vm.prank(lp);
        vault.deposit(amount, lp);
        _checkpoint();
    }

    function lpWithdraw(uint256 pct) external {
        uint256 max = vault.maxWithdraw(lp);
        uint256 amount = max * bound(pct, 1, 100) / 100;
        if (amount == 0) return;
        vm.prank(lp);
        vault.withdraw(amount, lp, lp);
        _checkpoint();
    }

    // ---------------------------------------------------------------- helpers

    function actors() external view returns (address[] memory) {
        return _actors;
    }

    /// @dev The first series at or after the seed that `a` holds.
    function _held(address a, uint256 seriesSeed) internal view returns (uint256 id, uint256 bal) {
        uint256 n = engine.seriesCount();
        for (uint256 k; k < n && bal == 0; k++) {
            id = (seriesSeed % n + k) % n;
            bal = IERC20(engine.getSeries(id).turbo).balanceOf(a);
        }
    }

    function _keeper() internal {
        for (uint256 i; i < slots.length; i++) {
            uint256 id = slots[i];
            if (engine.getSeries(id).knockedOut) {
                engine.knockOut(id);
                knockOuts++;
                slots[i] = _list(_leverage[i]);
            }
        }
    }

    function _list(uint256 lev) internal returns (uint256) {
        uint256 f = price * (lev - 1) / lev;
        return engine.createSeries(address(spy), f, f * 105 / 100, 0.07e18);
    }

    function _sharePrice() internal view returns (uint256) {
        return (vault.totalAssets() + 1) * 1e18 / (vault.totalSupply() + 1e6);
    }

    function _checkpoint() internal {
        uint256 sp = _sharePrice();
        if (sp + 1 < lastSharePrice) sharePriceDropped = true;
        lastSharePrice = sp;
    }
}

contract CoreInvariantsTest is Test {
    CoreHandler internal h;
    TurboEngine internal engine;

    function setUp() public {
        h = new CoreHandler();
        engine = h.engine();
        targetContract(address(h));
        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = CoreHandler.mint.selector;
        selectors[1] = CoreHandler.redeem.selector;
        selectors[2] = CoreHandler.movePrice.selector;
        selectors[3] = CoreHandler.warp.selector;
        selectors[4] = CoreHandler.lpDeposit.selector;
        selectors[5] = CoreHandler.lpWithdraw.selector;
        selectors[6] = CoreHandler.roll.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: selectors}));
    }

    /// @notice Every live turbo is backed by exactly one stock token.
    function invariant_UnitsEqualTurboSupply() public view {
        uint256 n = engine.seriesCount();
        uint256 sumUnits;
        for (uint256 i; i < n; i++) {
            TurboEngine.SeriesState memory s = engine.seriesInfo(i);
            if (s.knockedOut) continue;
            assertEq(s.units, IERC20(s.turbo).totalSupply(), "units != supply");
            sumUnits += s.units;
        }
        assertEq(h.spy().balanceOf(address(engine)), sumUnits, "stock balance != units");
        assertEq(engine.marketOf(address(h.spy())).openInterest, sumUnits, "open interest != units");
    }

    /// @notice The engine never holds USDG it cannot account for.
    function invariant_EngineUsdgMatchesObligations() public view {
        uint256 n = engine.seriesCount();
        uint256 residuals;
        for (uint256 i; i < n; i++) {
            residuals += engine.seriesInfo(i).residual;
        }
        assertEq(
            h.usdg().balanceOf(address(engine)),
            engine.insuranceFund() + engine.treasury() + residuals,
            "usdg leak"
        );
    }

    function invariant_TotalDebtIsSumOfSeriesDebt() public view {
        uint256 n = engine.seriesCount();
        uint256 sum;
        for (uint256 i; i < n; i++) {
            sum += engine.debtOf(i);
        }
        assertEq(engine.totalDebt(), sum);
    }

    /// @notice With moves of at most 2% and a keeper on duty, the 5% barrier buffer always covers the knock-out.
    function invariant_NoBadDebtWithPromptKnockOuts() public view {
        assertEq(engine.badDebtTotal(), 0);
    }

    /// @notice LPs only ever gain: financing accrues, rounding favours the vault, knock-outs repay in full.
    function invariant_VaultSharePriceNeverDrops() public view {
        assertFalse(h.sharePriceDropped());
    }

    function invariant_RedeemsAlwaysSucceed() public view {
        assertFalse(h.redeemFailed());
    }

    function invariant_QuotedRollsAlwaysSucceed() public view {
        assertFalse(h.rollFailed());
    }

    function afterInvariant() external view {
        // Shows that a campaign exercised the interesting paths, not just no-ops.
        console2.log("mints %s redeems %s knock-outs %s", h.mints(), h.redeems(), h.knockOuts());
        console2.log("rolls %s", h.rolls());
    }
}
