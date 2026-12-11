// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { MockERC20 } from "./MockERC20.sol";

import { ISwapVenue } from "../../src/base/interfaces/ISwapVenue.sol";

/// A stand-in DEX for unit tests. It prices one token against USDC at a settable
/// rate and mints the output, so the vault's checks can be exercised without a fork.
contract MockSwapVenue is ISwapVenue {
    using SafeERC20 for IERC20;

    address public immutable usdc;
    mapping(address => uint256) public rateUsd18; // USD per whole token, 1e18
    mapping(address => bool) public known;

    constructor(address usdc_) {
        usdc = usdc_;
    }

    function setRate(address token, uint256 rateUsd18_) external {
        rateUsd18[token] = rateUsd18_;
        known[token] = true;
    }

    function swap(
        address tokenIn,
        address tokenOut,
        uint24,
        uint256 amountIn,
        uint256 minOut,
        address recipient,
        uint256
    ) external returns (uint256 amountOut) {
        require(tokenIn == usdc || tokenOut == usdc, "pair");

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        address stock = tokenIn == usdc ? tokenOut : tokenIn;
        uint256 rate = rateUsd18[stock];
        require(rate > 0, "rate");

        if (tokenIn == usdc) {
            amountOut = (amountIn * 1e20) / rate; // USDC 6dp -> stock 8dp
        } else {
            amountOut = (amountIn * rate) / 1e20; // stock 8dp -> USDC 6dp
        }
        require(amountOut >= minOut, "slippage");

        MockERC20(tokenOut).mint(recipient, amountOut);
    }
}
