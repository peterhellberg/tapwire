// Thin WebUSB transport for the Zig WASM module.
// All protocol logic lives in WASM; this file only moves bytes and awaits USB.

export const Op = Object.freeze({
  init: 0,
  readerVersion: 1,
  pn532Version: 2,
  poll: 3,
  transceive: 4,
  release: 5,
  setLed: 6,
});

const OUT_CAP = 1024;

export class Acr122 {
  constructor(wasm, device, epOut, epIn) {
    this.wasm = wasm;
    this.device = device;
    this.epOut = epOut;
    this.epIn = epIn;
  }

  static async connect(wasm) {
    const device = await navigator.usb.requestDevice({ filters: [{ vendorId: 0x072f }] });
    await device.open();
    await device.selectConfiguration(1);
    await device.claimInterface(0);
    const alternates = device.configuration.interfaces[0].alternates;
    const iface = alternates.find((a) => a.interfaceClass === 0x0b) ?? alternates[0];
    const epOut = iface.endpoints.find((e) => e.type === "bulk" && e.direction === "out");
    const epIn = iface.endpoints.find((e) => e.type === "bulk" && e.direction === "in");
    if (!epOut || !epIn) throw new Error("reader has no bulk endpoints");
    return new Acr122(wasm, device, epOut.endpointNumber, epIn.endpointNumber);
  }

  // One CCID frame in, one CCID frame out (handles multi-packet replies).
  async exchange(request) {
    await this.device.transferOut(this.epOut, request);
    const chunks = [];
    let received = 0;
    const take = async (count) => {
      while (received < count) {
        const result = await this.device.transferIn(this.epIn, 64);
        const view = new Uint8Array(result.data.buffer, result.data.byteOffset, result.data.byteLength);
        if (view.byteLength === 0) throw new Error("USB read returned no data");
        chunks.push(view.slice());
        received += view.byteLength;
      }
    };
    await take(10);
    const header = new Uint8Array(received);
    let offset = 0;
    for (const chunk of chunks) {
      header.set(chunk, offset);
      offset += chunk.byteLength;
    }
    const total = 10 + new DataView(header.buffer).getUint32(1, true);
    await take(total);
    const frame = new Uint8Array(total);
    offset = 0;
    for (const chunk of chunks) {
      frame.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return frame;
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

  async setLed(led, buzzer, blink) {
    await this.run(Op.setLed, new Uint8Array([led, buzzer, blink]));
  }

  async close() {
    await this.device.close();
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
