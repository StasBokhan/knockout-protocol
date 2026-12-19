// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {RobinhoodMainnet as RH} from "../RobinhoodMainnet.sol";
import {ChainlinkPriceFeed, AggregatorV3Interface} from "../../src/oracles/ChainlinkPriceFeed.sol";
import {UniswapV4Adapter, IPoolManager} from "../../src/swap/UniswapV4Adapter.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";
import {TurboEngine, ILendingVault} from "../../src/core/TurboEngine.sol";
import {AgentGuard} from "../../src/AgentGuard.sol";
import {AgentGuardFactory} from "../../src/AgentGuardFactory.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";

/// @notice Robinhood Chain mainnet deployment (chain id 4663), sized as a closed pilot.
///
///         Real SPY, real USDG, the three hookless Uniswap v4 SPY/USDG pools and Chainlink's RHSPY/USD feed.
///         The deployer is a throwaway key: it configures everything, then hands ownership of every contract to
///         OWNER_ADDRESS with a two-step transfer (the owner accepts from their own wallet). After that the deployer
///         has no rights. KEEPER_ADDRESS gets the engine's keeper role only: list and retire series.
///
///         Pilot limits, all changeable by the owner later without a redeploy:
///           - LP vault deposit cap PILOT_DEPOSIT_CAP (USDG, 6 decimals; default 2,000) and 80% max utilization,
///           - open interest cap PILOT_OI_CAP (SPY, 18 decimals; default 2 SPY, about $1,460 of stock),
///           - series at LEVELS leverage (default 3,5,10).
///
///         Env: MAINNET_DEPLOYER_PK, OWNER_ADDRESS, KEEPER_ADDRESS; optional AGENT_ADDRESS (an AI agent key the
///              guard lets trade 50 USDG per trade, 150 per day, up to 10x), KEEPER_GAS and AGENT_GAS (wei sent to
///              those keys if they hold less), DEPLOYMENT_OUT.
/// @dev scripts/mainnet-deploy.sh runs this; scripts/mainnet-rehearsal.sh runs it on a local fork first.
contract DeployMainnet is Script {
    // Market parameters, measured on mainnet (docs/MAINNET.md):
    // the RHSPY/USD feed moves in 0.5% steps with a 24h heartbeat during the 24/5 session (longest gap seen in a
    // week: 21.7h), and posts a fresh round at the Sunday 20:00 New York open.
    uint32 internal constant MAX_STALENESS = 26 hours;
    // The pools trade continuously while the feed lags by up to 0.5%, so sizing assumes fills up to 0.6% above the
    // oracle (lag plus fees on a routed order); the unused budget is refunded. Fills must stay within 1.5% of the
    // oracle, knock-out sales within 4%.
    uint16 internal constant EXECUTION_COST_BPS = 60;
    uint16 internal constant MAX_DEVIATION_BPS = 150;
    uint16 internal constant KNOCK_OUT_DEVIATION_BPS = 400;
    uint256 internal constant FINANCING_RATE = 0.07e18;
    uint256 internal constant BARRIER_BUFFER_PCT = 105; // B = 1.05 F, so B * (1 - 4%) >= F

    struct Config {
        uint256 pk;
        address deployer;
        address owner;
        address keeper;
        address agent;
        uint256 depositCap;
        uint256 maxUtilizationBps;
        uint128 openInterestCap;
        uint256[] levels;
        uint256 keeperGas;
        uint256 agentGas;
        string out;
    }

    struct Deployed {
        ChainlinkPriceFeed oracle;
        UniswapV4Adapter dex;
        LPVault vault;
        TurboEngine engine;
        AgentGuardFactory factory;
        AgentGuard guard;
        uint256 spot;
    }

    function run() external {
        require(block.chainid == RH.CHAIN_ID, "run against Robinhood Chain mainnet (or a local fork of it)");
        Config memory c = _config();

        vm.startBroadcast(c.pk);
        Deployed memory d = _deployCore(c);
        _listSeries(d, c.levels);
        _deployGuard(d, c.agent);
        _topUp(c.keeper, c.keeperGas);
        if (c.agent != address(0)) _topUp(c.agent, c.agentGas);
        _handOver(d, c.owner);
        vm.stopBroadcast();

        _write(d, c);
        _log(d, c);
    }

    function _config() internal view returns (Config memory c) {
        c.pk = vm.envUint("MAINNET_DEPLOYER_PK");
        c.deployer = vm.addr(c.pk);
        c.owner = vm.envAddress("OWNER_ADDRESS");
        c.keeper = vm.envAddress("KEEPER_ADDRESS");
        c.agent = vm.envOr("AGENT_ADDRESS", address(0));
        // The deployer key is throwaway: it must end up with no rights at all.
        require(c.owner != address(0) && c.owner != c.deployer, "OWNER_ADDRESS must be your own wallet");
        require(
            c.keeper != address(0) && c.keeper != c.deployer && c.keeper != c.owner, "KEEPER_ADDRESS: own key"
        );
        require(c.agent != c.deployer && c.agent != c.owner, "AGENT_ADDRESS: own key");

        c.depositCap = vm.envOr("PILOT_DEPOSIT_CAP", uint256(2_000e6));
        c.maxUtilizationBps = vm.envOr("MAX_UTILIZATION_BPS", uint256(8_000));
        uint256 oiCap = vm.envOr("PILOT_OI_CAP", uint256(2e18));
        require(oiCap <= type(uint128).max, "PILOT_OI_CAP too large");
        // forge-lint: disable-next-line(unsafe-typecast)
        c.openInterestCap = uint128(oiCap); // bounded by the require above
        uint256[] memory defaultLevels = new uint256[](3);
        (defaultLevels[0], defaultLevels[1], defaultLevels[2]) = (3, 5, 10);
        c.levels = vm.envOr("LEVELS", ",", defaultLevels);
        c.keeperGas = vm.envOr("KEEPER_GAS", uint256(0.002 ether));
        c.agentGas = vm.envOr("AGENT_GAS", uint256(0.0005 ether));
        c.out = vm.envOr("DEPLOYMENT_OUT", string("./deployments/mainnet.json"));
    }

    function _deployCore(Config memory c) internal returns (Deployed memory d) {
        // No L2 sequencer uptime feed exists for Robinhood Chain (Chainlink lists none), so that check is off.
        d.oracle = new ChainlinkPriceFeed(c.deployer, AggregatorV3Interface(address(0)), 0);
        d.oracle.setFeed(RH.SPY, AggregatorV3Interface(RH.RHSPY_USD_FEED), 100e18, 5_000e18, true);
        (d.spot,) = d.oracle.getPrice(RH.SPY);

        d.dex = new UniswapV4Adapter(IPoolManager(RH.POOL_MANAGER), c.deployer);
        d.dex
            .setRoute(
                RH.spyUsdgPools(),
                RH.SPY_ROUTE_MIN_CHUNK_SPY,
                RH.SPY_ROUTE_MIN_CHUNK_USDG,
                RH.SPY_ROUTE_MAX_CHUNKS
            );

        d.vault = new LPVault(IERC20(RH.USDG), c.deployer, c.depositCap, c.maxUtilizationBps);
        d.engine =
            new TurboEngine(IERC20(RH.USDG), ILendingVault(address(d.vault)), d.oracle, d.dex, c.deployer);
        d.vault.setEngine(ILendingEngine(address(d.engine)));
        // Market hours stay at the constructor's 24/5 window (Mon 01:00 to Sat 01:00 UTC, New York winter time).
        d.engine
            .setMarket(
                RH.SPY,
                MAX_STALENESS,
                EXECUTION_COST_BPS,
                MAX_DEVIATION_BPS,
                KNOCK_OUT_DEVIATION_BPS,
                c.openInterestCap
            );
        d.engine.setKeeper(c.keeper);
    }

    function _listSeries(Deployed memory d, uint256[] memory levels) internal {
        for (uint256 i; i < levels.length; i++) {
            require(levels[i] > 1 && levels[i] <= 20, "LEVELS: between 2x and 20x");
            uint256 f = d.spot * (levels[i] - 1) / levels[i];
            d.engine.createSeries(RH.SPY, f, f * BARRIER_BUFFER_PCT / 100, FINANCING_RATE);
        }
    }

    function _deployGuard(Deployed memory d, address agent) internal {
        d.factory = new AgentGuardFactory();
        d.guard = d.factory.createGuard(ITurboEngine(address(d.engine)));
        d.guard.setUnderlyingAllowed(RH.SPY, true);
        if (agent == address(0)) return;
        d.guard
            .setAgent(
                agent,
                AgentGuard.Policy({
                    expiresAt: uint64(block.timestamp + 30 days),
                    maxLeverageBps: 100_000,
                    canClose: true,
                    maxPerTrade: 50e6,
                    dailyLimit: 150e6
                })
            );
    }

    function _topUp(address who, uint256 target) internal {
        if (who.balance >= target) return;
        (bool ok,) = payable(who).call{value: target - who.balance}("");
        require(ok, "gas top-up failed");
    }

    /// @dev Two-step: nothing changes hands until the owner calls acceptOwnership() on each contract.
    function _handOver(Deployed memory d, address owner) internal {
        Ownable2Step(address(d.oracle)).transferOwnership(owner);
        Ownable2Step(address(d.dex)).transferOwnership(owner);
        Ownable2Step(address(d.vault)).transferOwnership(owner);
        Ownable2Step(address(d.engine)).transferOwnership(owner);
        Ownable2Step(address(d.guard)).transferOwnership(owner);
    }

    function _write(Deployed memory d, Config memory c) internal {
        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "deployBlock", block.number);
        vm.serializeBool(key, "pilot", true);
        vm.serializeAddress(key, "owner", c.owner);
        vm.serializeAddress(key, "deployer", c.deployer);
        vm.serializeAddress(key, "keeper", c.keeper);
        vm.serializeAddress(key, "agent", c.agent);
        address[] memory allowlist = new address[](c.agent == address(0) ? 1 : 2);
        allowlist[0] = c.owner;
        if (c.agent != address(0)) allowlist[1] = c.agent;
        vm.serializeAddress(key, "allowlist", allowlist);
        vm.serializeAddress(key, "usdg", RH.USDG);
        vm.serializeAddress(key, "spy", RH.SPY);
        vm.serializeAddress(key, "feed", RH.RHSPY_USD_FEED);
        vm.serializeAddress(key, "poolManager", RH.POOL_MANAGER);
        vm.serializeAddress(key, "oracle", address(d.oracle));
        vm.serializeAddress(key, "swapAdapter", address(d.dex));
        vm.serializeAddress(key, "vault", address(d.vault));
        vm.serializeAddress(key, "engine", address(d.engine));
        vm.serializeAddress(key, "factory", address(d.factory));
        string memory json = vm.serializeAddress(key, "guard", address(d.guard));
        vm.writeJson(json, c.out);
    }

    function _log(Deployed memory d, Config memory c) internal pure {
        console2.log("SPY oracle price (1e18):", d.spot);
        console2.log("engine ", address(d.engine));
        console2.log("vault  ", address(d.vault));
        console2.log("oracle ", address(d.oracle));
        console2.log("adapter", address(d.dex));
        console2.log("guard  ", address(d.guard));
        console2.log("pending owner of all five:", c.owner);
        console2.log("keeper:", c.keeper);
    }
}
