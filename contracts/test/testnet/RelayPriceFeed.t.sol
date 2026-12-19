// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {RelayPriceFeed} from "../../src/testnet/RelayPriceFeed.sol";

contract RelayPriceFeedTest is Test {
    RelayPriceFeed internal feed;
    address internal owner = makeAddr("owner");
    address internal keeper = makeAddr("keeper");
    address internal spy = makeAddr("spy");

    function setUp() public {
        vm.warp(1_767_614_400);
        feed = new RelayPriceFeed(owner);
        vm.prank(owner);
        feed.setUpdater(keeper);
    }

    function test_RelaysThePriceAndTheSourceTimestamp() public {
        vm.prank(keeper);
        feed.push(spy, 728.86e18, block.timestamp - 1 hours);
        (uint256 price, uint256 updatedAt) = feed.getPrice(spy);
        assertEq(price, 728.86e18);
        assertEq(updatedAt, block.timestamp - 1 hours, "the source round's age carries over");
        assertFalse(feed.isPaused(spy));
    }

    function test_RoundsOnlyMoveForwardAndFutureTimesAreClamped() public {
        vm.startPrank(keeper);
        feed.push(spy, 700e18, block.timestamp - 10);
        vm.expectRevert(
            abi.encodeWithSelector(
                RelayPriceFeed.OlderRound.selector, block.timestamp - 20, block.timestamp - 10
            )
        );
        feed.push(spy, 690e18, block.timestamp - 20);
        feed.push(spy, 710e18, block.timestamp + 30); // clock skew between chains
        vm.stopPrank();
        (uint256 price, uint256 updatedAt) = feed.getPrice(spy);
        assertEq(price, 710e18);
        assertEq(updatedAt, block.timestamp);
    }

    function test_OnlyTheUpdaterOrOwnerCanPush() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(RelayPriceFeed.NotUpdater.selector);
        feed.push(spy, 700e18, block.timestamp);
        vm.prank(owner);
        feed.push(spy, 700e18, block.timestamp);
        vm.expectRevert(RelayPriceFeed.InvalidPrice.selector);
        vm.prank(keeper);
        feed.push(spy, 0, block.timestamp);
    }

    function test_UnknownAssetReverts() public {
        vm.expectRevert(abi.encodeWithSelector(RelayPriceFeed.NoPrice.selector, spy));
        feed.getPrice(spy);
    }

    function test_DemoFactorScalesThePriceWithinBounds() public {
        vm.prank(keeper);
        feed.push(spy, 700e18, block.timestamp);
        vm.startPrank(owner);
        feed.setFactor(spy, 0.94e18);
        (uint256 price,) = feed.getPrice(spy);
        assertEq(price, 658e18);
        (uint256 raw,) = feed.latestRound(spy);
        assertEq(raw, 700e18, "the relayed round is kept as is");
        vm.expectRevert(RelayPriceFeed.InvalidFactor.selector);
        feed.setFactor(spy, 0.4e18);
        feed.setFactor(spy, 1e18);
        vm.stopPrank();
        (price,) = feed.getPrice(spy);
        assertEq(price, 700e18);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, keeper));
        feed.setFactor(spy, 0.9e18);
    }

    function test_PauseMirrorsTheIssuerFlag() public {
        vm.prank(keeper);
        feed.setPaused(spy, true);
        assertTrue(feed.isPaused(spy));
    }
}
