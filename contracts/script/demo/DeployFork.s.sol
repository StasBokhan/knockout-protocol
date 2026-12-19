// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {RobinhoodMainnet as RH} from "../RobinhoodMainnet.sol";
import {ForkDemoMarket, IPoolManagerDemo} from "./ForkDemoMarket.sol";
import {ChainlinkPriceFeed, AggregatorV3Interface} from "../../src/oracles/ChainlinkPriceFeed.sol";
import {UniswapV4Adapter, IPoolManager} from "../../src/swap/UniswapV4Adapter.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";
import {TurboEngine, ILendingVault} from "../../src/core/TurboEngine.sol";
import {AgentGuard} from "../../src/AgentGuard.sol";
import {AgentGuardFactory} from "../../src/AgentGuardFactory.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";

/// @notice FORK DEMO ONLY. Deploys the real protocol on a local Anvil fork of Robinhood Chain mainnet:
///         real SPY, real USDG, the three real Uniswap v4 SPY/USDG pools the adapter routes across and the
///         real Chainlink RHSPY/USD feed.
///         The deployer must already hold USDG and SPY on the fork (scripts/fork-demo.sh funds it).
///         Series: SPY 3x, 5x, 10x and 15x. The guard lets its agent trade 250 USDG per trade and 600 USDG
///         per day at up to 10x, so the 15x series shows a blocked trade.
contract DeployFork is Script {
    uint256 internal constant ANVIL_PK_0 = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    address internal constant ANVIL_ADDR_1 = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;

    uint256 internal constant MARKET_USDG = 3_000_000e6; // inventory to push SPY up in the pool
    uint256 internal constant MARKET_SPY = 3_000e18; // inventory to push SPY down in the pool
    uint256 internal constant LP_DEPOSIT = 1_000_000e6;
    uint256 internal constant INSURANCE = 10_000e6;
    uint256 internal constant GUARD_FUNDS = 1_000e6;

    struct Deployed {
        ChainlinkPriceFeed chainlink;
        ForkDemoMarket market;
        UniswapV4Adapter dex;
        LPVault vault;
        TurboEngine engine;
        AgentGuardFactory factory;
        AgentGuard guard;
    }

    function run() external {
        require(block.chainid == RH.CHAIN_ID, "run against an Anvil fork of Robinhood Chain mainnet");
        uint256 pk = vm.envOr("DEPLOYER_PK", ANVIL_PK_0);
        address agent = vm.envOr("AGENT_ADDRESS", ANVIL_ADDR_1);
        address owner = vm.addr(pk);

        vm.startBroadcast(pk);
        Deployed memory d = _deployCore(owner);
        _listSeries(d.engine, d.market);
        _fundAndGuard(d, owner, agent);
        vm.stopBroadcast();

        _write(d, owner, agent);
        (uint256 spot,) = d.market.getPrice(RH.SPY);
        console2.log("SPY oracle price (1e18):", spot);
        console2.log("engine", address(d.engine));
        console2.log("guard ", address(d.guard));
        console2.log("market", address(d.market));
    }

    function _deployCore(address owner) internal returns (Deployed memory d) {
        d.chainlink = new ChainlinkPriceFeed(owner, AggregatorV3Interface(address(0)), 0);
        d.chainlink.setFeed(RH.SPY, AggregatorV3Interface(RH.RHSPY_USD_FEED), 100e18, 5_000e18, true);
        d.market = new ForkDemoMarket(d.chainlink, IPoolManagerDemo(RH.POOL_MANAGER), RH.spyUsdgPools());

        d.dex = new UniswapV4Adapter(IPoolManager(RH.POOL_MANAGER), owner);
        d.dex
            .setRoute(
                RH.spyUsdgPools(),
                RH.SPY_ROUTE_MIN_CHUNK_SPY,
                RH.SPY_ROUTE_MIN_CHUNK_USDG,
                RH.SPY_ROUTE_MAX_CHUNKS
            );

        d.vault = new LPVault(IERC20(RH.USDG), owner, type(uint256).max, 9_000);
        d.engine = new TurboEngine(IERC20(RH.USDG), ILendingVault(address(d.vault)), d.market, d.dex, owner);
        d.vault.setEngine(ILendingEngine(address(d.engine)));
        d.engine.setMarketHours(0, 0, true); // demo: trade even while the US market is closed
        // Staleness 7 days (the fork's last Chainlink round can be a weekend old). Expected one-way cost 0.3%:
        // routed across the three pools, an order of up to ~40 SPY fills within that. Bands 1.5% / 4%.
        d.engine.setMarket(RH.SPY, 7 days, 30, 150, 400, 500e18);

        require(IERC20(RH.USDG).transfer(address(d.market), MARKET_USDG), "fund market usdg");
        require(IERC20(RH.SPY).transfer(address(d.market), MARKET_SPY), "fund market spy");
        d.market.align(); // every pool's mid = oracle price
    }

    function _listSeries(TurboEngine engine, ForkDemoMarket market) internal {
        (uint256 spot,) = market.getPrice(RH.SPY);
        uint256[4] memory leverage = [uint256(3), 5, 10, 15];
        for (uint256 i; i < leverage.length; i++) {
            uint256 f = spot * (leverage[i] - 1) / leverage[i];
            engine.createSeries(RH.SPY, f, f * 105 / 100, 0.07e18);
        }
    }

    function _fundAndGuard(Deployed memory d, address owner, address agent) internal {
        IERC20(RH.USDG).approve(address(d.vault), LP_DEPOSIT);
        d.vault.deposit(LP_DEPOSIT, owner);
        IERC20(RH.USDG).approve(address(d.engine), INSURANCE);
        d.engine.fundInsurance(INSURANCE);

        d.factory = new AgentGuardFactory();
        d.guard = d.factory.createGuard(ITurboEngine(address(d.engine)));
        d.guard.setUnderlyingAllowed(RH.SPY, true);
        d.guard
            .setAgent(
                agent,
                AgentGuard.Policy({
                    expiresAt: uint64(block.timestamp + 30 days),
                    maxLeverageBps: 100_000,
                    canClose: true,
                    maxPerTrade: 250e6,
                    dailyLimit: 600e6
                })
            );
        require(IERC20(RH.USDG).transfer(address(d.guard), GUARD_FUNDS), "fund guard");
    }

    function _write(Deployed memory d, address owner, address agent) internal {
        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "deployBlock", block.number);
        vm.serializeAddress(key, "owner", owner);
        vm.serializeAddress(key, "agent", agent);
        vm.serializeAddress(key, "usdg", RH.USDG);
        vm.serializeAddress(key, "spy", RH.SPY);
        vm.serializeAddress(key, "chainlinkFeed", address(d.chainlink));
        vm.serializeAddress(key, "market", address(d.market));
        vm.serializeAddress(key, "swapAdapter", address(d.dex));
        vm.serializeAddress(key, "vault", address(d.vault));
        vm.serializeAddress(key, "engine", address(d.engine));
        vm.serializeAddress(key, "factory", address(d.factory));
        string memory json = vm.serializeAddress(key, "guard", address(d.guard));
        vm.writeJson(json, "./deployments/fork.json");
    }
}
