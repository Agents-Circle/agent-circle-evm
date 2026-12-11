// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import { Test } from "forge-std/Test.sol";

import { BaseSwapVault } from "../src/base/BaseSwapVault.sol";
import { VenueWhitelist } from "../src/VenueWhitelist.sol";
import { CircleErrors } from "../src/libraries/CircleErrors.sol";
import { MockERC20 } from "./mocks/MockERC20.sol";
import { MockPriceSource } from "../src/base/mocks/MockPriceSource.sol";
import { MockSwapVenue } from "./mocks/MockSwapVenue.sol";

contract BaseSwapVaultTest is Test {
    MockERC20 usdc;
    MockERC20 nvda;
    MockPriceSource price;
    MockSwapVenue venue;
    VenueWhitelist whitelist;
    BaseSwapVault vault;

    address trader = address(0xA11CE);
    address agent = address(0xA9E47);
    address guardian = address(0x60A4D1A9);

    uint16 constant CAP_BPS = 1200; // 12%
    uint16 constant DD_BPS = 1500; // 15%

    function setUp() public {
        usdc = new MockERC20("USD Coin", "USDC", 6);
        nvda = new MockERC20("NVIDIA (test)", "NVDAc", 8);
        price = new MockPriceSource(150e18);
        venue = new MockSwapVenue(address(usdc));
        venue.setRate(address(nvda), 150e18);

        whitelist = new VenueWhitelist(address(this), guardian, 2 days);
        whitelist.queueAddition(address(nvda));
        vm.warp(block.timestamp + 2 days);
        whitelist.executeAddition(address(nvda));
        price.setPrice(150e18); // the warp above outruns the staleness bound

        vault = new BaseSwapVault(
            address(usdc),
            trader,
            agent,
            guardian,
            address(whitelist),
            address(venue),
            CAP_BPS,
            DD_BPS,
            1 days
        );

        usdc.mint(trader, 100_000e6);
        vm.prank(trader);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _deposit(uint256 amount) internal {
        vm.prank(trader);
        vault.deposit(amount);
    }

    function _addToken() internal {
        vm.prank(trader);
        vault.setToken(address(nvda), 500, address(price));
    }

    function testDepositAndBuyWithinCap() public {
        _deposit(10_000e6);
        _addToken();

        vm.prank(agent);
        uint256 out = vault.swap(address(nvda), true, 1_000e6, 1, block.timestamp + 1);

        assertEq(out, 666_666_666); // 1000 / 150 at 8 decimals
        assertEq(nvda.balanceOf(address(vault)), out);
        assertApproxEqAbs(vault.positionUsd(address(nvda)), 1_000e6, 1);
        assertApproxEqAbs(vault.equity(), 10_000e6, 1);
        assertEq(vault.costBasisUsdc(address(nvda)), 1_000e6);
    }

    function testBuyAboveCapReverts() public {
        _deposit(10_000e6);
        _addToken();

        vm.prank(agent);
        vm.expectRevert(CircleErrors.PositionCap.selector);
        vault.swap(address(nvda), true, 1_300e6, 1, block.timestamp + 1);
    }

    function testAgentCannotWithdraw() public {
        _deposit(1_000e6);
        vm.prank(agent);
        vm.expectRevert(CircleErrors.NotTrader.selector);
        vault.withdraw(1e6);
    }

    function testZeroMinOutReverts() public {
        _deposit(1_000e6);
        _addToken();
        vm.prank(agent);
        vm.expectRevert(CircleErrors.NoSlippageBound.selector);
        vault.swap(address(nvda), true, 100e6, 0, block.timestamp + 1);
    }

    function testStalePriceReverts() public {
        _deposit(1_000e6);
        _addToken();
        price.setStale(150e18, block.timestamp - 2 days);
        vm.prank(agent);
        vm.expectRevert(CircleErrors.StalePrice.selector);
        vault.swap(address(nvda), true, 100e6, 1, block.timestamp + 1);
    }

    function testDeadlineReverts() public {
        _deposit(1_000e6);
        _addToken();
        vm.prank(agent);
        vm.expectRevert(CircleErrors.DeadlinePassed.selector);
        vault.swap(address(nvda), true, 100e6, 1, block.timestamp - 1);
    }

    function testUnlistedTokenReverts() public {
        _deposit(1_000e6);
        MockERC20 other = new MockERC20("Other", "OTH", 8);
        vm.prank(trader);
        vm.expectRevert(CircleErrors.TokenNotAllowed.selector);
        vault.setToken(address(other), 500, address(price));
    }

    function testDrawdownPausesBuysButNotSells() public {
        // 50% cap and a 15% drawdown so a single price move trips the limit.
        BaseSwapVault risky = new BaseSwapVault(
            address(usdc),
            trader,
            agent,
            guardian,
            address(whitelist),
            address(venue),
            5000,
            1500,
            1 days
        );
        vm.startPrank(trader);
        usdc.approve(address(risky), type(uint256).max);
        risky.deposit(1_000e6);
        risky.setToken(address(nvda), 500, address(price));
        vm.stopPrank();

        vm.prank(agent);
        risky.swap(address(nvda), true, 500e6, 1, block.timestamp + 1);
        assertFalse(risky.drawdownPaused());

        price.setPrice(80e18); // position 500 -> 267, equity 767, -23%
        vm.prank(guardian);
        risky.pause();
        assertTrue(risky.drawdownPaused());

        vm.prank(agent);
        vm.expectRevert(CircleErrors.DrawdownLimit.selector);
        risky.swap(address(nvda), true, 50e6, 1, block.timestamp + 1);

        uint256 held = nvda.balanceOf(address(risky));
        vm.prank(agent);
        uint256 out = risky.swap(address(nvda), false, held, 1, block.timestamp + 1);
        assertGt(out, 0);
    }

    function testSellRoundsCostBasis() public {
        _deposit(10_000e6);
        _addToken();
        vm.prank(agent);
        uint256 bought = vault.swap(address(nvda), true, 1_000e6, 1, block.timestamp + 1);

        vm.prank(agent);
        vault.swap(address(nvda), false, bought / 2, 1, block.timestamp + 1);
        assertApproxEqAbs(vault.costBasisUsdc(address(nvda)), 500e6, 1);
    }

    function testAgentCannotWidenLimits() public {
        vm.prank(agent);
        vm.expectRevert(CircleErrors.NotTrader.selector);
        vault.setLimits(5000, 5000);
    }

    function testTokenListIsBounded() public {
        for (uint256 i; i < 12; ++i) {
            MockERC20 t = new MockERC20("T", "T", 8);
            vm.prank(address(this));
            whitelist.queueAddition(address(t));
            vm.warp(block.timestamp + 2 days);
            whitelist.executeAddition(address(t));
            vm.prank(trader);
            vault.setToken(address(t), 500, address(price));
        }
        MockERC20 extra = new MockERC20("X", "X", 8);
        whitelist.queueAddition(address(extra));
        vm.warp(block.timestamp + 2 days);
        whitelist.executeAddition(address(extra));
        vm.prank(trader);
        vm.expectRevert(CircleErrors.TooManyTokens.selector);
        vault.setToken(address(extra), 500, address(price));
    }

    function testTraderCanTightenLimits() public {
        vm.prank(trader);
        vault.setLimits(800, 1000);
        assertEq(vault.positionCapBps(), 800);
    }

    function testTraderCannotWidenLimits() public {
        vm.prank(trader);
        vm.expectRevert(CircleErrors.BadLimit.selector);
        vault.setLimits(2000, 1500);
    }
}
