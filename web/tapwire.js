// Browser glue for the Zig WASM protocol engine.
// Protocol logic stays in WASM; the transport moves CCID frames via the
// native HTTP proxy (WebUSB was removed: Chrome blocks CCID devices and
// Firefox does not implement WebUSB at all).

export const Op = Object.freeze({
  init: 0,
  readerVersion: 1,
  pn532Version: 2,
  poll: 3,
  transceive: 4,
  release: 5,
  setLed: 6,
});

export const PROXY_URL = "http://localhost:8765/exchange";

const OUT_CAP = 1024;

function checkCcidFrame(bytes) {
  if (bytes.byteLength < 10) throw new Error("short CCID frame from transport");
  const len = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getUint32(1, true);
  if (10 + len !== bytes.byteLength) throw new Error("malformed CCID frame from transport");
  return bytes;
}

// Transport for tapwire-proxy: each CCID exchange is one POST to loopback.
export class ProxyTransport {
  constructor(url = PROXY_URL) {
    this.url = url;
  }

  async exchange(request) {
    const response = await fetch(this.url, {
      method: "POST",
      headers: { "Content-Type": "application/octet-stream" },
      body: request,
    });
    if (!response.ok) {
      const detail = await response.text();
      throw new Error(`tapwire-proxy ${response.status}: ${detail}`);
    }
    return checkCcidFrame(new Uint8Array(await response.arrayBuffer()));
  }

  async close() {
    // The proxy owns the reader and serves other tabs; nothing to tear down.
  }
}

export class Tapwire {
  constructor(wasm, transport) {
    this.wasm = wasm;
    this.transport = transport;
  }

  static async connect(wasm, url = PROXY_URL) {
    return new Tapwire(wasm, new ProxyTransport(url));
  }

  exchange(request) {
    return this.transport.exchange(request);
  }

  // Runs a high-level op. Returns a copy of the PN532/APDU payload.
  async run(op, data = new Uint8Array()) {
    const dataPtr = this.wasm.tapwire_alloc(Math.max(data.length, 1));
    const outPtr = this.wasm.tapwire_alloc(OUT_CAP);
    const respPtr = this.wasm.tapwire_alloc(OUT_CAP);
    if (!dataPtr || !outPtr || !respPtr) throw new Error("WASM allocation failed");
    try {
      new Uint8Array(this.wasm.memory.buffer, dataPtr, data.length).set(data);
      let code = this.wasm.tapwire_begin(op, dataPtr, data.length, outPtr, OUT_CAP);
      for (;;) {
        if (code === -1) throw new Error(`driver error ${this.wasm.tapwire_last_error()}`);
        if (code >= 0) {
          return new Uint8Array(this.wasm.memory.buffer, outPtr, code).slice();
        }
        const request = new Uint8Array(this.wasm.memory.buffer, outPtr, -code - 2).slice();
        const response = await this.exchange(request);
        new Uint8Array(this.wasm.memory.buffer, respPtr, response.length).set(response);
        code = this.wasm.tapwire_feed(respPtr, response.length, outPtr, OUT_CAP);
      }
    } finally {
      this.wasm.tapwire_free(dataPtr, Math.max(data.length, 1));
      this.wasm.tapwire_free(outPtr, OUT_CAP);
      this.wasm.tapwire_free(respPtr, OUT_CAP);
    }
  }

  async setup() {
    await this.run(Op.init);
  }

  async firmwareVersion() {
    return this.run(Op.pn532Version);
  }

  async readerVersion() {
    return this.run(Op.readerVersion);
  }

  async poll() {
    const response = await this.run(Op.poll);
    const ptr = this.wasm.tapwire_alloc(Math.max(response.length, 1));
    const uidPtr = this.wasm.tapwire_alloc(32);
    if (!ptr || !uidPtr) throw new Error("WASM allocation failed");
    try {
      new Uint8Array(this.wasm.memory.buffer, ptr, response.length).set(response);
      const n = this.wasm.tapwire_parse_target(ptr, response.length, uidPtr, 32);
      if (n < 0) return null; // no target in field
      return new Uint8Array(this.wasm.memory.buffer, uidPtr, n).slice();
    } finally {
      this.wasm.tapwire_free(ptr, Math.max(response.length, 1));
      this.wasm.tapwire_free(uidPtr, 32);
    }
  }

  async transceive(data) {
    return this.run(Op.transceive, data);
  }

  async release() {
    await this.run(Op.release);
  }

  // ACR122U LED/buzzer control: `state` is the P2 bitmask (bit 0 final red,
  // 1 final green, 2 red mask, 3 green mask, 4 initial red blink, 5 initial
  // green blink, 6 red blink mask, 7 green blink mask); t1/t2 are blink
  // durations in 100 ms units; buzzer 0 off, 1 during T1, 2 during T2, 3 both.
  async setLed({ state, t1 = 1, t2 = 1, repeat = 1, buzzer = 0 }) {
    await this.run(Op.setLed, new Uint8Array([state, t1, t2, repeat, buzzer]));
  }

  // Tag-read feedback: a short green flash and/or a 200 ms beep. The red LED
  // is never touched; with both off nothing is sent.
  async signal({ flash = true, beep = true } = {}) {
    if (!flash && !beep) return;
    await this.setLed({
      state: flash ? 0xa8 : 0x00, // 0x00 changes no LED, only times the buzzer
      t1: 2,
      t2: 1,
      repeat: 1,
      buzzer: beep ? 1 : 0,
    });
  }

  async close() {
    await this.transport.close();
  }
}

export async function loadWasm(url) {
  const bytes = await fetch(url).then((r) => {
    if (!r.ok) throw new Error(`fetch ${url}: ${r.status}`);
    return r.arrayBuffer();
  });
  const { instance } = await WebAssembly.instantiate(bytes, {});
  return instance.exports;
}
