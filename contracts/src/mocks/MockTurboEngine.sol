// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";
import {ITurboEngine} from "../interfaces/ITurboEngine.sol";
import {TurboToken} from "../core/TurboToken.sol";
import {MockOracle} from "./MockOracle.sol";

/// @title MockTurboEngine
/// @notice Reference implementation of the turbo payoff, used to test the agent layer locally.
///         Prices come from MockOracle and payouts come from the engine's own USDG reserve.
///         There is no LP vault and no stock-token backing here: that is the job of the real core,
///         which must keep the same ITurboEngine behaviour.
contract MockTurboEngine is ITurboEngine, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct SeriesState {
        address turbo;
        address underlying;
        bool isLong;
        bool knockedOut;
        bool active;
        uint64 startTime;
        uint256 ratio;
        uint256 financingLevel0; // F at startTime
        uint256 barrier0; // B at startTime
        uint256 financingRate; // annual, 1e18 = 100%
        uint256 residualPerTurbo; // USD value of 1e18 turbo, frozen at knock-out
    }

    uint256 public constant MAX_FEE_BPS = 500;

    IERC20 internal immutable _usdg;
    MockOracle public immutable oracle;
    /// @notice 10 ** (18 - USDG decimals): converts USD (1e18) to USDG units.
    uint256 public immutable usdgScale;

    uint256 public mintFeeBps = 30;
    uint256 public redeemFeeBps = 30;

    SeriesState[] internal _series;

    error UnknownSeries(uint256 seriesId);
    error SeriesInactive(uint256 seriesId);
    error SeriesKnockedOut(uint256 seriesId);
    error BarrierNotTouched(uint256 seriesId);
    error ZeroOutput();
    error Slippage(uint256 out, uint256 minOut);
    error InvalidParams();
    error NoPrice(address underlying);

    constructor(IERC20 usdg_, MockOracle oracle_) Ownable(msg.sender) {
        _usdg = usdg_;
        oracle = oracle_;
        usdgScale = 10 ** (18 - IERC20Metadata(address(usdg_)).decimals());
    }

    // ------------------------------------------------------------------ admin

    function createSeries(
        address underlying,
        bool isLong,
        uint256 ratio,
        uint256 financingLevel,
        uint256 barrier,
        uint256 financingRate
    ) external onlyOwner returns (uint256 seriesId) {
        if (underlying == address(0) || ratio == 0 || financingLevel == 0) {
            revert InvalidParams();
        }
        if (isLong ? barrier < financingLevel : barrier > financingLevel) revert InvalidParams();

        seriesId = _series.length;
        TurboToken turbo = _deployToken(underlying, isLong, seriesId);

        SeriesState storage s = _series.push();
        s.turbo = address(turbo);
        s.underlying = underlying;
        s.isLong = isLong;
        s.active = true;
        s.startTime = uint64(block.timestamp);
        s.ratio = ratio;
        s.financingLevel0 = financingLevel;
        s.barrier0 = barrier;
        s.financingRate = financingRate;

        emit SeriesCreated(seriesId, address(turbo), underlying, isLong);
    }

    function setActive(uint256 seriesId, bool active) external onlyOwner {
        _get(seriesId).active = active;
    }

    function setFees(uint256 mintBps, uint256 redeemBps) external onlyOwner {
        if (mintBps > MAX_FEE_BPS || redeemBps > MAX_FEE_BPS) revert InvalidParams();
        mintFeeBps = mintBps;
        redeemFeeBps = redeemBps;
    }

    function withdrawReserves(uint256 amount, address to) external onlyOwner {
        _usdg.safeTransfer(to, amount);
    }

    // ------------------------------------------------------------------ views

    function usdg() external view returns (address) {
        return address(_usdg);
    }

    function seriesCount() external view returns (uint256) {
        return _series.length;
    }

    function getSeries(uint256 seriesId) external view returns (Series memory out) {
        SeriesState storage s = _get(seriesId);
        (uint256 f, uint256 b) = _levels(s);
        out = Series({
            turbo: s.turbo,
            underlying: s.underlying,
            isLong: s.isLong,
            ratio: s.ratio,
            financingLevel: f,
            barrier: b,
            financingRate: s.financingRate,
            knockedOut: s.knockedOut || _touched(s, _spot(s), b),
            active: s.active
        });
    }

    function spotPrice(uint256 seriesId) external view returns (uint256) {
        return _spot(_get(seriesId));
    }

    function canMint(uint256 seriesId) external view returns (bool ok, string memory reason) {
        SeriesState storage s = _get(seriesId);
        (, uint256 b) = _levels(s);
        if (s.knockedOut || _touched(s, _spot(s), b)) return (false, "series is knocked out");
        if (!s.active) return (false, "series is inactive");
        return (true, "");
    }

    function quoteMint(uint256 seriesId, uint256 usdgIn)
        public
        view
        returns (uint256 turbosOut, uint256 fee)
    {
        SeriesState storage s = _get(seriesId);
        (uint256 f, uint256 b) = _levels(s);
        uint256 spot = _spot(s);
        fee = usdgIn * mintFeeBps / 10_000;
        if (!s.active || s.knockedOut || _touched(s, spot, b)) return (0, fee);
        uint256 value = _intrinsicPerTurbo(s, spot, f);
        if (value == 0) return (0, fee);
        turbosOut = (usdgIn - fee) * usdgScale * 1e18 / value;
    }

    function quoteRedeem(uint256 seriesId, uint256 turbosIn)
        public
        view
        returns (uint256 usdgOut, uint256 fee)
    {
        SeriesState storage s = _get(seriesId);
        uint256 gross = turbosIn * _currentValuePerTurbo(s) / 1e18 / usdgScale;
        fee = gross * redeemFeeBps / 10_000;
        usdgOut = gross - fee;
    }

    // -------------------------------------------------------------- mutations

    function mint(uint256 seriesId, uint256 usdgIn, uint256 minTurbosOut, address to)
        external
        nonReentrant
        returns (uint256 turbosOut)
    {
        SeriesState storage s = _get(seriesId);
        if (_syncKnockOut(seriesId, s)) revert SeriesKnockedOut(seriesId);
        if (!s.active) revert SeriesInactive(seriesId);

        (turbosOut,) = quoteMint(seriesId, usdgIn);
        if (turbosOut == 0) revert ZeroOutput();
        if (turbosOut < minTurbosOut) revert Slippage(turbosOut, minTurbosOut);

        _usdg.safeTransferFrom(msg.sender, address(this), usdgIn);
        TurboToken(s.turbo).mint(to, turbosOut);
        emit Minted(seriesId, msg.sender, to, usdgIn, turbosOut);
    }

    function redeem(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut, address to)
        external
        nonReentrant
        returns (uint256 usdgOut)
    {
        SeriesState storage s = _get(seriesId);
        _syncKnockOut(seriesId, s);

        (usdgOut,) = quoteRedeem(seriesId, turbosIn);
        if (usdgOut < minUsdgOut) revert Slippage(usdgOut, minUsdgOut);

        TurboToken(s.turbo).burn(msg.sender, turbosIn);
        if (usdgOut > 0) _usdg.safeTransfer(to, usdgOut);
        emit Redeemed(seriesId, msg.sender, to, turbosIn, usdgOut);
    }

    function knockOut(uint256 seriesId) external {
        SeriesState storage s = _get(seriesId);
        if (s.knockedOut) revert SeriesKnockedOut(seriesId);
        if (!_syncKnockOut(seriesId, s)) revert BarrierNotTouched(seriesId);
    }

    /// @notice Keeps the number of turbos and settles the difference in value between the two series, less a fee
    ///         on the notional (the same economics as the real engine's debt swap).
    function roll(
        uint256 fromId,
        uint256 toId,
        uint256 turbosIn,
        uint256 maxUsdgIn,
        uint256 minUsdgOut,
        address to
    ) external nonReentrant returns (uint256 usdgOut, uint256 usdgIn) {
        if (_syncKnockOut(fromId, _get(fromId))) revert SeriesKnockedOut(fromId);
        if (_syncKnockOut(toId, _get(toId))) revert SeriesKnockedOut(toId);
        string memory reason;
        (usdgOut, usdgIn,, reason) = quoteRoll(fromId, toId, turbosIn);
        if (bytes(reason).length != 0) revert InvalidParams();
        if (usdgOut < minUsdgOut) revert Slippage(usdgOut, minUsdgOut);
        if (usdgIn > maxUsdgIn) revert Slippage(maxUsdgIn, usdgIn);

        TurboToken(_series[fromId].turbo).burn(msg.sender, turbosIn);
        if (usdgIn > 0) _usdg.safeTransferFrom(msg.sender, address(this), usdgIn);
        TurboToken(_series[toId].turbo).mint(to, turbosIn);
        if (usdgOut > 0) _usdg.safeTransfer(to, usdgOut);
        emit Rolled(fromId, toId, msg.sender, to, turbosIn, usdgOut, usdgIn);
    }

    function quoteRoll(uint256 fromId, uint256 toId, uint256 turbosIn)
        public
        view
        returns (uint256 usdgOut, uint256 usdgIn, uint256 fee, string memory reason)
    {
        uint256 spot;
        (reason, spot) = _rollReason(fromId, toId, turbosIn);
        if (bytes(reason).length != 0) return (0, 0, 0, reason);
        uint256 valueFrom = _valueOf(_series[fromId], turbosIn, spot);
        uint256 valueTo = _valueOf(_series[toId], turbosIn, spot);
        fee = turbosIn * spot / 1e18 * _series[fromId].ratio / 1e18 / usdgScale * mintFeeBps / 10_000;
        if (valueFrom >= valueTo + fee) usdgOut = valueFrom - valueTo - fee;
        else usdgIn = valueTo + fee - valueFrom;
    }

    function _rollReason(uint256 fromId, uint256 toId, uint256 turbosIn)
        internal
        view
        returns (string memory, uint256 spot)
    {
        SeriesState storage src = _get(fromId);
        SeriesState storage dst = _get(toId);
        if (turbosIn == 0) return ("amount is zero", 0);
        if (
            fromId == toId || src.underlying != dst.underlying || src.isLong != dst.isLong
                || src.ratio != dst.ratio
        ) {
            return ("series are not interchangeable", 0);
        }
        spot = _spot(src);
        if (src.knockedOut || _touchedNow(src, spot)) return ("source series is knocked out", 0);
        if (dst.knockedOut || _touchedNow(dst, spot)) return ("target series is knocked out", 0);
        if (!dst.active) return ("target series is inactive", 0);
        return ("", spot);
    }

    function _touchedNow(SeriesState storage s, uint256 spot) internal view returns (bool) {
        (, uint256 b) = _levels(s);
        return _touched(s, spot, b);
    }

    /// @dev USDG value of `turbos` at `spot`.
    function _valueOf(SeriesState storage s, uint256 turbos, uint256 spot) internal view returns (uint256) {
        (uint256 f,) = _levels(s);
        return turbos * _intrinsicPerTurbo(s, spot, f) / 1e18 / usdgScale;
    }

    // -------------------------------------------------------------- internals

    function _deployToken(address underlying, bool isLong, uint256 seriesId) internal returns (TurboToken) {
        string memory sym = IERC20Metadata(underlying).symbol();
        string memory idStr = Strings.toString(seriesId);
        return new TurboToken(
            string.concat("Turbo ", isLong ? "Long " : "Short ", sym, " #", idStr),
            string.concat(isLong ? "TL-" : "TS-", sym, "-", idStr),
            address(this)
        );
    }

    function _get(uint256 seriesId) internal view returns (SeriesState storage) {
        if (seriesId >= _series.length) revert UnknownSeries(seriesId);
        return _series[seriesId];
    }

    function _spot(SeriesState storage s) internal view returns (uint256 p) {
        p = oracle.price(s.underlying);
        if (p == 0) revert NoPrice(s.underlying);
    }

    /// @dev Financing accrues linearly: longs pay (F and B drift up), shorts receive less (F and B drift down).
    function _levels(SeriesState storage s) internal view returns (uint256 f, uint256 b) {
        uint256 accrual = s.financingRate * (block.timestamp - s.startTime) / 365 days;
        uint256 factor;
        if (s.isLong) factor = 1e18 + accrual;
        else factor = accrual >= 1e18 ? 0 : 1e18 - accrual;
        f = s.financingLevel0 * factor / 1e18;
        b = s.barrier0 * factor / 1e18;
    }

    function _touched(SeriesState storage s, uint256 spot, uint256 b) internal view returns (bool) {
        return s.isLong ? spot <= b : spot >= b;
    }

    function _intrinsicPerTurbo(SeriesState storage s, uint256 spot, uint256 f)
        internal
        view
        returns (uint256)
    {
        uint256 diff;
        if (s.isLong) diff = spot > f ? spot - f : 0;
        else diff = f > spot ? f - spot : 0;
        return diff * s.ratio / 1e18;
    }

    function _currentValuePerTurbo(SeriesState storage s) internal view returns (uint256) {
        if (s.knockedOut) return s.residualPerTurbo;
        (uint256 f,) = _levels(s);
        return _intrinsicPerTurbo(s, _spot(s), f);
    }

    function _syncKnockOut(uint256 seriesId, SeriesState storage s) internal returns (bool) {
        if (s.knockedOut) return true;
        (uint256 f, uint256 b) = _levels(s);
        uint256 spot = _spot(s);
        if (!_touched(s, spot, b)) return false;
        s.knockedOut = true;
        s.active = false;
        s.residualPerTurbo = _intrinsicPerTurbo(s, spot, f);
        emit KnockedOut(seriesId, spot, s.residualPerTurbo);
        return true;
    }
}
