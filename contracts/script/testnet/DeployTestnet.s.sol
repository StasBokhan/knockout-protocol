// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {AgentGuard} from "../../src/AgentGuard.sol";
import {AgentGuardFactory} from "../../src/AgentGuardFactory.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";
import {TurboEngine, ILendingVault} from "../../src/core/TurboEngine.sol";
import {LPVault, ILendingEngine} from "../../src/core/LPVault.sol";
import {MockSwapAdapter} from "../../src/mocks/MockSwapAdapter.sol";
import {MockUSDG, MockStockToken} from "../../src/mocks/MockTokens.sol";
import {RelayPriceFeed} from "../../src/testnet/RelayPriceFeed.sol";

/// @notice Public deployment on Robinhood Chain testnet (chain id 46630).
///
///         The testnet has no SPY token, no Uniswap v4 and no Chainlink stock feeds, so three pieces are stand-ins:
///         a test USDG anyone can mint, a test SPY token, and a test DEX that fills at the oracle price plus a
///         spread. The price is real: a keeper relays Chainlink's mainnet RHSPY/USD round into RelayPriceFeed.
///         Everything else (engine, LP vault, agent guard) is the production code.
///
///         Env: TESTNET_DEPLOYER_PK, TESTNET_AGENT_ADDRESS, TESTNET_KEEPER_ADDRESS (default: the deployer),
///              SPY_PRICE (USD, 18 decimals) and SPY_PRICE_AT (unix seconds) from the mainnet feed.
/// @dev scripts/testnet-deploy.sh reads the mainnet price and runs this with --broadcast.
contract DeployTestnet is Script {
    uint256 internal constant TESTNET_CHAIN_ID = 46_630;
    uint256 internal constant LP_DEPOSIT = 1_000_000e6;
    uint256 internal constant INSURANCE = 10_000e6;
    uint256 internal constant GUARD_FUNDS = 1_000e6;

    struct Deployed {
        MockUSDG usdg;
        MockStockToken spy;
        RelayPriceFeed feed;
        MockSwapAdapter dex;
        LPVault vault;
        TurboEngine engine;
        AgentGuardFactory factory;
        AgentGuard guard;
    }

    function run() external {
        // 31337 only for a rehearsal on a local node started with --chain-id 46630 or the default id.
        require(
            block.chainid == TESTNET_CHAIN_ID || block.chainid == 31_337,
            "run against Robinhood Chain testnet"
        );
        uint256 pk = vm.envUint("TESTNET_DEPLOYER_PK");
        address owner = vm.addr(pk);
        address agent = vm.envAddress("TESTNET_AGENT_ADDRESS");
        address keeper = vm.envOr("TESTNET_KEEPER_ADDRESS", owner);
        uint256 spot = vm.envUint("SPY_PRICE");
        uint256 spotAt = vm.envUint("SPY_PRICE_AT");
        require(spot > 100e18 && spot < 5_000e18, "SPY_PRICE looks wrong (expects 18 decimals)");

        vm.startBroadcast(pk);
        Deployed memory d = _deployCore(owner, keeper, spot, spotAt);
        _listSeries(d.engine, address(d.spy), spot);
        _fund(d, owner, agent);
        vm.stopBroadcast();

        _write(d, owner, agent, keeper);
        console2.log("engine", address(d.engine));
        console2.log("guard ", address(d.guard));
        console2.log("feed  ", address(d.feed));
    }

    function _deployCore(address owner, address keeper, uint256 spot, uint256 spotAt)
        internal
        returns (Deployed memory d)
    {
        d.usdg = new MockUSDG();
        d.spy = new MockStockToken("SPDR S&P 500 ETF (Knockout testnet)", "SPY");
        d.feed = new RelayPriceFeed(owner);
        d.feed.setUpdater(keeper);
        d.feed.push(address(d.spy), spot, spotAt);
        // 10 bps: about what a small order pays when routed across the three mainnet SPY pools.
        d.dex = new MockSwapAdapter(d.feed, address(d.usdg), 10);

        d.vault = new LPVault(d.usdg, owner, type(uint256).max, 9_000);
        d.engine = new TurboEngine(d.usdg, ILendingVault(address(d.vault)), d.feed, d.dex, owner);
        d.vault.setEngine(ILendingEngine(address(d.engine)));
        // Testnet: trade around the clock on the last relayed price. The relayed timestamp is the mainnet round's,
        // and Chainlink sends no updates outside the 24/5 session, so allow a long weekend (or a holiday) of age.
        d.engine.setMarketHours(0, 0, true);
        d.engine.setMarket(address(d.spy), 4 days, 30, 150, 400, 10_000e18);
    }

    function _listSeries(TurboEngine engine, address spy, uint256 spot) internal {
        uint256[4] memory leverage = [uint256(3), 5, 10, 15];
        for (uint256 i; i < leverage.length; i++) {
            uint256 f = spot * (leverage[i] - 1) / leverage[i];
            engine.createSeries(spy, f, f * 105 / 100, 0.07e18);
        }
    }

    function _fund(Deployed memory d, address owner, address agent) internal {
        d.usdg.mint(owner, LP_DEPOSIT + INSURANCE);
        d.usdg.approve(address(d.vault), LP_DEPOSIT);
        d.vault.deposit(LP_DEPOSIT, owner);
        d.usdg.approve(address(d.engine), INSURANCE);
        d.engine.fundInsurance(INSURANCE);

        d.factory = new AgentGuardFactory();
        d.guard = d.factory.createGuard(ITurboEngine(address(d.engine)));
        d.guard.setUnderlyingAllowed(address(d.spy), true);
        d.guard
            .setAgent(
                agent,
                AgentGuard.Policy({
                    expiresAt: uint64(block.timestamp + 90 days),
                    maxLeverageBps: 100_000,
                    canClose: true,
                    maxPerTrade: 250e6,
                    dailyLimit: 600e6
                })
            );
        d.usdg.mint(address(d.guard), GUARD_FUNDS);
    }

    function _write(Deployed memory d, address owner, address agent, address keeper) internal {
        string memory key = "deployment";
        vm.serializeUint(key, "chainId", block.chainid);
        vm.serializeUint(key, "deployBlock", block.number);
        vm.serializeBool(key, "testnet", true);
        vm.serializeAddress(key, "owner", owner);
        vm.serializeAddress(key, "agent", agent);
        vm.serializeAddress(key, "keeper", keeper);
        vm.serializeAddress(key, "usdg", address(d.usdg));
        vm.serializeAddress(key, "spy", address(d.spy));
        vm.serializeAddress(key, "oracle", address(d.feed));
        vm.serializeAddress(key, "swapAdapter", address(d.dex));
        vm.serializeAddress(key, "vault", address(d.vault));
        vm.serializeAddress(key, "engine", address(d.engine));
        vm.serializeAddress(key, "factory", address(d.factory));
        string memory json = vm.serializeAddress(key, "guard", address(d.guard));
        vm.writeJson(json, vm.envOr("DEPLOYMENT_OUT", string("./deployments/testnet.json")));
    }
}
