// Mocked-proxy smoke test for the JS/WASM boundary. Run: node web/proxy-test.js
// Verifies that the browser transport speaks the native proxy's HTTP protocol.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { Acr122, ProxyTransport } from "./tapwire.js";
import { FakeDevice } from "./fake.js";

const wasmBytes = await readFile(new URL("../zig-out/bin/tapwire.wasm", import.meta.url));
const { instance } = await WebAssembly.instantiate(wasmBytes, {});
const wasm = instance.exports;

const fake = new FakeDevice();
let seenMethod;
let seenContentType;
const server = createServer(async (req, res) => {
  seenMethod = req.method;
  seenContentType = req.headers["content-type"];
  res.setHeader("Access-Control-Allow-Origin", "http://localhost:8000");
  if (req.method === "OPTIONS") {
    res.writeHead(204).end();
    return;
  }
  if (req.url !== "/exchange") {
    res.writeHead(404).end("not found");
    return;
  }
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  const request = new Uint8Array(Buffer.concat(chunks));
  await fake.transferOut(2, request);
  const response = await fake.transferIn(0x82, 64);
  const bytes = new Uint8Array(response.data.buffer);
  res.writeHead(200, { "Content-Type": "application/octet-stream" });
  res.end(Buffer.from(bytes));
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/exchange`;

try {
  const reader = await Acr122.connectProxy(wasm, url);
  await reader.setup();
  assert.deepEqual([...await reader.firmwareVersion()], [0x32, 0x01, 0x06, 0x07]);
  assert.deepEqual([...await reader.poll()], [0xde, 0xad, 0xbe, 0xef]);
  assert.deepEqual([...await reader.transceive(new Uint8Array([0xaa, 0xbb]))], [0x00, 0xaa, 0xbb]);
  await reader.release();
  await reader.close();
  assert.equal(seenMethod, "POST");
  assert.equal(seenContentType, "application/octet-stream");

  const transport = new ProxyTransport(`${url}/nope`);
  await assert.rejects(() => transport.exchange(new Uint8Array(10)), /404/);
  console.log("Native proxy/WASM boundary OK");
} finally {
  server.close();
}
