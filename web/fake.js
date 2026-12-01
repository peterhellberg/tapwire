// Shared software ACR122U for the JS transport tests. No hardware required.

export function ccid(payload) {
  const frame = new Uint8Array(10 + payload.length);
  frame[0] = 0x80;
  new DataView(frame.buffer).setUint32(1, payload.length, true);
  frame.set(payload, 10);
  return frame;
}

export class FakeDevice {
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

  async transferOut(_ep, bytes) {
    this.request = bytes;
  }

  async transferIn(_ep, _len) {
    return { data: new DataView(this.reply().buffer) };
  }

  reply() {
    const r = this.request;
    if (r[0] === 0x62) return ccid([0x3b, 0x00]);
    if (r[10] === 0xff && r[11] === 0x00 && r[12] === 0x51) return ccid([0x90, 0x00]);
    if (r[15] === 0xd4 && r[16] === 0x14) return ccid([0xd5, 0x15, 0x01, 0x90, 0x00]);
    if (r[15] === 0xd4 && r[16] === 0x02) return ccid([0xd5, 0x03, 0x32, 0x01, 0x06, 0x07, 0x90, 0x00]);
    if (r[15] === 0xd4 && r[16] === 0x4a) {
      return ccid([0xd5, 0x4b, 1, 1, 0x04, 0x00, 0x08, 4, 0xde, 0xad, 0xbe, 0xef, 0x90, 0x00]);
    }
    if (r[15] === 0xd4 && r[16] === 0x40) return ccid([0xd5, 0x41, 0x00, 0xaa, 0xbb, 0x90, 0x00]);
    if (r[15] === 0xd4 && r[16] === 0x46) return ccid([0xd5, 0x47, 0x00, 0x90, 0x00]);
    throw new Error(`unexpected request: ${[...r].map((b) => b.toString(16)).join(" ")}`);
  }
}
