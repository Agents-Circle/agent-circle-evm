# Base swap vault

The on-chain half of the Base tokenized-stocks entry: a contract that holds one
trader's USDC and lets a separate agent key buy and sell tokenized stocks within
limits it enforces itself.

Built 10 December 2026 for the Stocks Maxxing Season. Testnet only; nothing here has
been audited and it has not touched Base mainnet.

## What it does

`src/base/BaseSwapVault.sol` is one vault per trader.

- **The trader** deposits and withdraws USDC, adds stock tokens, sets the agent key and
  can only ever *tighten* the limits.
- **The agent** calls `swap(token, buy, amountIn, minOut, deadline)`. It cannot
  withdraw, transfer, approve or change a limit.
- **The guardian** can pause buying; selling always works, because a holder in trouble
  needs an exit.
- Every swap is checked in the same transaction:
  - the token must be on the shared timelocked list (`VenueWhitelist`, reused as a
    token list) *and* added to this vault;
  - the output must beat `minOut`, which may not be zero;
  - the position must stay under `positionCapBps` of equity (12% in the demo);
  - equity must stay above the high-water mark minus `maxDrawdownBps` (15%), which
    pauses buying but not selling;
  - the price feed must be fresher than `maxPriceAge`.
- The vault measures its own balance change and rejects an adapter that reports more
  than it delivered.

`src/base/UniswapV3Venue.sol` is the venue adapter. It calls a SwapRouter02-style
router, pulls exactly `amountIn`, checks `minOut` and returns any dust to the vault. The
same adapter shape works for Aerodrome Slipstream on Base mainnet; only the router
address and fee tiers change.

## What is deployed where

Base Sepolia (chain 84532), 10 December 2026. Addresses are in
`agent-circle-app/lib/base-live/testnet.json`.

| Contract | Purpose |
| --- | --- |
| `BaseSwapVault` | One vault: 5,000 tUSD, 12% per stock, 15% drawdown |
| `UniswapV3Venue` | Adapter over the live Base Sepolia SwapRouter02 |
| `VenueWhitelist` | The token list, with guardian and timelock |
| `MockERC20` tUSD / NVDAc | Test dollar (6dp) and test stock (8dp) |
| `MockPriceSource` | Fixed 150 USD per NVDAc, settable by the deployer |

The pool is a real Uniswap v3 pool (`0x4752…aD24` factory, `0x27F9…faA2` position
manager, `0x94cC…2bc4` router), seeded full-range with 10,000 tUSD and 66.67 NVDAc at
150 tUSD per NVDAc.

Mock tokens are necessary: Coinbase's tokenized stocks exist on Base mainnet only.

## Limits of this build

- **No audit.** Do not put real money in it.
- **The testnet price source is a mock.** Anyone holding its owner key can move the
  price, so the caps and drawdown are only as honest as that key. Mainnet needs a
  Chainlink NAV wrapper with a staleness bound, plus a decision about NAV being frozen
  outside market hours.
- **NAV is not the fill price.** Equity is marked at the oracle; fills come from the
  pool.
- **Corporate actions** change the token multiplier; value must be raw balance times
  multiplier, which this vault does not yet account for.
- **The B20 policy registry can block an address.** A blocked vault would revert on
  transfer; the exit path needs to not depend on the blocked token.
- **No factory yet.** The demo deploys one vault directly. A production version should
  clone per trader from a factory, as `HLAgentVaultFactory` does.
- **The timelock delay is zero on testnet** because a single script run cannot wait for
  a block. The code path is exercised; production sets two days.

## Running it

```bash
cd agent-circle-evm

# Unit tests (mocks, no network)
forge test --match-contract BaseSwapVaultTest

# Deploy to Base Sepolia. Keys live in .secrets/ (gitignored) and are never printed.
export BASE_SEPOLIA_DEPLOYER_KEY=$(python3 -c "import json;print(json.load(open('.secrets/base-sepolia-deployer.json'))['private_key'])")
export BASE_SEPOLIA_AGENT_ADDRESS=0x…  # separate agent key
forge script script/base/DeployBaseSepolia.s.sol:DeployBaseSepolia \
  --rpc-url https://sepolia.base.org --broadcast

# One agent trade, signed by the agent key, not the trader key
export BASE_SEPOLIA_AGENT_KEY=$(python3 -c "import json;print(json.load(open('.secrets/base-sepolia-agent.json'))['private_key'])")
export BASE_VAULT=0x… BASE_STOCK=0x…
forge script script/base/RunAgentSwap.s.sol:RunAgentSwap \
  --rpc-url https://sepolia.base.org --broadcast
```

Dry-run the whole thing against a fork without spending anything:

```bash
anvil --fork-url https://sepolia.base.org --chain-id 84532 --port 8547
cast rpc anvil_setBalance <deployer> 0x21e19e0c9bab2400000 --rpc-url http://127.0.0.1:8547
# then the two commands above with --rpc-url http://127.0.0.1:8547
```

The fork run on 10 December deployed, seeded the pool and bought 0.658 NVDAc for 100
tUSD with the agent key, leaving equity at 4,998.71 tUSD.
