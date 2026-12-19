// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Strings} from "@openzeppelin/contracts/utils/Strings.sol";

/// @title TurboToken
/// @notice ERC-20 for one turbo series. Only its engine can mint and burn.
contract TurboToken is ERC20 {
    address public immutable engine;

    error OnlyEngine();

    constructor(string memory name_, string memory symbol_, address engine_) ERC20(name_, symbol_) {
        engine = engine_;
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

/// @title TurboTokenFactory
/// @notice Deploys the turbo token of each new series for the engine that created the factory. It lives in its
///         own contract so the token's bytecode does not count against the engine's contract size limit.
contract TurboTokenFactory {
    address public immutable engine;

    error OnlyEngine();

    constructor() {
        engine = msg.sender;
    }

    /// @return turbo "Turbo Long SPY #3" / "TL-SPY-3" for series 3 on SPY.
    function deploy(address underlying, uint256 seriesId) external returns (address turbo) {
        if (msg.sender != engine) revert OnlyEngine();
        string memory sym = IERC20Metadata(underlying).symbol();
        string memory id = Strings.toString(seriesId);
        turbo = address(
            new TurboToken(
                string.concat("Turbo Long ", sym, " #", id), string.concat("TL-", sym, "-", id), engine
            )
        );
    }
}
