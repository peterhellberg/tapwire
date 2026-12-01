// Mocked-WebUSB smoke test for the JS/WASM boundary. Run: node web/test.js
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { Acr122, loadWasm } from "./tapwire.js";

function ccid(payload) {
  const frame = new Uint8Array(10 + payload.length);
  frame[0] = 0x80;
  new DataView(frame.buffer).setUint32(1, payload.length, true);
  frame.set(payload, 10);
  return frame;
}

class FakeDevice {
  constructor() {
    this.request = null;
    this.configuration = {
      interfaces: [{
        alternates: [{
          interfaceClass: 0x0b,
          endpoints: [
            { type: "bulk", direction: "out", endpointNumber: 2 },
            { type: "bulk", direction: "in", endpointNumber: 0x82 },
          ],
        }],
      }],
    };
  }
  async open() {}
  async selectConfiguration() {}
  async claimInterface() {}
  async close() {}
  async transferOut(_ep, bytes) { this.request = bytes; }
  async transferIn(_ep, _len) {
    const r = this.request;
    let response;
    if (r[0] === 0x62) {
      response = ccid([0x3b, 0x00]);
    } else if (r[10] === 0xff && r[11] === 0x00 && r[12] === 0x51) {
      response = ccid([0x90, 0x00]);
    } else if (r[15] === 0xd4 && r[16] === 0x14) {
      response = ccid([0xd5, 0x15, 0x01, 0x90, 0x00]);
    } else if (r[15] === 0xd4 && r[16] === 0x02) {
      response = ccid([0xd5, 0x03, 0x32, 0x01, 0x06, 0x07, 0x90, 0x00]);
    } else if (r[15] === 0xd4 && r[16] === 0x4a) {
      response = ccid([0xd5, 0x4b, 1, 1, 0x04, 0x00, 0x08, 4, 0xde, 0xad, 0xbe, 0xef, 0x90, 0x00]);
    } else {
      throw new Error(`unexpected request: ${[...r].map((b) => b.toString(16)).join(" ")}`);
    }
    return { data: new DataView(response.buffer) };
  }
}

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
await reader.close();
console.log("WebUSB/WASM boundary OK");
