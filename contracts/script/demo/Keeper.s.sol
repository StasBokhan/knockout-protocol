// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {TurboEngine} from "../../src/core/TurboEngine.sol";
import {ITurboEngine} from "../../src/interfaces/ITurboEngine.sol";

/// @notice One keeper pass on a demo deployment:
///         1. knocks out every series whose barrier has been touched (anyone may do this),
///         2. if anything was knocked out, acts as the issuer and lists a fresh series at the current price for
///            each leverage level (3x, 5x, 10x, 15x) that no live series is closest to anymore.
///            Set RELIST=false to skip this step.
/// @dev forge script script/demo/Keeper.s.sol --rpc-url <rpc> --broadcast --sig "run(address)" <engine>
contract Keeper is Script {
    uint256 internal constant ANVIL_PK_0 = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 internal constant LEVELS = 4;

    function run(address engineAddress) external {
        TurboEngine engine = TurboEngine(engineAddress);
        uint256 pk = vm.envOr("KEEPER_PK", ANVIL_PK_0);
        uint256 n = engine.seriesCount();
        uint256 knocked;
        vm.startBroadcast(pk);
        for (uint256 id; id < n; id++) {
            if (engine.seriesInfo(id).knockedOut || !engine.getSeries(id).knockedOut) continue;
            engine.knockOut(id);
            knocked++;
            console2.log("knocked out series", id);
        }
        if (knocked > 0 && vm.envOr("RELIST", true)) _relist(engine, n);
        vm.stopBroadcast();
    }

    function _relist(TurboEngine engine, uint256 n) internal {
        uint256[LEVELS] memory targets = [uint256(3), 5, 10, 15];
        address underlying = engine.getSeries(0).underlying;
        uint256 spot = engine.spotPrice(0);

        // Each live series covers the leverage level closest to its current leverage.
        bool[LEVELS] memory covered;
        for (uint256 id; id < n; id++) {
            ITurboEngine.Series memory s = engine.getSeries(id);
            if (!s.active || s.knockedOut) continue;
            covered[_nearest(targets, spot * 1e18 / (spot - s.financingLevel))] = true;
        }
        for (uint256 t; t < LEVELS; t++) {
            if (covered[t]) continue;
            uint256 f = spot * (targets[t] - 1) / targets[t];
            uint256 id = engine.createSeries(underlying, f, f * 105 / 100, 0.07e18);
            console2.log("listed new series", id, "leverage", targets[t]);
        }
    }

    /// @dev Nearest level by ratio (geometric distance): 7x is closer to 5x than to 10x.
    function _nearest(uint256[LEVELS] memory targets, uint256 leverageWad)
        internal
        pure
        returns (uint256 best)
    {
        uint256 bestRatio = type(uint256).max;
        for (uint256 t; t < LEVELS; t++) {
            uint256 target = targets[t] * 1e18;
            uint256 ratio = leverageWad > target ? leverageWad * 1e18 / target : target * 1e18 / leverageWad;
            if (ratio < bestRatio) (best, bestRatio) = (t, ratio);
        }
    }
}
