// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ITurboEngine} from "./interfaces/ITurboEngine.sol";

/// @title AgentGuard
/// @notice A ring-fenced account that lets AI agents trade turbos within hard limits set by its owner.
///
///         The limits live here, not in a prompt:
///         - an agent key can only open and close turbos on one immutable engine;
///         - it can never move USDG or turbos out of the guard (only the owner can withdraw);
///         - opens are capped per trade and per UTC day, by entry leverage and by an underlying allowlist;
///         - every agent key expires, and the owner can revoke it or pause the guard at any time.
///
///         A turbo can never be worth less than zero, so the most an agent can lose in one day is the
///         daily open limit (plus fees), no matter what the model decides.
contract AgentGuard is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 internal constant BPS = 10_000;

    struct Policy {
        uint64 expiresAt; // unix seconds; the key stops working at this time
        uint32 maxLeverageBps; // max effective leverage at entry in bps (30_000 = 3x)
        bool canClose; // may this agent close positions
        uint128 maxPerTrade; // max USDG for a single open (USDG native units)
        uint128 dailyLimit; // max USDG opened per UTC day (USDG native units)
    }

    struct Usage {
        uint64 day; // UTC day index: block.timestamp / 1 days
        uint192 spent; // USDG opened during `day`
    }

    ITurboEngine public immutable engine;
    IERC20 public immutable usdg;

    bool public paused;
    mapping(address agent => Policy) public policies;
    mapping(address agent => Usage) public usage;
    mapping(address underlying => bool) public allowedUnderlying;
    /// @notice USDG paid for the turbos of a series that the guard still holds (reduced pro rata on close).
    ///         Used for P&L display only; it is not adjusted when the owner withdraws turbo tokens directly.
    mapping(uint256 seriesId => uint256) public costBasis;

    event AgentSet(address indexed agent, Policy policy);
    event AgentRevoked(address indexed agent);
    event UnderlyingAllowed(address indexed underlying, bool allowed);
    event PausedSet(bool paused);
    event TurboOpened(
        address indexed agent,
        uint256 indexed seriesId,
        uint256 usdgIn,
        uint256 turbosOut,
        uint256 leverageBps
    );
    event TurboClosed(address indexed caller, uint256 indexed seriesId, uint256 turbosIn, uint256 usdgOut);
    event Withdrawn(address indexed token, uint256 amount, address indexed to);

    error NotAgent();
    error AgentExpired();
    error GuardPaused();
    error ZeroAmount();
    error InvalidPolicy();
    error ExceedsPerTrade(uint256 amount, uint256 maxPerTrade);
    error ExceedsDailyLimit(uint256 amount, uint256 remaining);
    error UnderlyingNotAllowed(address underlying);
    error SeriesNotTradable(uint256 seriesId);
    error LeverageTooHigh(uint256 leverageBps, uint256 maxLeverageBps);
    error CloseNotAllowed();
    error RenounceDisabled();

    constructor(address owner_, ITurboEngine engine_) Ownable(owner_) {
        engine = engine_;
        usdg = IERC20(engine_.usdg());
    }

    // ------------------------------------------------------------------ owner

    function setAgent(address agent, Policy calldata policy) external onlyOwner {
        if (
            agent == address(0) || policy.expiresAt <= block.timestamp || policy.maxLeverageBps < BPS
                || policy.maxPerTrade == 0 || policy.dailyLimit == 0 || policy.maxPerTrade > policy.dailyLimit
        ) revert InvalidPolicy();
        policies[agent] = policy;
        emit AgentSet(agent, policy);
    }

    function revokeAgent(address agent) external onlyOwner {
        delete policies[agent];
        emit AgentRevoked(agent);
    }

    function setUnderlyingAllowed(address underlying, bool allowed) external onlyOwner {
        allowedUnderlying[underlying] = allowed;
        emit UnderlyingAllowed(underlying, allowed);
    }

    /// @notice Kill switch: while paused, no agent can open or close anything.
    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedSet(paused_);
    }

    function withdraw(address token, uint256 amount, address to) external onlyOwner nonReentrant {
        IERC20(token).safeTransfer(to, amount);
        emit Withdrawn(token, amount, to);
    }

    /// @notice The owner can always close positions, even while paused.
    function ownerClose(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut)
        external
        onlyOwner
        nonReentrant
        returns (uint256)
    {
        return _close(seriesId, turbosIn, minUsdgOut);
    }

    /// @dev Renouncing would lock the funds forever, so it is disabled. Use transferOwnership instead.
    function renounceOwnership() public view override onlyOwner {
        revert RenounceDisabled();
    }

    // ------------------------------------------------------------------ agent

    function openTurbo(uint256 seriesId, uint256 usdgIn, uint256 minTurbosOut)
        external
        nonReentrant
        returns (uint256 turbosOut)
    {
        Policy memory p = _activePolicy(msg.sender);
        if (usdgIn == 0) revert ZeroAmount();
        if (usdgIn > p.maxPerTrade) revert ExceedsPerTrade(usdgIn, p.maxPerTrade);

        uint256 spent = _spentToday(msg.sender);
        uint256 remaining = p.dailyLimit > spent ? p.dailyLimit - spent : 0;
        if (usdgIn > remaining) revert ExceedsDailyLimit(usdgIn, remaining);

        ITurboEngine.Series memory s = engine.getSeries(seriesId);
        if (!s.active || s.knockedOut) revert SeriesNotTradable(seriesId);
        if (!allowedUnderlying[s.underlying]) revert UnderlyingNotAllowed(s.underlying);
        uint256 lev = _leverageBps(engine.spotPrice(seriesId), s.financingLevel, s.isLong);
        if (lev > p.maxLeverageBps) revert LeverageTooHigh(lev, p.maxLeverageBps);

        // Reserve the full amount first, then book what the engine actually took (it refunds unused budget).
        // Safe casts: the day index fits in uint64 for billions of years, and spent + usdgIn <= dailyLimit (uint128).
        uint64 day = uint64(block.timestamp / 1 days);
        // forge-lint: disable-next-line(unsafe-typecast)
        usage[msg.sender] = Usage({day: day, spent: uint192(spent + usdgIn)});

        uint256 balanceBefore = usdg.balanceOf(address(this));
        usdg.forceApprove(address(engine), usdgIn);
        turbosOut = engine.mint(seriesId, usdgIn, minTurbosOut, address(this));
        usdg.forceApprove(address(engine), 0);
        uint256 paid = balanceBefore - usdg.balanceOf(address(this));
        if (paid > usdgIn) revert ExceedsPerTrade(paid, usdgIn); // the engine may never take more than approved

        // forge-lint: disable-next-line(unsafe-typecast)
        usage[msg.sender] = Usage({day: day, spent: uint192(spent + paid)});
        costBasis[seriesId] += paid;
        emit TurboOpened(msg.sender, seriesId, paid, turbosOut, lev);
    }

    function closeTurbo(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut)
        external
        nonReentrant
        returns (uint256)
    {
        Policy memory p = _activePolicy(msg.sender);
        if (!p.canClose) revert CloseNotAllowed();
        return _close(seriesId, turbosIn, minUsdgOut);
    }

    // ------------------------------------------------------------------ views

    function remainingToday(address agent) public view returns (uint256) {
        uint256 limit = policies[agent].dailyLimit;
        uint256 spent = _spentToday(agent);
        return limit > spent ? limit - spent : 0;
    }

    function spentToday(address agent) external view returns (uint256) {
        return _spentToday(agent);
    }

    /// @notice Effective leverage of a series right now, in bps (type(uint256).max if out of the money).
    function leverageBps(uint256 seriesId) external view returns (uint256) {
        ITurboEngine.Series memory s = engine.getSeries(seriesId);
        return _leverageBps(engine.spotPrice(seriesId), s.financingLevel, s.isLong);
    }

    /// @notice Dry run of openTurbo for UIs and agents: returns whether it would pass and why not.
    function checkOpen(address agent, uint256 seriesId, uint256 usdgIn)
        external
        view
        returns (bool ok, string memory reason)
    {
        if (paused) return (false, "guard is paused by the owner");
        Policy memory p = policies[agent];
        if (p.expiresAt == 0) return (false, "address is not an authorized agent");
        if (block.timestamp >= p.expiresAt) return (false, "agent key has expired");
        if (usdgIn == 0) return (false, "amount is zero");
        if (usdgIn > p.maxPerTrade) return (false, "amount exceeds the per-trade limit");
        if (usdgIn > remainingToday(agent)) return (false, "amount exceeds the remaining daily limit");
        ITurboEngine.Series memory s = engine.getSeries(seriesId);
        if (!s.active || s.knockedOut) return (false, "series is knocked out or inactive");
        if (!allowedUnderlying[s.underlying]) return (false, "underlying is not on the allowlist");
        if (_leverageBps(engine.spotPrice(seriesId), s.financingLevel, s.isLong) > p.maxLeverageBps) {
            return (false, "leverage is above the agent's maximum");
        }
        if (usdg.balanceOf(address(this)) < usdgIn) return (false, "guard has not enough USDG");
        (bool mintable, string memory why) = engine.canMint(seriesId);
        if (!mintable) return (false, string.concat("engine: ", why));
        return (true, "");
    }

    // -------------------------------------------------------------- internals

    function _close(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut)
        internal
        returns (uint256 usdgOut)
    {
        if (turbosIn == 0) revert ZeroAmount();
        address turbo = engine.getSeries(seriesId).turbo;
        uint256 bal = IERC20(turbo).balanceOf(address(this));
        uint256 basis = costBasis[seriesId];
        if (bal > 0 && basis > 0) {
            costBasis[seriesId] = turbosIn >= bal ? 0 : basis - (basis * turbosIn / bal);
        }
        usdgOut = engine.redeem(seriesId, turbosIn, minUsdgOut, address(this));
        emit TurboClosed(msg.sender, seriesId, turbosIn, usdgOut);
    }

    function _activePolicy(address agent) internal view returns (Policy memory p) {
        if (paused) revert GuardPaused();
        p = policies[agent];
        if (p.expiresAt == 0) revert NotAgent();
        if (block.timestamp >= p.expiresAt) revert AgentExpired();
    }

    function _spentToday(address agent) internal view returns (uint256) {
        Usage memory u = usage[agent];
        return u.day == block.timestamp / 1 days ? u.spent : 0;
    }

    function _leverageBps(uint256 spot, uint256 financingLevel, bool isLong) internal pure returns (uint256) {
        if (isLong) {
            if (spot <= financingLevel) return type(uint256).max;
            return spot * BPS / (spot - financingLevel);
        }
        if (financingLevel <= spot) return type(uint256).max;
        return spot * BPS / (financingLevel - spot);
    }
}
