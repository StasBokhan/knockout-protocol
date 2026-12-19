// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AgentGuard} from "../src/AgentGuard.sol";
import {AgentGuardFactory} from "../src/AgentGuardFactory.sol";
import {MockTurboEngine} from "../src/mocks/MockTurboEngine.sol";
import {MockOracle} from "../src/mocks/MockOracle.sol";
import {MockUSDG, MockStockToken} from "../src/mocks/MockTokens.sol";

/// @notice Local demo world on Anvil: mock USDG, SPY, NVDA, a mock turbo engine with four series,
///         and one AgentGuard whose agent may trade up to 50 USDG per trade / 100 USDG per day at <= 5x.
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

        MockTurboEngine engine = new MockTurboEngine(usdg, oracle);
        engine.createSeries(address(spy), true, 1e18, 400e18, 420e18, 0.07e18); // 0: SPY long 3x
        engine.createSeries(address(spy), true, 1e18, 480e18, 504e18, 0.07e18); // 1: SPY long 5x
        engine.createSeries(address(nvda), true, 1e18, 120e18, 126e18, 0.07e18); // 2: NVDA long 3x
        engine.createSeries(address(nvda), true, 1e18, 162e18, 170.1e18, 0.07e18); // 3: NVDA long 10x
        engine.createSeries(address(spy), false, 1e18, 800e18, 760e18, 0.07e18); // 4: SPY short 3x
        usdg.mint(address(engine), 1_000_000e6);

        AgentGuardFactory factory = new AgentGuardFactory();
        AgentGuard guard = factory.createGuard(engine);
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
        vm.serializeAddress(key, "engine", address(engine));
        vm.serializeAddress(key, "factory", address(factory));
        string memory json = vm.serializeAddress(key, "guard", address(guard));
        vm.writeJson(json, "./deployments/local.json");

        console2.log("engine", address(engine));
        console2.log("guard ", address(guard));
    }
}
