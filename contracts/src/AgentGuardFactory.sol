// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AgentGuard} from "./AgentGuard.sol";
import {ITurboEngine} from "./interfaces/ITurboEngine.sol";

/// @title AgentGuardFactory
/// @notice Deploys one AgentGuard per user. The caller becomes the guard's owner.
contract AgentGuardFactory {
    mapping(address owner => address[]) internal _guards;

    event GuardCreated(address indexed owner, address indexed guard, address indexed engine);

    function createGuard(ITurboEngine engine) external returns (AgentGuard guard) {
        guard = new AgentGuard(msg.sender, engine);
        _guards[msg.sender].push(address(guard));
        emit GuardCreated(msg.sender, address(guard), address(engine));
    }

    function guardsOf(address owner) external view returns (address[] memory) {
        return _guards[owner];
    }
}
