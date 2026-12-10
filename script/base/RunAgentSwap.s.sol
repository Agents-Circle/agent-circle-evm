// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import { Script, console2 } from "forge-std/Script.sol";
import { BaseSwapVault } from "../../src/base/BaseSwapVault.sol";

/// Buys a stock with the agent key. The trader key is not involved, which is the
/// point: the agent can trade but cannot move funds out.
contract RunAgentSwap is Script {
    function run() external {
        uint256 agentKey = vm.envUint("BASE_SEPOLIA_AGENT_KEY");
        address vault = vm.envAddress("BASE_VAULT");
        address stock = vm.envAddress("BASE_STOCK");
        uint256 amountIn = vm.envOr("BASE_SWAP_USDC", uint256(100e6));
        uint256 minOut = vm.envOr("BASE_MIN_OUT", uint256(65_000_000)); // 0.65 NVDAc

        vm.startBroadcast(agentKey);
        uint256 out = BaseSwapVault(vault).swap(
            stock, true, amountIn, minOut, block.timestamp + 10 minutes
        );
        vm.stopBroadcast();

        console2.log("amountOut", out);
        console2.log("equity", BaseSwapVault(vault).equity());
        console2.log("paused", BaseSwapVault(vault).drawdownPaused());
    }
}
