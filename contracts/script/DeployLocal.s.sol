// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AgentGuard} from "../src/AgentGuard.sol";
import {AgentGuardFactory} from "../src/AgentGuardFactory.sol";
import {ITurboEngine} from "../src/interfaces/ITurboEngine.sol";
import {TurboEngine, ILendingVault} from "../src/core/TurboEngine.sol";
import {LPVault, ILendingEngine} from "../src/core/LPVault.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";
import {MockSwapAdapter} from "../src/mocks/MockSwapAdapter.sol";
import {MockUSDG, MockStockToken} from "../src/mocks/MockTokens.sol";

/// @notice Local demo world on Anvil with the real core: LP vault + physically backed TurboEngine, on mock
///         USDG/SPY/NVDA, a mock oracle and a mock DEX that fills at the oracle price plus 30 bps.
///         One AgentGuard lets its agent trade up to 50 USDG per trade / 100 USDG per day at <= 5x.
/// @dev forge script script/DeployLocal.s.sol --rpc-url local --broadcast
contract DeployLocal is Script {
    // Anvil default accounts #0 (owner/deployer) and #1 (agent). Local use only.
    uint256 internal constant ANVIL_PK_0 = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    address internal constant ANVIL_ADDR_1 = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;

    function run() external {
        uint256 pk = vm.envOr("DEPLOYER_PK", ANVIL_PK_0);
        address agent = vm.envOr("AGENT_ADDRESS", ANVIL_ADDR_1);
        address owner = vm.addr(pk);

        vm.startBroadcast(pk);

        MockUSDG usdg = new MockUSDG();
        MockOracle oracle = new MockOracle();
        MockStockToken spy = new MockStockToken("SPDR S&P 500 ETF (mock)", "SPY");
        MockStockToken nvda = new MockStockToken("NVIDIA (mock)", "NVDA");
        oracle.setPrice(address(spy), 600e18);
        oracle.setPrice(address(nvda), 180e18);
        MockSwapAdapter dex = new MockSwapAdapter(oracle, address(usdg), 30);

        LPVault vault = new LPVault(usdg, owner, type(uint256).max, 9_000);
        TurboEngine engine = new TurboEngine(usdg, ILendingVault(address(vault)), oracle, dex, owner);
        vault.setEngine(ILendingEngine(address(engine)));
        engine.setMarketHours(0, 0, true); // local demo: no weekend closure
        // staleness 1 day, expected cost 30 bps, fill band 1%, knock-out band 3%, open interest cap
        engine.setMarket(address(spy), 1 days, 30, 100, 300, 1_000_000e18);
        engine.setMarket(address(nvda), 1 days, 30, 100, 300, 1_000_000e18);

        engine.createSeries(address(spy), 400e18, 420e18, 0.07e18); // 0: SPY 3x
        engine.createSeries(address(spy), 480e18, 504e18, 0.07e18); // 1: SPY 5x
        engine.createSeries(address(nvda), 120e18, 126e18, 0.07e18); // 2: NVDA 3x
        engine.createSeries(address(nvda), 162e18, 170.1e18, 0.07e18); // 3: NVDA 10x
        engine.createSeries(address(spy), 540e18, 567e18, 0.07e18); // 4: SPY 10x

        usdg.mint(owner, 1_000_000e6);
        usdg.approve(address(vault), 1_000_000e6);
        vault.deposit(1_000_000e6, owner);

        AgentGuardFactory factory = new AgentGuardFactory();
        AgentGuard guard = factory.createGuard(ITurboEngine(address(engine)));
        guard.setUnderlyingAllowed(address(spy), true);
        guard.setUnderlyingAllowed(address(nvda), true);
        guard.setAgent(
            agent,
            AgentGuard.Policy({
                expiresAt: uint64(block.timestamp + 30 days),
                maxLeverageBps: 50_000,
                canClose: true,
                maxPerTrade: 50e6,
                dailyLimit: 100e6
            })
        );
        usdg.mint(address(guard), 1_000e6);

        vm.stopBroadcast();

        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "deployBlock", block.number);
        vm.serializeAddress(key, "owner", owner);
        vm.serializeAddress(key, "agent", agent);
        vm.serializeAddress(key, "usdg", address(usdg));
        vm.serializeAddress(key, "oracle", address(oracle));
        vm.serializeAddress(key, "spy", address(spy));
        vm.serializeAddress(key, "nvda", address(nvda));
        vm.serializeAddress(key, "swapAdapter", address(dex));
        vm.serializeAddress(key, "vault", address(vault));
        vm.serializeAddress(key, "engine", address(engine));
        vm.serializeAddress(key, "factory", address(factory));
        string memory json = vm.serializeAddress(key, "guard", address(guard));
        vm.writeJson(json, "./deployments/local.json");

        console2.log("engine", address(engine));
        console2.log("vault ", address(vault));
        console2.log("guard ", address(guard));
    }
}
