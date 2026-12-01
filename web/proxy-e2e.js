// End-to-end test: real native proxy (software reader) + real WASM + JS transport.
// Run after `zig build`: node web/proxy-e2e.js
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { Acr122 } from "./tapwire.js";

const wasmBytes = await readFile(new URL("../zig-out/bin/tapwire.wasm", import.meta.url));
const { instance } = await WebAssembly.instantiate(wasmBytes, {});
const wasm = instance.exports;

const binary = fileURLToPath(new URL("../zig-out/bin/tapwire-proxy", import.meta.url));
const child = spawn(binary, ["--fake", "--port", "0"], { stdio: ["ignore", "pipe", "pipe"] });

let stderr = "";
const exchangeUrl = await new Promise((resolve, reject) => {
  const timer = setTimeout(() => reject(new Error(`proxy did not start: ${stderr}`)), 10000);
  const finish = (fn, value) => {
    clearTimeout(timer);
    fn(value);
  };
  child.stderr.on("data", (chunk) => {
    stderr += chunk.toString();
    const match = stderr.match(/listening on (http:\/\/127\.0\.0\.1:\d+\/exchange)/);
    if (match) finish(resolve, match[1]);
  });
  child.on("error", (e) => finish(reject, e));
  child.on("exit", (code) => finish(reject, new Error(`proxy exited ${code}: ${stderr}`)));
});

try {
  const baseUrl = exchangeUrl.replace(/\/exchange$/, "");
  const bad = await fetch(`${baseUrl}/health`, { headers: { Origin: "https://evil.example" } });
  assert.equal(bad.status, 403);
  const good = await fetch(`${baseUrl}/health`, { headers: { Origin: "http://localhost:8000" } });
  assert.equal(good.status, 200);

  const reader = await Acr122.connectProxy(wasm, exchangeUrl);
  await reader.setup();
  assert.deepEqual([...await reader.firmwareVersion()], [0x32, 0x01, 0x06, 0x07]);
  assert.deepEqual([...await reader.poll()], [0x04, 0xa1, 0xb2, 0xc3, 0xd4, 0xe5, 0xf6]);
  assert.deepEqual([...await reader.transceive(new Uint8Array([0xaa, 0xbb]))], [0x00, 0xaa, 0xbb]);
  await reader.release();
  await reader.close();
  console.log("Native proxy end-to-end OK");
} finally {
  child.kill();
}
