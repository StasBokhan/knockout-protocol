// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TurboToken
/// @notice ERC-20 for one turbo series. Only the engine that deployed it can mint and burn.
contract TurboToken is ERC20 {
    address public immutable engine;

    error OnlyEngine();

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {
        engine = msg.sender;
    }

    modifier onlyEngine() {
        if (msg.sender != engine) revert OnlyEngine();
        _;
    }

    function mint(address to, uint256 amount) external onlyEngine {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyEngine {
        _burn(from, amount);
    }
}
