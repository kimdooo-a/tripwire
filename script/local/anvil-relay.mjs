#!/usr/bin/env node
// Local stand-in for Reactive Network between two anvil nodes, for rehearsing the
// scripts without testnet funds. NOT used on Lasna — there the real system contract
// and callback proxy do this work.
//
//   origin anvil : chain id 84532 (or 1301), port 18545
//   lasna anvil  : chain id 5318007, port 18546, MockSystem code set at 0x8888...8888
//
// It forwards every pair/vault log to TripwireReactive.react (impersonating the system
// contract), then delivers each recorded callback request to the vault (impersonating
// the callback proxy and injecting the reactive address as the first argument).
// Requires `cast` on PATH. Usage: node script/local/anvil-relay.mjs [--once]
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";

const ORIGIN_RPC = process.env.ORIGIN_RPC ?? "http://127.0.0.1:18545";
const LASNA_RPC = process.env.LASNA_RPC ?? "http://127.0.0.1:18546";
const SYSTEM = "0x8888888888888888888888888888888888888888";
const ONCE = process.argv.includes("--once");

const cast = (...args) => execFileSync("cast", args, { encoding: "utf8" }).trim();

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

async function waitReceipt(url, hash) {
  for (;;) {
    const r = await rpc(url, "eth_getTransactionReceipt", [hash]);
    if (r) return r;
    await new Promise((s) => setTimeout(s, 100));
  }
}

async function sendAs(url, from, to, data, gas) {
  await rpc(url, "anvil_impersonateAccount", [from]);
  await rpc(url, "anvil_setBalance", [from, "0x56BC75E2D63100000"]);
  const hash = await rpc(url, "eth_sendTransaction", [{ from, to, data, gas: "0x" + BigInt(gas).toString(16) }]);
  const rcpt = await waitReceipt(url, hash);
  await rpc(url, "anvil_stopImpersonatingAccount", [from]);
  return rcpt;
}

const chainId = Number(await rpc(ORIGIN_RPC, "eth_chainId", []));
const origin = JSON.parse(readFileSync(`deployments/${chainId}.json`, "utf8"));
const lasna = JSON.parse(readFileSync("deployments/lasna.json", "utf8"));
const watched = new Set([origin.pair.toLowerCase(), origin.vault.toLowerCase()]);

// Progress survives `--once` runs so no log is forwarded twice.
const STATE = "deployments/.local-relay.json";
const saved = existsSync(STATE) ? JSON.parse(readFileSync(STATE, "utf8")) : null;
const fresh = !saved || saved.vault !== origin.vault;
let nextBlock = BigInt(fresh ? origin.deployBlock : saved.nextBlock);
let delivered = fresh ? 0 : saved.delivered;
const save = () => writeFileSync(STATE, JSON.stringify({ vault: origin.vault, nextBlock: nextBlock.toString(), delivered }));

const REACT_SIG = "react((uint256,address,uint256,uint256,uint256,uint256,bytes,uint256,uint256,uint256,uint256,uint256))";

async function tick() {
  const head = BigInt(await rpc(ORIGIN_RPC, "eth_blockNumber", []));
  if (head >= nextBlock) {
    const logs = await rpc(ORIGIN_RPC, "eth_getLogs", [
      { fromBlock: "0x" + nextBlock.toString(16), toBlock: "0x" + head.toString(16) },
    ]);
    nextBlock = head + 1n;
    for (const l of logs) {
      if (!watched.has(l.address.toLowerCase())) continue;
      const t = l.topics.map((x) => BigInt(x).toString());
      while (t.length < 4) t.push("0");
      const tuple = `(${chainId},${l.address},${t[0]},${t[1]},${t[2]},${t[3]},${l.data},${BigInt(l.blockNumber)},${l.topics.length},${BigInt(l.blockHash)},${BigInt(l.transactionHash)},${BigInt(l.logIndex)})`;
      const data = cast("calldata", REACT_SIG, tuple);
      const r = await sendAs(LASNA_RPC, SYSTEM, lasna.reactive, data, 3_000_000);
      console.log(`react  <- ${l.topics[0].slice(0, 10)} from ${l.address.slice(0, 10)}  lasna tx ${r.transactionHash} status ${r.status}`);
    }
  }

  const count = Number(cast("call", SYSTEM, "requestCount()(uint256)", "--rpc-url", LASNA_RPC).split(" ")[0]);
  for (; delivered < count; delivered++) {
    const out = cast("call", SYSTEM, "request(uint256)((address,uint256,address,uint64,bytes))", String(delivered), "--rpc-url", LASNA_RPC);
    // (requester, chainId, recipient, gasLimit, payload)
    const m = out.match(/^\((0x[0-9a-fA-F]{40}), (\d+)[^,]*, (0x[0-9a-fA-F]{40}), (\d+)[^,]*, (0x[0-9a-fA-F]*)\)$/);
    if (!m) throw new Error(`cannot parse request: ${out}`);
    const [, requester, , recipient, gasLimit, payload] = m;
    const injected = payload.slice(0, 10) + requester.slice(2).toLowerCase().padStart(64, "0") + payload.slice(74);
    const r = await sendAs(ORIGIN_RPC, origin.callbackProxy, recipient, injected, Number(gasLimit) + 100_000);
    console.log(`callback -> ${recipient.slice(0, 10)}  origin tx ${r.transactionHash} status ${r.status}`);
  }
  save();
}

do {
  await tick();
  if (!ONCE) await new Promise((s) => setTimeout(s, 500));
} while (!ONCE);
