# Tripwire

**Stop-loss and take-profit orders that fire themselves.**
Tripwire watches a Uniswap V2 style pool from Reactive Network and fills your order on the
same chain a few blocks after the price crosses your line (measured on testnet: 4 origin blocks, about one second). No keeper, no bot, no server
to keep alive — the trigger, the order book mirror and the callback are all on-chain.

Track: **Every Second Counts** (Reactive Lasna + Base Sepolia; Unichain Sepolia also supported).

```
   Base Sepolia (origin + destination)                     Reactive Lasna
 ┌────────────────────────────────────┐            ┌──────────────────────────────┐
 │ MiniPair  ── Sync(r0,r1) ─────────────────────▶ │ TripwireReactive.react()     │
 │ (Uniswap V2 events)                │            │  · price = r1 / r0           │
 │                                    │            │  · scan mirrored orders      │
 │ TripwireVault ── OrderPlaced ─────────────────▶ │  · crossed? mark pending,    │
 │   · escrow    ── OrderExecuted ───────────────▶ │    requestCallbackV_1_0()    │
 │   · execute() ── OrderSkipped ────────────────▶ │                              │
 │      ▲         ── OrderClosed ────────────────▶ │                              │
 │      │                             │            └──────────────┬───────────────┘
 │      └──── callback proxy ◀───────────────────────────────────┘
 │            execute(rvmId, id, originBlock, originTx)          │
 └────────────────────────────────────┘
```

## Why this needs Omni

A stop-loss is only as good as the delay between the price crossing and the sale. On the
old ~7 s Reactive chain the reaction leg alone was a few origin blocks. On Omni (~1 s blocks,
instant finality) the loop `Sync → react → callback` can close within a couple of seconds,
which is the difference between selling at your line and selling after the move.

## How the loop works

1. **Arm.** A user calls `TripwireVault.placeOrder(...)` on Base Sepolia. The vault escrows the
   input token and emits `OrderPlaced`.
2. **Mirror.** `TripwireReactive` on Lasna is subscribed to *every* vault event. It adds the
   order to an on-chain mirror — there is no indexer or database anywhere.
3. **Watch.** It is also subscribed to the pair's `Sync(uint112,uint112)` event (the exact
   Uniswap V2 topic). Each `Sync` is a fresh price.
4. **Fire.** When a `Sync` crosses an order's trigger, the reactive contract marks it `pending`
   and calls `requestCallbackV_1_0` with `execute(address(0), id, originBlock, originTxHash)`.
5. **Fill.** The callback proxy calls `TripwireVault.execute` with the reactive address injected
   as the first argument. The vault re-checks the live price, the expiry and the user's
   `minAmountOut`, swaps on the pair and pays the owner.
6. **Close the loop.** The vault emits `OrderExecuted` (or `OrderSkipped` / `OrderClosed`),
   which flows back to Lasna and updates the mirror.

The origin block number and tx hash travel through the callback, so every fill carries its
own end-to-end trace (`OrderExecuted.originBlock`, `originTxHash`, `latencyBlocks`).

## Safety properties

| Property | Where |
|---|---|
| Only the system contract can call `react` | `AbstractReactive.onlySystem` |
| Only the callback proxy can call `execute`, and only on behalf of *this* reactive contract | `onlyServiceProvider` + `onlyCallbackSender(rvmId)` |
| A callback is a request, not an order: price, expiry and slippage floor are re-checked on the destination chain | `TripwireVault.execute` |
| Business failures never revert (a reverted callback still costs gas): they emit `OrderSkipped`, and the reactive side re-arms the order | `OrderSkipped` → `_clearPending` |
| One price burst requests at most one callback per order | `Mirror.pending` |
| `react` gas is bounded: ≤ 64 mirrored orders, ≤ 8 callbacks per price update (the fills' own `Sync`s pick up the rest) | `MAX_ACTIVE`, `MAX_TRIGGERS_PER_REACT` |
| A replayed `OrderPlaced` cannot revive a finished order | `closed[id]` |
| Expiry uses timestamps, not block counts (Base Sepolia blocks are 200 ms) | `Order.expiry` |
| Logs from any other chain are ignored | `react` checks `log.chainId` |
| Reentrancy guard on every state-changing vault entry point | `nonReentrant` |

## Contracts

| Contract | Chain | Role |
|---|---|---|
| [`src/TripwireReactive.sol`](src/TripwireReactive.sol) | Reactive Lasna | subscriptions, order mirror, trigger detection, callback requests |
| [`src/TripwireVault.sol`](src/TripwireVault.sol) | Base Sepolia | escrow, `execute` callback, on-chain re-checks |
| [`src/amm/MiniPair.sol`](src/amm/MiniPair.sol) | Base Sepolia | minimal constant-product pair with the Uniswap V2 surface and events |
| [`src/mocks/TestToken.sol`](src/mocks/TestToken.sol) | Base Sepolia | faucet ERC-20s (tWETH, tUSD) |
| [`src/TripwireMath.sol`](src/TripwireMath.sol) | both | the one definition of "price" and "crossed" both sides share |

`MiniPair` exists only because testnet liquidity is thin. Because it emits the real Uniswap V2
`Sync` topic and exposes `getReserves`/`swap`, pointing the same contracts at a real V2 pair
needs no code change.

Built on [`reactive-lib-omni`](https://github.com/Reactive-Network/reactive-lib-omni) v0.1.0
(`AbstractReactive`, `AbstractCallback`, `ISystemContract`).

## Build and test

Requires [Foundry](https://getfoundry.sh).

```bash
git clone --recurse-submodules <this repo>
cd tripwire
forge build
forge test -vv
```

The suite runs the whole loop without a fork: a mock system contract is etched at
`0x8888…8888`, origin logs are recorded with `vm.recordLogs()` and fed to `react()`, and the
recorded callback requests are delivered through a mock proxy that injects the reactive
address exactly as the real proxy does. 22 tests including a fuzz test that the vault only
fills when the live price has crossed the trigger.

### Rehearse on two local chains

```bash
anvil --port 18545 --chain-id 84532 &        # "Base Sepolia"
anvil --port 18546 --chain-id 5318007 &      # "Lasna"
cast rpc anvil_setCode 0x8888888888888888888888888888888888888888 \
  "$(forge inspect test/utils/Mocks.sol:MockSystem deployedBytecode)" --rpc-url http://127.0.0.1:18546
export PRIVATE_KEY=<an anvil dev key> ORIGIN_RPC=http://127.0.0.1:18545 LASNA_RPC=http://127.0.0.1:18546
export CALLBACK_PROXY=0x476F44b11F5C942c58f4c8E3d0300E5710743585
./script/deploy.sh
node script/local/anvil-relay.mjs &          # stands in for Reactive Network
./script/demo.sh
```

## Deploy to testnet

You need one key funded with Base Sepolia ETH and with lREACT on Lasna.
lREACT comes from the Reactive faucet: send Sepolia ETH to the faucet contract
(`0x2afaFD298b23b62760711756088F75B7409f5967` on Base Sepolia,
`0x9b9BB25f1A81078C544C829c5EB7822d747Cf434` on Ethereum Sepolia; 1 ETH → 100 lREACT, max 5 ETH
per transaction) — see [the docs](https://dev.reactive.network/reactive-mainnet).

```bash
export PRIVATE_KEY=0x...      # read from the environment only, never written to disk
./script/deploy.sh            # Base Sepolia → Lasna
# or: ORIGIN_RPC=https://sepolia.unichain.org ./script/deploy.sh
```

`deploy.sh` predicts the reactive contract address from the deployer's Lasna nonce, deploys the
tokens, pair and vault (which trusts that address) on the origin chain, then deploys
`TripwireReactive` on Lasna and checks the address matches. Addresses land in `deployments/`.

| Setting | Default | Meaning |
|---|---|---|
| `VAULT_FUNDING_WEI` | 0.01 ether | origin-chain balance the vault uses to pay for callbacks |
| `REACTIVE_FUNDING_WEI` | 2 ether (lREACT) | reactive contract balance for reactive transactions |
| `CALLBACK_GAS` | 600000 | gas limit of each `execute` callback |
| `CALLBACK_PROXY` | by chain id | Base Sepolia `0x476F…3585`, Unichain Sepolia `0x775c…66C1` |

## Demo and latency

```bash
./script/demo.sh   # place stop-loss + take-profit, crash the price, pump it, print latency
```

`script/measure-latency.mjs` pairs every `OrderExecuted` with the `TriggerFired` log on Lasna and
prints three timestamps per fill: origin `Sync` block → Lasna reaction → origin callback block.

## Deployment (Lasna + Base Sepolia)

| Contract | Network | Address |
|---|---|---|
| TripwireReactive | Reactive Lasna (5318007) | `0x2732D2078c3fE1CC3f665Ff6Bd5cb7e30589F929` |
| TripwireVault | Base Sepolia (84532) | [`0x872179D8B88E51450D3B25Adc48F12d2Bd38A032`](https://sepolia.basescan.org/address/0x872179D8B88E51450D3B25Adc48F12d2Bd38A032) |
| MiniPair (tWETH/tUSD) | Base Sepolia (84532) | [`0xfcFdB9241BCE953c0890654a04ba0feD9D6d8c44`](https://sepolia.basescan.org/address/0xfcFdB9241BCE953c0890654a04ba0feD9D6d8c44) |
| tWETH | Base Sepolia (84532) | [`0x1F5E80138C092228e017ddCDDc2fb9D900CD87BB`](https://sepolia.basescan.org/address/0x1F5E80138C092228e017ddCDDc2fb9D900CD87BB) |
| tUSD | Base Sepolia (84532) | [`0xC28fceAa8B23ecF4Ae421E28401836e6B4735af5`](https://sepolia.basescan.org/address/0xC28fceAa8B23ecF4Ae421E28401836e6B4735af5) |

### Full loop transactions

| Step | Network | Stop-loss (order #1) | Take-profit (order #2) |
|---|---|---|---|
| Order placed (`placeOrder`) | Base Sepolia | [`0x5a796923…de2b3c`](https://sepolia.basescan.org/tx/0x5a796923ba77441b0d9d478695505e838d1e7e76eaf8f7f8d7fe18b4c8de2b3c) | [`0x6100965f…79ea9d`](https://sepolia.basescan.org/tx/0x6100965fcbd595c5867720e3eebd3e3603b4cdc852c2471a8d77d08d9479ea9d) |
| Order mirrored (`react` on `OrderPlaced`) | Lasna | [`0xb00538a7…a23b9d`](https://lasna.reactscan.net/tx/0xb00538a769725f1007172857f62a5bca8b2e3b0598f1cf75d080d5c8c3a23b9d) | [`0xe7261710…9f55df`](https://lasna.reactscan.net/tx/0xe7261710bec5c32623f95603c9feece0e3839d0cf66d0080ea264876ec9f55df) |
| Price move (`Sync` that crossed the trigger) | Base Sepolia | [`0x9508213f…4513ff`](https://sepolia.basescan.org/tx/0x9508213fb9dc245713317589cf1817e5816ba4d197a2e30cdbfc8a6dd24513ff) (crash) | [`0xf1589eb5…1401cb`](https://sepolia.basescan.org/tx/0xf1589eb5b77850ed69eb69e2180b4ab36361c88662d341b65239f0fbd51401cb) (pump) |
| Trigger fired (`react` → `requestCallbackV_1_0`) | Lasna | [`0xf1de0952…47d8d9`](https://lasna.reactscan.net/tx/0xf1de0952194df8a84f9bda76de4e77406e2b392c7a7aa699dccb523afe47d8d9) | [`0x18922002…e135ad`](https://lasna.reactscan.net/tx/0x1892200258d4aa1ce3c8b6ed5e0d772fb7c768f7036cc64c1985129ae4e135ad) |
| Callback filled the order (`execute` → `OrderExecuted`) | Base Sepolia | [`0xac2cb096…38b3a6`](https://sepolia.basescan.org/tx/0xac2cb096110f32ba2f06029124eed2dd25e43e5d2632e2f7808eacad1f38b3a6) | [`0x53f7f935…285327`](https://sepolia.basescan.org/tx/0x53f7f935007fc8e2cc09e90451d480322e5ea60b1fd5908cdf0c91676c285327) |
| Mirror closed (`react` on `OrderExecuted`) | Lasna | [`0xe50dc361…ab22e3`](https://lasna.reactscan.net/tx/0xe50dc3618c15bedf3818d7a5e8ecbd1f80a737bb4df62d3d8c9e27e953ab22e3) | [`0x764cebc0…c2dc43`](https://lasna.reactscan.net/tx/0x764cebc0cc50aad90650afa166586de2e10363474fa19e394e8793dd0ac2dc43) |

### Measured latency

| Order | Crossing `Sync` block | Fill block | Full loop (origin blocks) | Full loop (block timestamps) | Fill price | Out |
|---|---|---|---|---|---|---|
| #1 stop-loss (sell tWETH below 2,500) | 67631263 | 67631267 | +4 | ≈ 1 s | 2,392.35 | 2,364.13 tUSD |
| #2 take-profit (sell tWETH above 3,500) | 67631358 | 67631362 | +4 | ≈ 1 s | 3,750.12 | 3,697.68 tUSD |

Measured on 2026-12-05 with `node script/measure-latency.mjs` (raw output in the submission). Block timestamps are whole
seconds and the two chains' clocks are independent, so the block delta on the origin chain is the exact figure.

## Limits and next steps

- One vault per pair, selling against that pair only. A router and multi-pair vault are the next step.
- `minAmountOut` is the user's floor; a gapped market can leave a stop-loss open (it re-arms on the next `Sync`).
- 64 mirrored orders per reactive contract keeps `react` bounded; larger books would shard by price band.

## License

MIT for the code in this repository (see [LICENSE](LICENSE)). Dependencies keep their own licenses.
