// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626, ERC20, IERC20} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @notice What the vault needs to know about the engine it lends to.
interface ILendingEngine {
    /// @notice USDG owed to the vault, including accrued financing.
    function totalDebt() external view returns (uint256);

    /// @notice True while a knock-out is due but not executed yet (a loss may be about to be realised).
    function lossPending() external view returns (bool);
}

/// @title LPVault
/// @notice ERC-4626 vault of USDG that finances turbo positions. LPs lend the financing level F of every
///         turbo; the loan is backed by the stock tokens the engine buys and is closed out at the knock-out
///         barrier, before the price can reach F. LPs earn the financing rate.
/// @dev totalAssets = idle USDG + engine debt (accrued). Withdrawals are limited to idle USDG, and deposits
///      and withdrawals pause while a knock-out is pending so nobody can exit ahead of a realised loss.
///      The 6-decimal offset (shares have 12 decimals) makes first-depositor inflation attacks uneconomic.
contract LPVault is ERC4626, Ownable2Step {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    ILendingEngine public engine;
    uint256 public depositCap;
    uint256 public maxUtilizationBps;
    bool public depositsPaused;

    event EngineSet(address indexed engine);
    event Lent(uint256 amount);
    event DepositCapSet(uint256 cap);
    event MaxUtilizationSet(uint256 bps);
    event DepositsPausedSet(bool paused);

    error EngineAlreadySet();
    error OnlyEngine();
    error InvalidParams();
    error ExceedsLendable(uint256 amount, uint256 available);
    error RenounceDisabled();

    constructor(IERC20 usdg, address owner_, uint256 depositCap_, uint256 maxUtilizationBps_)
        ERC20("Knockout LP USDG", "koUSDG")
        ERC4626(usdg)
        Ownable(owner_)
    {
        if (maxUtilizationBps_ > BPS) revert InvalidParams();
        depositCap = depositCap_;
        maxUtilizationBps = maxUtilizationBps_;
    }

    // ------------------------------------------------------------------ admin

    /// @notice One-time link to the engine (the engine needs the vault address at construction).
    function setEngine(ILendingEngine engine_) external onlyOwner {
        if (address(engine) != address(0)) revert EngineAlreadySet();
        if (address(engine_) == address(0)) revert InvalidParams();
        engine = engine_;
        emit EngineSet(address(engine_));
    }

    function setDepositCap(uint256 cap) external onlyOwner {
        depositCap = cap;
        emit DepositCapSet(cap);
    }

    function setMaxUtilizationBps(uint256 bps) external onlyOwner {
        if (bps > BPS) revert InvalidParams();
        maxUtilizationBps = bps;
        emit MaxUtilizationSet(bps);
    }

    function setDepositsPaused(bool paused_) external onlyOwner {
        depositsPaused = paused_;
        emit DepositsPausedSet(paused_);
    }

    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------- lending

    /// @notice Sends `amount` USDG to the engine. The engine records the matching debt in the same call.
    function lend(uint256 amount) external {
        if (msg.sender != address(engine)) revert OnlyEngine();
        uint256 available = availableToLend();
        if (amount > available) revert ExceedsLendable(amount, available);
        IERC20(asset()).safeTransfer(msg.sender, amount);
        emit Lent(amount);
    }

    /// @notice USDG the engine may still borrow under the utilization cap.
    function availableToLend() public view returns (uint256) {
        uint256 debt = totalDebt();
        uint256 maxDebt = (idle() + debt) * maxUtilizationBps / BPS;
        if (debt >= maxDebt) return 0;
        return Math.min(maxDebt - debt, idle());
    }

    // ------------------------------------------------------------------ views

    function idle() public view returns (uint256) {
        return IERC20(asset()).balanceOf(address(this));
    }

    function totalDebt() public view returns (uint256) {
        return address(engine) == address(0) ? 0 : engine.totalDebt();
    }

    function utilizationBps() external view returns (uint256) {
        uint256 assets = totalAssets();
        return assets == 0 ? 0 : totalDebt() * BPS / assets;
    }

    function totalAssets() public view override returns (uint256) {
        return idle() + totalDebt();
    }

    function lossPending() public view returns (bool) {
        return address(engine) != address(0) && engine.lossPending();
    }

    function maxDeposit(address) public view override returns (uint256) {
        if (depositsPaused || lossPending()) return 0;
        uint256 assets = totalAssets();
        return assets >= depositCap ? 0 : depositCap - assets;
    }

    function maxMint(address receiver) public view override returns (uint256) {
        uint256 assets = maxDeposit(receiver);
        return assets == 0 ? 0 : _convertToShares(assets, Math.Rounding.Floor);
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        if (lossPending()) return 0;
        return Math.min(_convertToAssets(balanceOf(owner), Math.Rounding.Floor), idle());
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        if (lossPending()) return 0;
        return Math.min(balanceOf(owner), _convertToShares(idle(), Math.Rounding.Floor));
    }

    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }
}
