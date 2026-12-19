// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CoreBase} from "./CoreBase.t.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";

contract LPVaultTest is CoreBase {
    function test_SharesHaveOffsetDecimalsAndRedeemAtPar() public {
        assertEq(vault.decimals(), 12);
        uint256 shares = vault.balanceOf(lp);
        assertEq(shares, LP_DEPOSIT * 1e6);
        vm.prank(lp);
        uint256 assets = vault.redeem(shares, lp, lp);
        assertEq(assets, LP_DEPOSIT);
    }

    function test_Lend_OnlyEngine() public {
        vm.prank(alice);
        vm.expectRevert(LPVault.OnlyEngine.selector);
        vault.lend(1);
    }

    function test_AvailableToLend_RespectsUtilizationCap() public {
        assertEq(vault.availableToLend(), LP_DEPOSIT * 9_000 / 10_000);
        _mint(alice, SPY_10X, 10_000e6); // borrows ~86.5k
        uint256 debt = vault.totalDebt();
        assertEq(vault.availableToLend(), LP_DEPOSIT * 9_000 / 10_000 - debt);
        assertEq(vault.utilizationBps(), debt * 10_000 / LP_DEPOSIT);
    }

    function test_Withdrawals_LimitedToIdleUsdg() public {
        _mint(alice, SPY_10X, 20_000e6);
        uint256 idle = vault.idle();
        assertLt(idle, LP_DEPOSIT);
        assertEq(vault.maxWithdraw(lp), idle);

        vm.startPrank(lp);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxWithdraw.selector);
        vault.withdraw(idle + 1, lp, lp);
        vault.withdraw(idle, lp, lp);
        vm.stopPrank();
    }

    function test_DepositCapAndPause() public {
        vault.setDepositCap(LP_DEPOSIT + 500e6);
        assertEq(vault.maxDeposit(bob), 500e6);
        usdg.mint(bob, 1_000e6);
        vm.startPrank(bob);
        usdg.approve(address(vault), type(uint256).max);
        vm.expectPartialRevert(ERC4626.ERC4626ExceededMaxDeposit.selector);
        vault.deposit(501e6, bob);
        vault.deposit(500e6, bob);
        vm.stopPrank();

        vault.setDepositCap(type(uint256).max);
        vault.setDepositsPaused(true);
        assertEq(vault.maxDeposit(bob), 0);
        assertEq(vault.maxMint(bob), 0);
    }

    function test_LossPending_FreezesLpFlowsUntilKnockOut() public {
        _mint(alice, SPY_3X, 1_000e6);
        _setPrice(415e18);
        assertTrue(vault.lossPending());
        assertEq(vault.maxDeposit(bob), 0);
        assertEq(vault.maxWithdraw(lp), 0);
        assertEq(vault.maxRedeem(lp), 0);

        engine.knockOut(SPY_3X);
        assertFalse(vault.lossPending());
        assertGt(vault.maxWithdraw(lp), 0);
    }

    function test_EngineIsSetOnce() public {
        vm.expectRevert(LPVault.EngineAlreadySet.selector);
        vault.setEngine(ILendingEngine(address(1)));
    }

    function test_AdminGuards() public {
        vm.expectRevert(LPVault.InvalidParams.selector);
        vault.setMaxUtilizationBps(10_001);
        vm.expectRevert(LPVault.RenounceDisabled.selector);
        vault.renounceOwnership();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        vault.setDepositCap(0);
    }

    /// @notice A first depositor who donates to inflate the share price loses the donation instead of
    ///         stealing from the next depositor.
    function test_InflationAttackIsUneconomic() public {
        LPVault fresh = new LPVault(usdg, address(this), type(uint256).max, 9_000);
        address attacker = makeAddr("attacker");
        usdg.mint(attacker, 100_001e6);
        vm.startPrank(attacker);
        usdg.approve(address(fresh), type(uint256).max);
        fresh.deposit(1, attacker);
        require(usdg.transfer(address(fresh), 100_000e6), "donation");
        vm.stopPrank();

        usdg.mint(bob, 10_000e6);
        vm.startPrank(bob);
        usdg.approve(address(fresh), type(uint256).max);
        uint256 shares = fresh.deposit(10_000e6, bob);
        vm.stopPrank();
        assertGe(fresh.previewRedeem(shares), 9_999e6, "victim keeps their deposit");
        // The attacker's 1-wei position is matched by 1e6 virtual shares, so half the donation is lost.
        assertLt(fresh.previewRedeem(fresh.balanceOf(attacker)), 60_000e6, "the attack costs the attacker");
    }
}
