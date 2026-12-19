// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {StdStorage, stdStorage} from "forge-std/StdStorage.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice FORK DEMO ONLY. Gives `holder` a token balance on a local Anvil fork by finding the balance slot
///         with stdstore and writing it on the node with anvil_setStorageAt. Works for proxied tokens such as
///         USDG and Robinhood Stock Tokens, where anvil_dealERC20 cannot find the slot.
/// @dev forge script script/demo/FundForkAccount.s.sol --rpc-url http://127.0.0.1:8545 --no-storage-caching \
///        --sig "run(address,address,uint256)" <token> <holder> <amount>
///      Then mine a block from outside forge (cast rpc evm_mine): forge caches fork state per block number,
///      and mining while forge still has requests in flight can stall Anvil.
contract FundForkAccount is Script {
    using stdStorage for StdStorage;

    function run(address token, address holder, uint256 amount) external {
        uint256 slot = stdstore.target(token).sig(IERC20.balanceOf.selector).with_key(holder).find();
        string memory params = string.concat(
            "[\"",
            vm.toString(token),
            "\",\"",
            vm.toString(bytes32(slot)),
            "\",\"",
            vm.toString(bytes32(amount)),
            "\"]"
        );
        // Low-level call: Anvil answers with a raw boolean, which is not ABI-encoded bytes and would make a
        // typed call fail to decode after the write has already been applied.
        (bool ok,) =
            address(vm).call(abi.encodeWithSignature("rpc(string,string)", "anvil_setStorageAt", params));
        require(ok, "anvil_setStorageAt failed");
    }
}
