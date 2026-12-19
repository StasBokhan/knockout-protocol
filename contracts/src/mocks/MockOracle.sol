// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Settable price source for local testing. The real core reads Chainlink feeds instead.
contract MockOracle is Ownable {
    /// @notice USD price per 1 token, 18 decimals.
    mapping(address token => uint256) public price;

    event PriceSet(address indexed token, uint256 price);

    constructor() Ownable(msg.sender) {}

    function setPrice(address token, uint256 newPrice) external onlyOwner {
        price[token] = newPrice;
        emit PriceSet(token, newPrice);
    }
}
