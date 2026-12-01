// Mocked-WebUSB smoke test for the JS/WASM boundary. Run: node web/test.js
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { Acr122 } from "./tapwire.js";
import { FakeDevice } from "./fake.js";

const wasmBytes = await readFile(new URL("../zig-out/bin/tapwire.wasm", import.meta.url));
const { instance } = await WebAssembly.instantiate(wasmBytes, {});
const wasm = instance.exports;

const device = new FakeDevice();
Object.defineProperty(globalThis, "navigator", {
  value: { usb: { requestDevice: async () => device } },
  configurable: true,
});

const reader = await Acr122.connect(wasm);
await reader.setup();
assert.deepEqual([...await reader.firmwareVersion()], [0x32, 0x01, 0x06, 0x07]);
assert.deepEqual([...await reader.poll()], [0xde, 0xad, 0xbe, 0xef]);
assert.deepEqual([...await reader.transceive(new Uint8Array([0xaa, 0xbb]))], [0x00, 0xaa, 0xbb]);
await reader.release();
await reader.close();
console.log("WebUSB/WASM boundary OK");
