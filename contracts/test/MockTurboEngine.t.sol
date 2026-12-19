// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseTest} from "./Base.t.sol";
import {ITurboEngine} from "../src/interfaces/ITurboEngine.sol";
import {MockTurboEngine} from "../src/mocks/MockTurboEngine.sol";

/// @notice Sanity checks of the reference payoff the agent layer is tested against.
contract MockTurboEngineTest is BaseTest {
    address internal trader = makeAddr("trader");

    function setUp() public override {
        super.setUp();
        usdg.mint(trader, 1_000e6);
        vm.prank(trader);
        usdg.approve(address(engine), type(uint256).max);
    }

    function test_SeriesView() public view {
        ITurboEngine.Series memory s = engine.getSeries(SPY_LONG_3X);
        assertEq(s.underlying, address(spy));
        assertTrue(s.isLong);
        assertEq(s.financingLevel, 400e18);
        assertEq(s.barrier, 420e18);
        assertFalse(s.knockedOut);
        assertTrue(s.active);
        assertEq(engine.spotPrice(SPY_LONG_3X), 600e18);
    }

    function test_RoundTripCostsOnlyFees() public {
        vm.startPrank(trader);
        uint256 turbos = engine.mint(SPY_LONG_3X, 100e6, 0, trader);
        uint256 out = engine.redeem(SPY_LONG_3X, turbos, 0, trader);
        vm.stopPrank();
        // 0.3% in, 0.3% out
        assertApproxEqAbs(out, 99.4e6, 0.01e6);
    }

    function test_FinancingAccruesForLongs() public {
        vm.warp(block.timestamp + 365 days);
        ITurboEngine.Series memory s = engine.getSeries(SPY_LONG_3X);
        assertEq(s.financingLevel, 428e18); // 400 * 1.07
        assertEq(s.barrier, 449.4e18); // 420 * 1.07
    }

    function test_FinancingAccruesForShorts() public {
        vm.warp(block.timestamp + 365 days);
        ITurboEngine.Series memory s = engine.getSeries(SPY_SHORT_3X);
        assertEq(s.financingLevel, 744e18); // 800 * 0.93
    }

    function test_KnockOutFreezesResidual() public {
        vm.prank(trader);
        uint256 turbos = engine.mint(SPY_LONG_3X, 100e6, 0, trader);

        oracle.setPrice(address(spy), 410e18);
        engine.knockOut(SPY_LONG_3X);
        oracle.setPrice(address(spy), 700e18); // recovery does not revive a knocked-out turbo

        (uint256 out,) = engine.quoteRedeem(SPY_LONG_3X, turbos);
        // residual $10 per turbo on 0.4985 turbo, minus 0.3%
        assertApproxEqAbs(out, 4.97e6, 0.01e6);
    }

    function test_RevertWhen_KnockOutBeforeBarrier() public {
        vm.expectRevert(abi.encodeWithSelector(MockTurboEngine.BarrierNotTouched.selector, SPY_LONG_3X));
        engine.knockOut(SPY_LONG_3X);
    }

    function test_RevertWhen_MintSlippage() public {
        (uint256 quoted,) = engine.quoteMint(SPY_LONG_3X, 100e6);
        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(MockTurboEngine.Slippage.selector, quoted, quoted + 1));
        engine.mint(SPY_LONG_3X, 100e6, quoted + 1, trader);
    }
}
