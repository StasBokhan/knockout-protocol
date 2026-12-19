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
///         - an agent key can only open, close and roll turbos on one immutable engine;
///         - it can never move USDG or turbos out of the guard (only the owner can withdraw);
///         - opens (and the USDG a roll may cost) are capped per trade and per UTC day, by entry leverage and
///           by an underlying allowlist;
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
    event TurboRolled(
        address indexed agent,
        uint256 indexed fromId,
        uint256 indexed toId,
        uint256 turbos,
        uint256 usdgOut,
        uint256 usdgIn,
        uint256 leverageBps
    );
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
        uint256 spent = _checkSpend(p, msg.sender, usdgIn);
        uint256 lev = _checkTarget(p, seriesId);

        // Reserve the full amount first, then book what the engine actually took (it refunds unused budget).
        _book(msg.sender, spent + usdgIn);
        uint256 balanceBefore = usdg.balanceOf(address(this));
        usdg.forceApprove(address(engine), usdgIn);
        turbosOut = engine.mint(seriesId, usdgIn, minTurbosOut, address(this));
        usdg.forceApprove(address(engine), 0);
        uint256 paid = balanceBefore - usdg.balanceOf(address(this));
        if (paid > usdgIn) revert ExceedsPerTrade(paid, usdgIn); // the engine may never take more than approved

        _book(msg.sender, spent + paid);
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

    /// @notice Moves a position into another series on the same underlying without a DEX trade: the size in the
    ///         underlying stays and the leverage changes. Moving to more leverage pays USDG into the guard; moving
    ///         to less costs USDG. Needs close permission, the target must pass the same checks as an open, and
    ///         `maxUsdgIn` counts against the per-trade and daily limits like an open.
    function rollTurbo(uint256 fromId, uint256 toId, uint256 turbosIn, uint256 maxUsdgIn, uint256 minUsdgOut)
        external
        nonReentrant
        returns (uint256 usdgOut, uint256 usdgIn)
    {
        Policy memory p = _activePolicy(msg.sender);
        if (!p.canClose) revert CloseNotAllowed();
        if (turbosIn == 0) revert ZeroAmount();
        uint256 spent = maxUsdgIn > 0 ? _checkSpend(p, msg.sender, maxUsdgIn) : _spentToday(msg.sender);
        uint256 lev = _checkTarget(p, toId);
        uint256 basis = _releaseBasis(fromId, turbosIn);

        _book(msg.sender, spent + maxUsdgIn); // reserve, then book what the roll actually cost
        uint256 paid;
        uint256 received;
        (usdgOut, usdgIn, paid, received) = _roll(fromId, toId, turbosIn, maxUsdgIn, minUsdgOut);
        _book(msg.sender, spent + paid);
        basis += paid;
        costBasis[toId] += basis > received ? basis - received : 0;
        emit TurboRolled(msg.sender, fromId, toId, turbosIn, usdgOut, usdgIn, lev);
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
        reason = _agentReason(agent);
        if (bytes(reason).length == 0 && usdgIn == 0) reason = "amount is zero";
        if (bytes(reason).length == 0) reason = _limitReason(agent, usdgIn);
        if (bytes(reason).length == 0) reason = _targetReason(agent, seriesId);
        if (bytes(reason).length != 0) return (false, reason);
        if (usdg.balanceOf(address(this)) < usdgIn) return (false, "guard has not enough USDG");
        (bool mintable, string memory why) = engine.canMint(seriesId);
        if (!mintable) return (false, string.concat("engine: ", why));
        return (true, "");
    }

    /// @notice Dry run of rollTurbo for UIs and agents: returns whether it would pass and why not.
    function checkRoll(address agent, uint256 fromId, uint256 toId, uint256 turbosIn, uint256 maxUsdgIn)
        external
        view
        returns (bool ok, string memory reason)
    {
        reason = _agentReason(agent);
        if (bytes(reason).length == 0 && !policies[agent].canClose) {
            reason = "agent may not close or roll positions";
        }
        if (bytes(reason).length == 0 && turbosIn == 0) reason = "amount is zero";
        if (bytes(reason).length == 0) reason = _limitReason(agent, maxUsdgIn);
        if (bytes(reason).length == 0) reason = _targetReason(agent, toId);
        if (bytes(reason).length != 0) return (false, reason);
        if (IERC20(engine.getSeries(fromId).turbo).balanceOf(address(this)) < turbosIn) {
            return (false, "guard holds fewer turbos of the source series");
        }
        (, uint256 cost,, string memory why) = engine.quoteRoll(fromId, toId, turbosIn);
        if (bytes(why).length != 0) return (false, string.concat("engine: ", why));
        if (cost > maxUsdgIn) return (false, "roll costs more than maxUsdgIn");
        if (usdg.balanceOf(address(this)) < cost) return (false, "guard has not enough USDG");
        return (true, "");
    }

    // -------------------------------------------------------------- internals

    /// @dev Per-trade and daily limits for spending `amount` USDG; returns what the agent spent today so far.
    function _checkSpend(Policy memory p, address agent, uint256 amount)
        internal
        view
        returns (uint256 spent)
    {
        if (amount > p.maxPerTrade) revert ExceedsPerTrade(amount, p.maxPerTrade);
        spent = _spentToday(agent);
        uint256 remaining = p.dailyLimit > spent ? p.dailyLimit - spent : 0;
        if (amount > remaining) revert ExceedsDailyLimit(amount, remaining);
    }

    /// @dev A series an agent may take a new position in: tradable, allowlisted and within its leverage limit.
    function _checkTarget(Policy memory p, uint256 seriesId) internal view returns (uint256 lev) {
        ITurboEngine.Series memory s = engine.getSeries(seriesId);
        if (!s.active || s.knockedOut) revert SeriesNotTradable(seriesId);
        if (!allowedUnderlying[s.underlying]) revert UnderlyingNotAllowed(s.underlying);
        lev = _leverageBps(engine.spotPrice(seriesId), s.financingLevel, s.isLong);
        if (lev > p.maxLeverageBps) revert LeverageTooHigh(lev, p.maxLeverageBps);
    }

    /// @dev Safe casts: the day index fits in uint64 for billions of years, and spent <= dailyLimit (uint128).
    function _book(address agent, uint256 spent) internal {
        // forge-lint: disable-next-line(unsafe-typecast)
        usage[agent] = Usage({day: uint64(block.timestamp / 1 days), spent: uint192(spent)});
    }

    /// @dev Removes the cost basis of `turbosIn` turbos of a series (pro rata) and returns it.
    function _releaseBasis(uint256 seriesId, uint256 turbosIn) internal returns (uint256 moved) {
        uint256 bal = IERC20(engine.getSeries(seriesId).turbo).balanceOf(address(this));
        uint256 basis = costBasis[seriesId];
        if (bal == 0 || basis == 0) return 0;
        moved = turbosIn >= bal ? basis : basis * turbosIn / bal;
        costBasis[seriesId] = basis - moved;
    }

    function _agentReason(address agent) internal view returns (string memory) {
        if (paused) return "guard is paused by the owner";
        Policy memory p = policies[agent];
        if (p.expiresAt == 0) return "address is not an authorized agent";
        if (block.timestamp >= p.expiresAt) return "agent key has expired";
        return "";
    }

    function _limitReason(address agent, uint256 usdgIn) internal view returns (string memory) {
        if (usdgIn > policies[agent].maxPerTrade) return "amount exceeds the per-trade limit";
        if (usdgIn > remainingToday(agent)) return "amount exceeds the remaining daily limit";
        return "";
    }

    function _targetReason(address agent, uint256 seriesId) internal view returns (string memory) {
        ITurboEngine.Series memory s = engine.getSeries(seriesId);
        if (!s.active || s.knockedOut) return "series is knocked out or inactive";
        if (!allowedUnderlying[s.underlying]) return "underlying is not on the allowlist";
        if (
            _leverageBps(engine.spotPrice(seriesId), s.financingLevel, s.isLong)
                > policies[agent].maxLeverageBps
        ) {
            return "leverage is above the agent's maximum";
        }
        return "";
    }

    /// @dev Calls the engine and measures what the guard actually paid or received from its USDG balance.
    function _roll(uint256 fromId, uint256 toId, uint256 turbosIn, uint256 maxUsdgIn, uint256 minUsdgOut)
        internal
        returns (uint256 usdgOut, uint256 usdgIn, uint256 paid, uint256 received)
    {
        uint256 before = usdg.balanceOf(address(this));
        usdg.forceApprove(address(engine), maxUsdgIn);
        (usdgOut, usdgIn) = engine.roll(fromId, toId, turbosIn, maxUsdgIn, minUsdgOut, address(this));
        usdg.forceApprove(address(engine), 0);
        uint256 afterRoll = usdg.balanceOf(address(this));
        if (afterRoll < before) paid = before - afterRoll;
        else received = afterRoll - before;
        if (paid > maxUsdgIn) revert ExceedsPerTrade(paid, maxUsdgIn); // the engine may never take more than approved
    }

    function _close(uint256 seriesId, uint256 turbosIn, uint256 minUsdgOut)
        internal
        returns (uint256 usdgOut)
    {
        if (turbosIn == 0) revert ZeroAmount();
        _releaseBasis(seriesId, turbosIn);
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
