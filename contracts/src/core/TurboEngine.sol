// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ITurboEngine} from "../interfaces/ITurboEngine.sol";
import {IPriceFeed} from "../interfaces/IPriceFeed.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {TurboToken, TurboTokenFactory} from "./TurboToken.sol";

interface ILendingVault {
    function asset() external view returns (address);
    function lend(uint256 amount) external;
    function availableToLend() external view returns (uint256);
}

/// @title TurboEngine
/// @notice Physically backed turbo longs on Robinhood Stock Tokens.
///
///         Minting `u` turbos buys `u` stock tokens on a DEX. The buyer pays the premium u * (S - F) plus a fee;
///         the LP vault lends the financing level u * F. The stock stays in the engine as collateral.
///         Redeeming sells the stock, repays u * F_t to the vault and pays the rest to the holder.
///         When the oracle price touches the barrier B (> F), anyone can knock the series out: the engine sells
///         all of its stock, repays the vault and keeps the residual for the holders.
///         Rolling moves turbos to another series on the same underlying without trading: the stock stays put and
///         only the difference in debt changes hands, so changing leverage costs no DEX fees.
///
///         Holders can never lose more than they paid. The vault is protected by the gap between B and F,
///         by price bands on every DEX execution, and by the insurance fund for gaps beyond the barrier.
///         F and B accrue the financing rate linearly, which is the interest the vault earns.
///
/// @dev    Units: prices and levels are USD per 1 underlying token with 18 decimals; USDG uses its native
///         decimals; 1 turbo (1e18) is backed by exactly 1 underlying token (ratio 1e18).
///         Invariants: units == turbo supply until knock-out; the stock balance per underlying equals its open
///         interest; the engine's USDG equals insurance + treasury + unclaimed residuals between calls.
contract TurboEngine is ITurboEngine, Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    uint256 internal constant BPS = 10_000;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant YEAR = 365 days;

    uint256 public constant MAX_FEE_BPS = 100; // 1% of notional
    uint256 public constant MAX_FINANCING_RATE = 0.5e18; // 50% a year
    uint256 public constant MAX_DEVIATION_BPS = 1_000; // 10%
    uint256 public constant MAX_LIVE_SERIES = 32;

    struct Market {
        bool enabled;
        bool paused; // emergency or holiday halt; blocks mint, redeem and knock-out
        uint32 maxStaleness; // seconds an oracle price stays usable for mint and redeem
        uint16 executionCostBps; // expected one-way DEX cost; sizes mints and redeem quotes
        uint16 maxDeviationBps; // mint and redeem fills must stay within this band of the oracle
        uint16 knockOutDeviationBps; // wider band for knock-out sales
        uint128 openInterestCap; // max underlying units held across all series
        uint128 openInterest; // underlying units currently held
    }

    /// @notice Trading window in seconds since Monday 00:00 UTC. Robinhood's 24/5 market runs from
    ///         Sunday 20:00 to Friday 20:00 New York time (01:00 Mon to 01:00 Sat UTC in winter).
    struct MarketHours {
        uint32 openSecond;
        uint32 closeSecond;
        bool alwaysOpen;
    }

    struct SeriesState {
        address turbo;
        address underlying;
        uint64 startTime;
        bool active;
        bool knockedOut;
        uint128 units; // underlying tokens held for the series (== turbo supply until knock-out)
        uint256 financingLevel0; // F at startTime
        uint256 barrier0; // B at startTime
        uint256 financingRate; // annual, 1e18 = 100%
        uint256 residual; // USDG kept for holders after a knock-out
    }

    IERC20 internal immutable _usdg;
    ILendingVault public immutable vault;
    TurboTokenFactory public immutable tokenFactory;
    /// @notice 10 ** (18 - USDG decimals): converts USD (1e18) into USDG units.
    uint256 public immutable usdgScale;

    IPriceFeed public priceFeed;
    ISwapAdapter public swapAdapter;
    address public guardian;
    /// @notice Bot key that keeps the ladder listed: it may create series and retire them, nothing else.
    ///         Lets the owner stay a cold wallet while listing runs unattended.
    address public keeper;
    MarketHours public marketHours;

    uint16 public mintFeeBps = 10;
    uint16 public redeemFeeBps = 10;
    uint16 public insuranceShareBps = 5_000;

    uint256 public insuranceFund;
    uint256 public treasury;
    uint256 public badDebtTotal;

    mapping(address underlying => Market) internal _markets;
    SeriesState[] internal _series;
    uint256[] internal _live;
    mapping(uint256 seriesId => uint256) internal _livePos; // index + 1, 0 = not live

    event MarketSet(
        address indexed underlying,
        uint32 maxStaleness,
        uint16 executionCostBps,
        uint16 maxDeviationBps,
        uint16 knockOutDeviationBps,
        uint128 openInterestCap
    );
    event MarketPausedSet(address indexed underlying, bool paused);
    event MarketHoursSet(uint32 openSecond, uint32 closeSecond, bool alwaysOpen);
    event FeesSet(uint16 mintFeeBps, uint16 redeemFeeBps, uint16 insuranceShareBps);
    event PriceFeedSet(address indexed priceFeed);
    event SwapAdapterSet(address indexed swapAdapter);
    event GuardianSet(address indexed guardian);
    event KeeperSet(address indexed keeper);
    event SeriesActiveSet(uint256 indexed seriesId, bool active);
    event MintExecuted(
        uint256 indexed seriesId, uint256 units, uint256 cost, uint256 borrowed, uint256 fee, uint256 refund
    );
    event RedeemExecuted(
        uint256 indexed seriesId, uint256 units, uint256 proceeds, uint256 repaid, uint256 fee
    );
    event RollExecuted(
        uint256 indexed fromId,
        uint256 indexed toId,
        uint256 units,
        uint256 repaid,
        uint256 borrowed,
        uint256 fee
    );
    event KnockOutSettled(
        uint256 indexed seriesId,
        uint256 units,
        uint256 proceeds,
        uint256 debt,
        uint256 insuranceUsed,
        uint256 badDebt,
        uint256 residual
    );
    event InsuranceFunded(address indexed from, uint256 amount);
    event TreasuryWithdrawn(address indexed to, uint256 amount);

    error UnknownSeries(uint256 seriesId);
    error SeriesInactive(uint256 seriesId);
    error SeriesKnockedOut(uint256 seriesId);
    error BarrierNotTouched(uint256 seriesId);
    error ZeroAmount();
    error ZeroOutput();
    error Slippage(uint256 out, uint256 minOut);
    error InvalidParams();
    error MarketNotEnabled(address underlying);
    error MarketIsPaused(address underlying);
    error MarketClosed();
    error OraclePaused(address underlying);
    error StalePrice(address underlying, uint256 updatedAt);
    error OpenInterestCapExceeded(uint256 units, uint256 available);
    error ExecutionOutOfBand(uint256 executionPrice, uint256 oraclePrice);
    error BarrierBufferTooSmall();
    error Undercollateralized(uint256 seriesId);
    error TooManyLiveSeries();
    error SwapMismatch();
    error RollRejected(string reason);
    error RollCostTooHigh(uint256 usdgIn, uint256 maxUsdgIn);
    error NotGuardian();
    error RenounceDisabled();

    constructor(
        IERC20 usdg_,
        ILendingVault vault_,
        IPriceFeed priceFeed_,
        ISwapAdapter swapAdapter_,
        address owner_
    ) Ownable(owner_) {
        if (vault_.asset() != address(usdg_)) revert InvalidParams();
        if (address(priceFeed_) == address(0) || address(swapAdapter_) == address(0)) revert InvalidParams();
        _usdg = usdg_;
        vault = vault_;
        usdgScale = 10 ** (18 - IERC20Metadata(address(usdg_)).decimals());
        priceFeed = priceFeed_;
        swapAdapter = swapAdapter_;
        tokenFactory = new TurboTokenFactory();
        marketHours = MarketHours({openSecond: 1 hours, closeSecond: 5 days + 1 hours, alwaysOpen: false});
    }

    // ===================================================================== admin

    /// @notice Lists a series. Owner or keeper; the checks below bound what a leaked keeper key could list.
    function createSeries(address underlying, uint256 financingLevel, uint256 barrier, uint256 financingRate)
        external
        returns (uint256 seriesId)
    {
        if (msg.sender != keeper) _checkOwner();
        Market storage m = _markets[underlying];
        if (!m.enabled) revert MarketNotEnabled(underlying);
        if (financingLevel == 0 || barrier <= financingLevel || financingRate > MAX_FINANCING_RATE) {
            revert InvalidParams();
        }
        if (!_bufferOk(financingLevel, barrier, m.knockOutDeviationBps)) revert BarrierBufferTooSmall();
        (uint256 spot,) = priceFeed.getPrice(underlying);
        if (spot <= barrier) revert InvalidParams(); // the series would be born knocked out

        seriesId = _series.length;
        address turbo = tokenFactory.deploy(underlying, seriesId);

        SeriesState storage s = _series.push();
        s.turbo = turbo;
        s.underlying = underlying;
        s.startTime = uint64(block.timestamp);
        s.active = true;
        s.financingLevel0 = financingLevel;
        s.barrier0 = barrier;
        s.financingRate = financingRate;
        _addLive(seriesId);

        emit SeriesCreated(seriesId, turbo, underlying, true);
    }

    /// @notice Opens or closes a series for new positions; holders can always redeem. The keeper may only close.
    function setActive(uint256 seriesId, bool active) external {
        if (active || msg.sender != keeper) _checkOwner();
        SeriesState storage s = _get(seriesId);
        if (s.knockedOut) revert SeriesKnockedOut(seriesId);
        s.active = active;
        if (active) _addLive(seriesId);
        else if (s.units == 0) _removeLive(seriesId);
        emit SeriesActiveSet(seriesId, active);
    }

    /// @notice Configures (and enables) a market. Bands must nest: execution cost <= mint/redeem band
    ///         <= knock-out band, and every live series keeps B * (1 - knock-out band) >= F.
    function setMarket(
        address underlying,
        uint32 maxStaleness,
        uint16 executionCostBps,
        uint16 maxDeviationBps,
        uint16 knockOutDeviationBps,
        uint128 openInterestCap
    ) external onlyOwner {
        if (
            underlying == address(0) || maxStaleness == 0 || executionCostBps > maxDeviationBps
                || maxDeviationBps > knockOutDeviationBps || knockOutDeviationBps > MAX_DEVIATION_BPS
        ) revert InvalidParams();
        uint256 n = _live.length;
        for (uint256 i; i < n; ++i) {
            SeriesState storage s = _series[_live[i]];
            if (s.underlying == underlying && !_bufferOk(s.financingLevel0, s.barrier0, knockOutDeviationBps))
            {
                revert BarrierBufferTooSmall();
            }
        }
        Market storage m = _markets[underlying];
        m.enabled = true;
        m.maxStaleness = maxStaleness;
        m.executionCostBps = executionCostBps;
        m.maxDeviationBps = maxDeviationBps;
        m.knockOutDeviationBps = knockOutDeviationBps;
        m.openInterestCap = openInterestCap;
        emit MarketSet(
            underlying, maxStaleness, executionCostBps, maxDeviationBps, knockOutDeviationBps, openInterestCap
        );
    }

    /// @notice The owner or the guardian can halt a market; only the owner can resume it.
    function setMarketPaused(address underlying, bool paused_) external {
        if (paused_) {
            if (msg.sender != owner() && msg.sender != guardian) revert NotGuardian();
        } else {
            _checkOwner();
        }
        _markets[underlying].paused = paused_;
        emit MarketPausedSet(underlying, paused_);
    }

    function setMarketHours(uint32 openSecond, uint32 closeSecond, bool alwaysOpen) external onlyOwner {
        if (!alwaysOpen && (openSecond >= closeSecond || closeSecond > 7 days)) revert InvalidParams();
        marketHours = MarketHours({openSecond: openSecond, closeSecond: closeSecond, alwaysOpen: alwaysOpen});
        emit MarketHoursSet(openSecond, closeSecond, alwaysOpen);
    }

    function setFees(uint16 mintBps, uint16 redeemBps, uint16 insuranceShare) external onlyOwner {
        if (mintBps > MAX_FEE_BPS || redeemBps > MAX_FEE_BPS || insuranceShare > BPS) revert InvalidParams();
        mintFeeBps = mintBps;
        redeemFeeBps = redeemBps;
        insuranceShareBps = insuranceShare;
        emit FeesSet(mintBps, redeemBps, insuranceShare);
    }

    function setPriceFeed(IPriceFeed priceFeed_) external onlyOwner {
        if (address(priceFeed_) == address(0)) revert InvalidParams();
        priceFeed = priceFeed_;
        emit PriceFeedSet(address(priceFeed_));
    }

    function setSwapAdapter(ISwapAdapter swapAdapter_) external onlyOwner {
        if (address(swapAdapter_) == address(0)) revert InvalidParams();
        swapAdapter = swapAdapter_;
        emit SwapAdapterSet(address(swapAdapter_));
    }

    function setGuardian(address guardian_) external onlyOwner {
        guardian = guardian_;
        emit GuardianSet(guardian_);
    }

    function setKeeper(address keeper_) external onlyOwner {
        keeper = keeper_;
        emit KeeperSet(keeper_);
    }

    function withdrawTreasury(address to, uint256 amount) external onlyOwner {
        if (amount > treasury) revert InvalidParams();
        treasury -= amount;
        _usdg.safeTransfer(to, amount);
        emit TreasuryWithdrawn(to, amount);
    }

    /// @notice Adds USDG to the insurance fund, which absorbs losses when a price gaps through a barrier.
    function fundInsurance(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _usdg.safeTransferFrom(msg.sender, address(this), amount);
        insuranceFund += amount;
        emit InsuranceFunded(msg.sender, amount);
    }

    /// @notice Emergency knock-out for when the DEX cannot fill inside the knock-out band. The barrier must
    ///         have been touched; the owner sets the minimum proceeds explicitly.
    function forceKnockOut(uint256 seriesId, uint256 minProceeds) external onlyOwner nonReentrant {
        SeriesState storage s = _get(seriesId);
        if (s.knockedOut) revert SeriesKnockedOut(seriesId);
        (uint256 spot,) = priceFeed.getPrice(s.underlying);
        (, uint256 b) = _levels(s);
        if (spot > b) revert BarrierNotTouched(seriesId);
        _knockOut(seriesId, s, spot, minProceeds);
    }

    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ===================================================================== trading

    /// @inheritdoc ITurboEngine
    /// @dev `usdgIn` is a budget: the turbos are sized from the oracle price plus the expected execution cost,
    ///      bought exact-out on the DEX, and whatever the fill did not use is refunded to msg.sender.
    ///      So `turbosOut` equals quoteMint(seriesId, usdgIn) as long as the oracle price does not change.
    function mint(uint256 seriesId, uint256 usdgIn, uint256 minTurbosOut, address to)
        external
        nonReentrant
        returns (uint256 turbosOut)
    {
        if (usdgIn == 0) revert ZeroAmount();
        SeriesState storage s = _get(seriesId);
        (uint256 spot, uint256 ask, uint256 f) = _mintPrices(seriesId, s);
        turbosOut = _unitsFor(usdgIn, ask, f);
        if (turbosOut == 0) revert ZeroOutput();
        if (turbosOut < minTurbosOut) revert Slippage(turbosOut, minTurbosOut);
        (uint256 cost, uint256 borrowed) = _buyBacking(seriesId, s, turbosOut, usdgIn, spot, ask, f);
        _settleMint(seriesId, s, to, usdgIn, turbosOut, cost, borrowed);
    }

    /// @inheritdoc ITurboEngine
    function redeem(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut, address to)
        external
        nonReentrant
        returns (uint256 usdgOut)
    {
        if (turbosIn == 0) revert ZeroAmount();
        SeriesState storage s = _get(seriesId);
        _knockOutIfTouched(seriesId, s);
        if (s.knockedOut) return _redeemResidual(seriesId, s, turbosIn, minUsdgOut, to);

        (uint256 proceeds, uint256 repay) = _sellBacking(seriesId, s, turbosIn);
        uint256 equity = proceeds - repay;
        uint256 fee = Math.min(Math.mulDiv(proceeds, redeemFeeBps, BPS, Math.Rounding.Ceil), equity);
        usdgOut = equity - fee;
        if (usdgOut < minUsdgOut) revert Slippage(usdgOut, minUsdgOut);
        _bookFee(fee);
        if (usdgOut > 0) _usdg.safeTransfer(to, usdgOut);
        emit Redeemed(seriesId, msg.sender, to, turbosIn, usdgOut);
        emit RedeemExecuted(seriesId, turbosIn, proceeds, repay, fee);
    }

    /// @inheritdoc ITurboEngine
    /// @dev Works outside market hours and on an old price: once the barrier has been touched it is final.
    ///      Blocked while the market is paused or the issuer has paused the oracle.
    function knockOut(uint256 seriesId) external nonReentrant {
        SeriesState storage s = _get(seriesId);
        if (s.knockedOut) revert SeriesKnockedOut(seriesId);
        if (_markets[s.underlying].paused) revert MarketIsPaused(s.underlying);
        if (priceFeed.isPaused(s.underlying)) revert OraclePaused(s.underlying);
        (uint256 spot,) = priceFeed.getPrice(s.underlying);
        (, uint256 b) = _levels(s);
        if (spot > b) revert BarrierNotTouched(seriesId);
        _knockOut(seriesId, s, spot, _knockOutMinProceeds(s, spot));
    }

    /// @inheritdoc ITurboEngine
    /// @dev No DEX trade: the stock backing stays in the engine and moves to the target series, the vault lends or
    ///      is repaid the difference between the two debts, and the holder receives or pays that difference less
    ///      one mint fee on the notional. No fill confirms the oracle here, so the target's barrier must clear the
    ///      oracle price by the market's execution band. Reverts with the same reason quoteRoll gives.
    function roll(
        uint256 fromId,
        uint256 toId,
        uint256 turbosIn,
        uint256 maxUsdgIn,
        uint256 minUsdgOut,
        address to
    ) external nonReentrant returns (uint256 usdgOut, uint256 usdgIn) {
        (string memory reason, uint256 repay, uint256 borrow, uint256 spot) =
            _rollCheck(fromId, toId, turbosIn);
        if (bytes(reason).length != 0) revert RollRejected(reason);
        uint256 fee = _rollFee(turbosIn, spot);
        _moveBacking(fromId, toId, turbosIn, repay, borrow);
        (usdgOut, usdgIn) = _settleRoll(repay, borrow, fee, maxUsdgIn, minUsdgOut, to);
        TurboToken(_series[toId].turbo).mint(to, turbosIn);
        emit Rolled(fromId, toId, msg.sender, to, turbosIn, usdgOut, usdgIn);
        emit RollExecuted(fromId, toId, turbosIn, repay, borrow, fee);
    }

    // ===================================================================== views

    function usdg() external view returns (address) {
        return address(_usdg);
    }

    function seriesCount() external view returns (uint256) {
        return _series.length;
    }

    function getSeries(uint256 seriesId) external view returns (Series memory out) {
        SeriesState storage s = _get(seriesId);
        (uint256 f, uint256 b) = _levels(s);
        bool touched = s.knockedOut;
        if (!touched) {
            try priceFeed.getPrice(s.underlying) returns (uint256 p, uint256) {
                touched = p <= b;
            } catch {}
        }
        out = Series({
            turbo: s.turbo,
            underlying: s.underlying,
            isLong: true,
            ratio: WAD,
            financingLevel: f,
            barrier: b,
            financingRate: s.financingRate,
            knockedOut: touched,
            active: s.active
        });
    }

    function spotPrice(uint256 seriesId) external view returns (uint256 price) {
        (price,) = priceFeed.getPrice(_get(seriesId).underlying);
    }

    function canMint(uint256 seriesId) external view returns (bool ok, string memory reason) {
        (reason,,) = _mintCheck(seriesId);
        ok = bytes(reason).length == 0;
    }

    /// @inheritdoc ITurboEngine
    /// @dev Exact as long as the oracle price is unchanged at mint time. `fee` is the expected fee.
    function quoteMint(uint256 seriesId, uint256 usdgIn)
        external
        view
        returns (uint256 turbosOut, uint256 fee)
    {
        (string memory reason, uint256 spot, uint256 f) = _mintCheck(seriesId);
        if (bytes(reason).length != 0 || usdgIn == 0) return (0, 0);
        uint256 ask = spot * (BPS + _markets[_series[seriesId].underlying].executionCostBps) / BPS;
        turbosOut = _unitsFor(usdgIn, ask, f);
        fee = Math.mulDiv(Math.mulDiv(turbosOut, ask, WAD * usdgScale), mintFeeBps, BPS, Math.Rounding.Ceil);
    }

    /// @inheritdoc ITurboEngine
    /// @dev Estimate at the oracle price minus the expected execution cost. After a knock-out it is exact.
    function quoteRedeem(uint256 seriesId, uint256 turbosIn)
        external
        view
        returns (uint256 usdgOut, uint256 fee)
    {
        SeriesState storage s = _get(seriesId);
        if (turbosIn == 0) return (0, 0);
        if (s.knockedOut) {
            uint256 supply = IERC20(s.turbo).totalSupply();
            if (supply == 0) return (0, 0);
            return (Math.mulDiv(s.residual, Math.min(turbosIn, supply), supply), 0);
        }
        uint256 spot;
        try priceFeed.getPrice(s.underlying) returns (uint256 p, uint256) {
            spot = p;
        } catch {
            return (0, 0);
        }
        (uint256 f, uint256 b) = _levels(s);
        uint256 units = Math.min(turbosIn, s.units);
        uint256 bid = spot * (BPS - _markets[s.underlying].executionCostBps) / BPS;
        if (spot <= b) {
            // A redeem now would knock the series out first and pay the residual.
            return (Math.mulDiv(units, bid > f ? bid - f : 0, WAD * usdgScale), 0);
        }
        uint256 proceeds = Math.mulDiv(units, bid, WAD * usdgScale);
        uint256 repay = _debtOf(s.units, f) - _debtOf(s.units - units, f);
        if (proceeds <= repay) return (0, 0);
        fee = Math.min(Math.mulDiv(proceeds, redeemFeeBps, BPS, Math.Rounding.Ceil), proceeds - repay);
        usdgOut = proceeds - repay - fee;
    }

    /// @inheritdoc ITurboEngine
    /// @dev Exact as long as the oracle price and the block time are unchanged (the price only sets the fee).
    function quoteRoll(uint256 fromId, uint256 toId, uint256 turbosIn)
        external
        view
        returns (uint256 usdgOut, uint256 usdgIn, uint256 fee, string memory reason)
    {
        uint256 repay;
        uint256 borrow;
        uint256 spot;
        (reason, repay, borrow, spot) = _rollCheck(fromId, toId, turbosIn);
        if (bytes(reason).length != 0) return (0, 0, 0, reason);
        if (borrow > repay && borrow - repay > vault.availableToLend()) {
            return (0, 0, 0, "LP vault has not enough free liquidity");
        }
        fee = _rollFee(turbosIn, spot);
        if (borrow >= repay + fee) usdgOut = borrow - repay - fee;
        else usdgIn = repay + fee - borrow;
    }

    /// @notice USDG owed to the vault across all live series, including accrued financing.
    function totalDebt() public view returns (uint256 total) {
        uint256 n = _live.length;
        for (uint256 i; i < n; ++i) {
            SeriesState storage s = _series[_live[i]];
            if (s.units == 0) continue;
            (uint256 f,) = _levels(s);
            total += _debtOf(s.units, f);
        }
    }

    /// @notice True if any series with open positions has touched its barrier without being knocked out,
    ///         or if a price cannot be read. The vault pauses deposits and withdrawals while this is true.
    function lossPending() external view returns (bool) {
        uint256 n = _live.length;
        for (uint256 i; i < n; ++i) {
            SeriesState storage s = _series[_live[i]];
            if (s.units == 0) continue;
            (, uint256 b) = _levels(s);
            try priceFeed.getPrice(s.underlying) returns (uint256 p, uint256) {
                if (p <= b) return true;
            } catch {
                return true;
            }
        }
        return false;
    }

    function isMarketOpen() public view returns (bool) {
        MarketHours memory h = marketHours;
        if (h.alwaysOpen) return true;
        uint256 sinceMonday = (block.timestamp + 3 days) % 7 days; // 1970-01-01 was a Thursday
        return sinceMonday >= h.openSecond && sinceMonday < h.closeSecond;
    }

    function marketOf(address underlying) external view returns (Market memory) {
        return _markets[underlying];
    }

    function seriesInfo(uint256 seriesId) external view returns (SeriesState memory) {
        return _get(seriesId);
    }

    function levels(uint256 seriesId) external view returns (uint256 financingLevel, uint256 barrier) {
        return _levels(_get(seriesId));
    }

    function debtOf(uint256 seriesId) external view returns (uint256) {
        SeriesState storage s = _get(seriesId);
        if (s.knockedOut) return 0;
        (uint256 f,) = _levels(s);
        return _debtOf(s.units, f);
    }

    function liveSeries() external view returns (uint256[] memory) {
        return _live;
    }

    // ===================================================================== internals

    function _get(uint256 seriesId) internal view returns (SeriesState storage) {
        if (seriesId >= _series.length) revert UnknownSeries(seriesId);
        return _series[seriesId];
    }

    /// @dev Financing accrues linearly; B moves with F, so the B/F buffer never shrinks.
    function _levels(SeriesState storage s) internal view returns (uint256 f, uint256 b) {
        uint256 factor = WAD + s.financingRate * (block.timestamp - s.startTime) / YEAR;
        f = s.financingLevel0 * factor / WAD;
        b = s.barrier0 * factor / WAD;
    }

    /// @dev USDG debt for `units` at financing level `f`, rounded up in the vault's favour. Debt changes are
    ///      always computed as differences of this function, so vault accounting never drifts.
    function _debtOf(uint256 units, uint256 f) internal view returns (uint256) {
        return Math.mulDiv(units, f, WAD * usdgScale, Math.Rounding.Ceil);
    }

    /// @dev Turbos for a budget: units * (ask * (1 + fee) - F) <= usdgIn.
    function _unitsFor(uint256 usdgIn, uint256 ask, uint256 f) internal view returns (uint256) {
        uint256 perUnit = ask * (BPS + mintFeeBps) / BPS - f;
        return Math.mulDiv(usdgIn * usdgScale, WAD, perUnit);
    }

    function _bufferOk(uint256 f, uint256 b, uint256 knockOutBps) internal pure returns (bool) {
        return b * (BPS - knockOutBps) >= f * BPS;
    }

    function _tradablePrice(address underlying, Market storage m) internal view returns (uint256 spot) {
        if (m.paused) revert MarketIsPaused(underlying);
        if (!isMarketOpen()) revert MarketClosed();
        if (priceFeed.isPaused(underlying)) revert OraclePaused(underlying);
        uint256 updatedAt;
        (spot, updatedAt) = priceFeed.getPrice(underlying);
        if (updatedAt + m.maxStaleness < block.timestamp) revert StalePrice(underlying, updatedAt);
    }

    function _mintCheck(uint256 seriesId)
        internal
        view
        returns (string memory reason, uint256 spot, uint256 f)
    {
        (reason, spot, f,) = _tradeCheck(seriesId);
        if (bytes(reason).length != 0) return (reason, 0, 0);
        Market storage m = _markets[_series[seriesId].underlying];
        if (m.openInterest >= m.openInterestCap) return ("open interest cap is reached", 0, 0);
        if (vault.availableToLend() == 0) return ("LP vault has no free liquidity", 0, 0);
    }

    /// @dev Whether a series can take on new positions right now (mint or roll into it), and why not.
    function _tradeCheck(uint256 seriesId)
        internal
        view
        returns (string memory reason, uint256 spot, uint256 f, uint256 b)
    {
        SeriesState storage s = _get(seriesId);
        if (s.knockedOut) return ("series is knocked out", 0, 0, 0);
        if (!s.active) return ("series is inactive", 0, 0, 0);
        Market storage m = _markets[s.underlying];
        if (!m.enabled) return ("market is not enabled", 0, 0, 0);
        if (m.paused) return ("market is paused", 0, 0, 0);
        if (!isMarketOpen()) return ("market is closed (stock tokens trade 24/5)", 0, 0, 0);
        try priceFeed.isPaused(s.underlying) returns (bool p) {
            if (p) return ("oracle is paused by the issuer (corporate action)", 0, 0, 0);
        } catch {
            return ("price is unavailable", 0, 0, 0);
        }
        uint256 updatedAt;
        try priceFeed.getPrice(s.underlying) returns (uint256 p, uint256 t) {
            (spot, updatedAt) = (p, t);
        } catch {
            return ("price is unavailable", 0, 0, 0);
        }
        if (updatedAt + m.maxStaleness < block.timestamp) return ("oracle price is stale", 0, 0, 0);
        (f, b) = _levels(s);
        if (spot <= b) return ("knock-out barrier has been touched", 0, 0, 0);
    }

    /// @dev Buys must fill within the band around the oracle on both sides. A fill far below the oracle means
    ///      the oracle is stale or the pool is off, and the vault would lend against a misread price.
    function _checkBuyBand(uint256 usdgAmount, uint256 units, uint256 spot, uint256 bandBps) internal view {
        uint256 executionPrice = Math.mulDiv(usdgAmount * usdgScale, WAD, units);
        if (executionPrice < spot * (BPS - bandBps) / BPS || executionPrice > spot * (BPS + bandBps) / BPS) {
            revert ExecutionOutOfBand(executionPrice, spot);
        }
    }

    function _mintPrices(uint256 seriesId, SeriesState storage s)
        internal
        view
        returns (uint256 spot, uint256 ask, uint256 f)
    {
        if (s.knockedOut) revert SeriesKnockedOut(seriesId);
        if (!s.active) revert SeriesInactive(seriesId);
        Market storage m = _markets[s.underlying];
        if (!m.enabled) revert MarketNotEnabled(s.underlying);
        spot = _tradablePrice(s.underlying, m);
        uint256 b;
        (f, b) = _levels(s);
        if (spot <= b) revert SeriesKnockedOut(seriesId);
        ask = spot * (BPS + m.executionCostBps) / BPS;
    }

    /// @dev Borrows F for the new units, pulls the buyer's budget and buys the stock exact-out.
    function _buyBacking(
        uint256 seriesId,
        SeriesState storage s,
        uint256 units,
        uint256 usdgIn,
        uint256 spot,
        uint256 ask,
        uint256 f
    ) internal returns (uint256 cost, uint256 borrowed) {
        Market storage m = _markets[s.underlying];
        uint256 room = m.openInterestCap > m.openInterest ? m.openInterestCap - m.openInterest : 0;
        if (units > room) revert OpenInterestCapExceeded(units, room);

        borrowed = _debtOf(s.units + units, f) - _debtOf(s.units, f);
        _usdg.safeTransferFrom(msg.sender, address(this), usdgIn);
        // Borrow before recording the debt: the vault checks utilization against the debt before this loan.
        vault.lend(borrowed);
        s.units += units.toUint128();
        m.openInterest += units.toUint128(); // units <= room <= cap

        uint256 maxIn =
            Math.min(Math.mulDiv(units, ask, WAD * usdgScale, Math.Rounding.Ceil), usdgIn + borrowed);
        cost = _buy(s.underlying, units, maxIn);
        _checkBuyBand(cost, units, spot, m.maxDeviationBps);
        if (cost <= borrowed) revert Undercollateralized(seriesId);
    }

    /// @dev The buyer pays the premium actually filled plus the fee; the rest of the budget goes back.
    function _settleMint(
        uint256 seriesId,
        SeriesState storage s,
        address to,
        uint256 usdgIn,
        uint256 units,
        uint256 cost,
        uint256 borrowed
    ) internal {
        uint256 premium = cost - borrowed;
        uint256 fee = Math.min(Math.mulDiv(cost, mintFeeBps, BPS, Math.Rounding.Ceil), usdgIn - premium);
        uint256 refund = usdgIn - premium - fee;
        _bookFee(fee);
        TurboToken(s.turbo).mint(to, units);
        if (refund > 0) _usdg.safeTransfer(msg.sender, refund);
        emit Minted(seriesId, msg.sender, to, premium + fee, units);
        emit MintExecuted(seriesId, units, cost, borrowed, fee, refund);
    }

    function _knockOutIfTouched(uint256 seriesId, SeriesState storage s) internal {
        if (s.knockedOut || _markets[s.underlying].paused || priceFeed.isPaused(s.underlying)) return;
        (uint256 p,) = priceFeed.getPrice(s.underlying);
        (, uint256 b) = _levels(s);
        if (p <= b) _knockOut(seriesId, s, p, _knockOutMinProceeds(s, p));
    }

    /// @dev Burns the turbos, sells their stock inside the band and repays the vault.
    function _sellBacking(uint256 seriesId, SeriesState storage s, uint256 turbosIn)
        internal
        returns (uint256 proceeds, uint256 repay)
    {
        Market storage m = _markets[s.underlying];
        uint256 spot = _tradablePrice(s.underlying, m);
        (uint256 f,) = _levels(s);

        TurboToken(s.turbo).burn(msg.sender, turbosIn); // reverts if the caller holds less
        uint256 unitsAfter = s.units - turbosIn; // turbosIn <= supply == units
        repay = _debtOf(s.units, f) - _debtOf(unitsAfter, f);

        // Sell while the series still carries the debt, so the vault's books stay consistent during the swap.
        uint256 minProceeds = Math.mulDiv(turbosIn, spot * (BPS - m.maxDeviationBps) / BPS, WAD * usdgScale);
        proceeds = _sell(s.underlying, turbosIn, minProceeds);
        if (proceeds < repay) revert Undercollateralized(seriesId);

        s.units = unitsAfter.toUint128();
        m.openInterest -= turbosIn.toUint128(); // turbosIn <= units <= open interest
        if (unitsAfter == 0 && !s.active) _removeLive(seriesId);
        _usdg.safeTransfer(address(vault), repay);
    }

    /// @dev Exact-out buy. The fill is measured from balances, so a faulty adapter cannot misreport it.
    function _buy(address underlying, uint256 units, uint256 maxIn) internal returns (uint256 cost) {
        uint256 usdgBefore = _usdg.balanceOf(address(this));
        uint256 stockBefore = IERC20(underlying).balanceOf(address(this));
        _usdg.forceApprove(address(swapAdapter), maxIn);
        swapAdapter.buyExactOut(address(_usdg), underlying, units, maxIn, address(this));
        _usdg.forceApprove(address(swapAdapter), 0);
        cost = usdgBefore - _usdg.balanceOf(address(this));
        if (IERC20(underlying).balanceOf(address(this)) - stockBefore != units || cost > maxIn) {
            revert SwapMismatch();
        }
    }

    /// @dev Exact-in sell with the same balance checks.
    function _sell(address underlying, uint256 units, uint256 minProceeds)
        internal
        returns (uint256 proceeds)
    {
        uint256 usdgBefore = _usdg.balanceOf(address(this));
        uint256 stockBefore = IERC20(underlying).balanceOf(address(this));
        IERC20(underlying).forceApprove(address(swapAdapter), units);
        swapAdapter.sellExactIn(underlying, address(_usdg), units, minProceeds, address(this));
        IERC20(underlying).forceApprove(address(swapAdapter), 0);
        proceeds = _usdg.balanceOf(address(this)) - usdgBefore;
        if (stockBefore - IERC20(underlying).balanceOf(address(this)) != units || proceeds < minProceeds) {
            revert SwapMismatch();
        }
    }

    function _knockOutMinProceeds(SeriesState storage s, uint256 spot) internal view returns (uint256) {
        uint256 bandBps = _markets[s.underlying].knockOutDeviationBps;
        return Math.mulDiv(s.units, spot * (BPS - bandBps) / BPS, WAD * usdgScale);
    }

    function _knockOut(uint256 seriesId, SeriesState storage s, uint256 spot, uint256 minProceeds) internal {
        (uint256 f, uint256 b) = _levels(s);
        uint128 units = s.units;
        uint256 debt = _debtOf(units, f);

        s.knockedOut = true;
        s.active = false;
        // Sell while the debt is still booked, so the vault's books stay consistent during the swap.
        uint256 proceeds = units > 0 ? _sell(s.underlying, units, minProceeds) : 0;

        // Freeze the series at its knock-out levels and close out its stock and debt.
        s.units = 0;
        s.financingLevel0 = f;
        s.barrier0 = b;
        s.financingRate = 0;
        s.startTime = uint64(block.timestamp);
        _markets[s.underlying].openInterest -= units;
        _removeLive(seriesId);

        uint256 residual;
        uint256 insuranceUsed;
        uint256 badDebt;
        if (proceeds >= debt) {
            residual = proceeds - debt;
            if (debt > 0) _usdg.safeTransfer(address(vault), debt);
        } else {
            uint256 shortfall = debt - proceeds;
            insuranceUsed = Math.min(shortfall, insuranceFund);
            insuranceFund -= insuranceUsed;
            badDebt = shortfall - insuranceUsed;
            badDebtTotal += badDebt;
            _usdg.safeTransfer(address(vault), proceeds + insuranceUsed);
        }
        s.residual = residual;

        uint256 supply = IERC20(s.turbo).totalSupply();
        uint256 residualPerTurbo = supply == 0 ? 0 : Math.mulDiv(residual * usdgScale, WAD, supply);
        emit KnockedOut(seriesId, spot, residualPerTurbo);
        emit KnockOutSettled(seriesId, units, proceeds, debt, insuranceUsed, badDebt, residual);
    }

    function _redeemResidual(
        uint256 seriesId,
        SeriesState storage s,
        uint256 turbosIn,
        uint256 minUsdgOut,
        address to
    ) internal returns (uint256 usdgOut) {
        uint256 supply = IERC20(s.turbo).totalSupply();
        TurboToken(s.turbo).burn(msg.sender, turbosIn); // reverts if the caller holds less
        usdgOut = Math.mulDiv(s.residual, turbosIn, supply); // the last holder receives the rounding dust
        s.residual -= usdgOut;
        if (usdgOut < minUsdgOut) revert Slippage(usdgOut, minUsdgOut);
        if (usdgOut > 0) _usdg.safeTransfer(to, usdgOut);
        emit Redeemed(seriesId, msg.sender, to, turbosIn, usdgOut);
    }

    /// @dev Why a roll cannot happen right now ("" if it can), and the debt it moves.
    function _rollCheck(uint256 fromId, uint256 toId, uint256 turbosIn)
        internal
        view
        returns (string memory reason, uint256 repay, uint256 borrow, uint256 spot)
    {
        SeriesState storage src = _get(fromId);
        SeriesState storage dst = _get(toId);
        if (turbosIn == 0) return ("amount is zero", 0, 0, 0);
        if (fromId == toId) return ("source and target are the same series", 0, 0, 0);
        if (src.underlying != dst.underlying) return ("series have different underlyings", 0, 0, 0);
        if (src.knockedOut) return ("source series is knocked out", 0, 0, 0);
        if (turbosIn > src.units) return ("amount exceeds the source series' open turbos", 0, 0, 0);
        uint256 fTo;
        uint256 bTo;
        (reason, spot, fTo, bTo) = _tradeCheck(toId);
        if (bytes(reason).length != 0) return (string.concat("target ", reason), 0, 0, 0);
        (uint256 fFrom, uint256 bFrom) = _levels(src);
        if (spot <= bFrom) return ("source series has touched its barrier and will be knocked out", 0, 0, 0);
        if (!_clearsBand(spot, bTo, _markets[dst.underlying].maxDeviationBps)) {
            return ("target barrier is too close to the price", 0, 0, 0);
        }
        (repay, borrow) = _rollDebts(src, dst, turbosIn, fFrom, fTo);
    }

    /// @dev Burns the turbos and moves their stock backing and debt to the target series.
    function _moveBacking(uint256 fromId, uint256 toId, uint256 turbosIn, uint256 repay, uint256 borrow)
        internal
    {
        SeriesState storage src = _series[fromId];
        TurboToken(src.turbo).burn(msg.sender, turbosIn); // reverts if the caller holds less
        // Borrow before the debt moves: the vault checks utilization against the debt before this loan.
        if (borrow > repay) vault.lend(borrow - repay);
        src.units -= turbosIn.toUint128(); // turbosIn <= supply == units
        _series[toId].units += turbosIn.toUint128();
        if (src.units == 0 && !src.active) _removeLive(fromId);
    }

    /// @dev Settles the debt difference: the holder receives the extra loan or pays the repayment, less the fee.
    function _settleRoll(
        uint256 repay,
        uint256 borrow,
        uint256 fee,
        uint256 maxUsdgIn,
        uint256 minUsdgOut,
        address to
    ) internal returns (uint256 usdgOut, uint256 usdgIn) {
        if (borrow >= repay + fee) {
            usdgOut = borrow - repay - fee;
            if (usdgOut < minUsdgOut) revert Slippage(usdgOut, minUsdgOut);
        } else {
            usdgIn = repay + fee - borrow;
            if (minUsdgOut > 0) revert Slippage(0, minUsdgOut);
            if (usdgIn > maxUsdgIn) revert RollCostTooHigh(usdgIn, maxUsdgIn);
            _usdg.safeTransferFrom(msg.sender, address(this), usdgIn);
        }
        if (repay > borrow) _usdg.safeTransfer(address(vault), repay - borrow);
        _bookFee(fee);
        if (usdgOut > 0) _usdg.safeTransfer(to, usdgOut);
    }

    /// @dev Debt released by the source series and taken on by the target, as differences of `_debtOf`.
    function _rollDebts(
        SeriesState storage src,
        SeriesState storage dst,
        uint256 units,
        uint256 fFrom,
        uint256 fTo
    ) internal view returns (uint256 repay, uint256 borrow) {
        repay = _debtOf(src.units, fFrom) - _debtOf(src.units - units, fFrom);
        borrow = _debtOf(dst.units + units, fTo) - _debtOf(dst.units, fTo);
    }

    /// @dev One mint fee on the notional moved.
    function _rollFee(uint256 units, uint256 spot) internal view returns (uint256) {
        return Math.mulDiv(Math.mulDiv(units, spot, WAD * usdgScale), mintFeeBps, BPS, Math.Rounding.Ceil);
    }

    function _clearsBand(uint256 spot, uint256 barrier, uint256 bandBps) internal pure returns (bool) {
        return spot * (BPS - bandBps) / BPS > barrier;
    }

    function _bookFee(uint256 fee) internal {
        if (fee == 0) return;
        uint256 toInsurance = fee * insuranceShareBps / BPS;
        insuranceFund += toInsurance;
        treasury += fee - toInsurance;
    }

    function _addLive(uint256 seriesId) internal {
        if (_livePos[seriesId] != 0) return;
        if (_live.length >= MAX_LIVE_SERIES) revert TooManyLiveSeries();
        _live.push(seriesId);
        _livePos[seriesId] = _live.length;
    }

    function _removeLive(uint256 seriesId) internal {
        uint256 pos = _livePos[seriesId];
        if (pos == 0) return;
        uint256 last = _live[_live.length - 1];
        _live[pos - 1] = last;
        _livePos[last] = pos;
        _live.pop();
        delete _livePos[seriesId];
    }
}
