// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.24;

import { Script, console2 } from "forge-std/Script.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { BaseSwapVault } from "../../src/base/BaseSwapVault.sol";
import { UniswapV3Venue } from "../../src/base/UniswapV3Venue.sol";
import { MockPriceSource } from "../../src/base/mocks/MockPriceSource.sol";
import { VenueWhitelist } from "../../src/VenueWhitelist.sol";
import { MockERC20 } from "../../test/mocks/MockERC20.sol";

interface IUniswapV3Factory {
    function createPool(address tokenA, address tokenB, uint24 fee) external returns (address pool);
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

interface IUniswapV3Pool {
    function initialize(uint160 sqrtPriceX96) external;
    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        );
}

interface INonfungiblePositionManager {
    struct MintParams {
        address token0;
        address token1;
        uint24 fee;
        int24 tickLower;
        int24 tickUpper;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        address recipient;
        uint256 deadline;
    }

    function mint(MintParams calldata params)
        external
        returns (uint256 tokenId, uint128 liquidity, uint256 amount0, uint256 amount1);
}

/// Deploys the Base testnet demo: a mock tokenized stock, a Uniswap v3 pool holding
/// it against test USDC, the swap venue adapter, the timelocked token list and one
/// vault whose agent is a different key from the trader.
///
/// The pool is real Uniswap v3 (`factory`, `positionManager` and `router` are the
/// live Base Sepolia deployments); only the stock and the USD are mocks, because
/// Coinbase's tokenized stocks exist on Base mainnet only.
contract DeployBaseSepolia is Script {
    // Live on Base Sepolia (chain 84532), checked on-chain 2026-12-10.
    address constant FACTORY = 0x4752ba5DBc23f44D87826276BF6Fd6b1C372aD24;
    address constant POSITION_MANAGER = 0x27F971cb582BF9E50F397e4d29a5C7A34f11faA2;
    address constant ROUTER = 0x94cC0AaC535CCDB3C01d6787D6413C739ae12bc4;

    uint24 constant POOL_FEE = 3000;
    int24 constant MIN_TICK = -887220;
    int24 constant MAX_TICK = 887220;

    function run() external {
        uint256 deployerKey = vm.envUint("BASE_SEPOLIA_DEPLOYER_KEY");
        address deployer = vm.addr(deployerKey);
        address agent = vm.envAddress("BASE_SEPOLIA_AGENT_ADDRESS");

        vm.startBroadcast(deployerKey);

        MockERC20 usd = new MockERC20("Test USD (Base Sepolia)", "tUSD", 6);
        MockERC20 stock = new MockERC20("NVIDIA (test)", "NVDAc", 8);
        MockPriceSource price = new MockPriceSource(150e18);
        UniswapV3Venue venue = new UniswapV3Venue(ROUTER);

        // The queue/execute path is exercised for real. The testnet demo uses a zero
        // delay because a single script run cannot wait out a block; production
        // governance sets the two-day delay the unit tests cover.
        uint64 delay = uint64(vm.envOr("BASE_TIMELOCK_DELAY", uint256(0)));
        VenueWhitelist tokens = new VenueWhitelist(deployer, deployer, delay);
        tokens.queueAddition(address(stock));
        if (delay == 0) tokens.executeAddition(address(stock));

        BaseSwapVault vault = new BaseSwapVault(
            address(usd),
            deployer,
            agent,
            deployer,
            address(tokens),
            address(venue),
            1200, // 12% per stock, as the paper book
            1500, // 15% drawdown stops buying, never selling
            4 days
        );

        // Fund the trader and the pool.
        usd.mint(deployer, 100_000e6);
        stock.mint(deployer, 100_000e8);
        usd.approve(address(vault), type(uint256).max);
        vault.deposit(5_000e6);

        _seedPool(deployer, address(usd), address(stock));

        vault.setToken(address(stock), POOL_FEE, address(price));

        vm.stopBroadcast();

        console2.log("usd", address(usd));
        console2.log("stock", address(stock));
        console2.log("priceSource", address(price));
        console2.log("venue", address(venue));
        console2.log("tokenWhitelist", address(tokens));
        console2.log("vault", address(vault));
        console2.log("trader", deployer);
        console2.log("agent", agent);
    }

    function _seedPool(address deployer, address usd, address stock) internal {
        address pool = IUniswapV3Factory(FACTORY).getPool(usd, stock, POOL_FEE);
        if (pool == address(0)) {
            pool = IUniswapV3Factory(FACTORY).createPool(usd, stock, POOL_FEE);
        }
        (address token0, address token1) = usd < stock ? (usd, stock) : (stock, usd);

        // 1 NVDAc = 150 tUSD. Adjust for the two tokens' decimals.
        // price = token1 per token0, in raw units. 1 NVDAc (8dp) = 150 tUSD (6dp).
        uint256 num = token0 == usd ? uint256(1e8) : uint256(150e6);
        uint256 den = token0 == usd ? uint256(150e6) : uint256(1e8);
        (uint160 existingPrice,,,,,,) = IUniswapV3Pool(pool).slot0();
        if (existingPrice == 0) {
            IUniswapV3Pool(pool).initialize(uint160(_sqrt((num * (1 << 192)) / den)));
        }

        IERC20(token0).approve(POSITION_MANAGER, type(uint256).max);
        IERC20(token1).approve(POSITION_MANAGER, type(uint256).max);

        (uint256 amount0, uint256 amount1) = token0 == usd
            ? (uint256(10_000e6), uint256(6_666_666_666))
            : (uint256(6_666_666_666), uint256(10_000e6));

        INonfungiblePositionManager(POSITION_MANAGER)
            .mint(
                INonfungiblePositionManager.MintParams({
                token0: token0,
                token1: token1,
                fee: POOL_FEE,
                tickLower: MIN_TICK,
                tickUpper: MAX_TICK,
                amount0Desired: amount0,
                amount1Desired: amount1,
                amount0Min: 0,
                amount1Min: 0,
                recipient: deployer,
                deadline: block.timestamp + 1 hours
            })
            );
        console2.log("pool", pool);
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
