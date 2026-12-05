#!/usr/bin/env node
// Full-loop latency report, no dependencies (Node 18+).
// For every OrderExecuted on the origin chain it finds:
//   origin  : the Sync log that crossed the trigger (block + timestamp, carried in the callback payload)
//   reactive: the TriggerFired log on Lasna for the same order (block + timestamp)
//   callback: the block that executed the order on the origin chain
// Usage: ORIGIN_RPC=... LASNA_RPC=... node script/measure-latency.mjs
import { readFileSync } from "node:fs";

const ORIGIN_RPC = process.env.ORIGIN_RPC ?? "https://sepolia.base.org";
const LASNA_RPC = process.env.LASNA_RPC ?? "https://lasna-rpc.rnk.dev/";
const CHUNK = BigInt(process.env.LOG_CHUNK ?? 190); // 공개 RPC eth_getLogs 범위 제한(200) 대응

// cast sig-event "OrderExecuted(uint256,address,uint256,uint256,uint256,uint256,uint256,uint256)"
const ORDER_EXECUTED = "0xb06f06ed255b24be7d8d31546734b51e5f3d62ba154cb76b29dbfa41219d3cfd";
// cast sig-event "TriggerFired(uint256,uint256,uint256,uint256)"
const TRIGGER_FIRED = "0xb459bd5871d8c2d0e5af30f08fc9b8b349a78c298d6086514233c4faa1a07acf";

let rpcId = 0;
async function rpc(url, method, params) {
  const res = await fetch(url, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }),
  });
  const body = await res.json();
  if (body.error) throw new Error(`${method}: ${JSON.stringify(body.error)}`);
  return body.result;
}

const hex = (n) => "0x" + BigInt(n).toString(16);

async function logs(url, address, topic0, fromBlock) {
  const head = BigInt(await rpc(url, "eth_blockNumber", []));
  const out = [];
  for (let from = BigInt(fromBlock); from <= head; from += CHUNK) {
    const to = from + CHUNK - 1n > head ? head : from + CHUNK - 1n;
    out.push(...(await rpc(url, "eth_getLogs", [{ address, topics: [topic0], fromBlock: hex(from), toBlock: hex(to) }])));
  }
  return out;
}

const blockCache = new Map();
async function block(url, n) {
  const key = `${url}#${n}`;
  if (!blockCache.has(key)) blockCache.set(key, await rpc(url, "eth_getBlockByNumber", [hex(n), false]));
  return blockCache.get(key);
}

const words = (data) => data.slice(2).match(/.{64}/g).map((w) => BigInt("0x" + w));

const chainId = Number(await rpc(ORIGIN_RPC, "eth_chainId", []));
const origin = JSON.parse(readFileSync(`deployments/${chainId}.json`, "utf8"));
const lasna = JSON.parse(readFileSync("deployments/lasna.json", "utf8"));

const executed = await logs(ORIGIN_RPC, origin.vault, ORDER_EXECUTED, origin.deployBlock);
const fired = await logs(LASNA_RPC, lasna.reactive, TRIGGER_FIRED, lasna.deployBlock);

if (executed.length === 0) {
  console.log("no OrderExecuted yet");
  process.exit(0);
}

const rows = [];
for (const ex of executed) {
  const id = BigInt(ex.topics[1]);
  // data: amountIn, amountOut, priceAtExecution, originBlock, originTxHash, latencyBlocks
  const [, amountOut, price, originBlock, originTx, latencyBlocks] = words(ex.data);
  const execBlock = await block(ORIGIN_RPC, BigInt(ex.blockNumber));
  const srcBlock = await block(ORIGIN_RPC, originBlock);
  const t0 = Number(BigInt(srcBlock.timestamp));
  const t2 = Number(BigInt(execBlock.timestamp));

  // Matching TriggerFired on Lasna: same order id and same origin tx.
  const tf = fired.find((l) => BigInt(l.topics[1]) === id && words(l.data)[2] === originTx);
  let t1 = null;
  let lasnaBlock = null;
  if (tf) {
    lasnaBlock = BigInt(tf.blockNumber);
    t1 = Number(BigInt((await block(LASNA_RPC, lasnaBlock)).timestamp));
  }

  rows.push({
    order: `#${id}`,
    originTx: "0x" + originTx.toString(16).padStart(64, "0"),
    reactiveTx: tf ? tf.transactionHash : "(not found)",
    callbackTx: ex.transactionHash,
    blocks: `${originBlock} -> ${ex.blockNumber ? BigInt(ex.blockNumber) : "?"} (+${latencyBlocks})`,
    "origin->reactive s": t1 === null ? "?" : t1 - t0,
    "reactive->callback s": t1 === null ? "?" : t2 - t1,
    "full loop s": t2 - t0,
    "price (1e18)": (Number(price) / 1e18).toFixed(2),
    "out (1e18)": (Number(amountOut) / 1e18).toFixed(4),
  });
}

console.log(`origin chain ${chainId}  vault ${origin.vault}`);
console.log(`lasna        ${lasna.reactive}`);
console.table(rows);
console.log("timestamps are whole seconds; block deltas are exact.");
