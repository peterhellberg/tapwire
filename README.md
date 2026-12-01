# tapwire

tapwire is a small, dependency-free Zig driver for the ACS ACR122/U NFC reader (USB CCID,
PN532 inside). The protocol core is transport-independent, so the same code
runs natively via libusb-0.1 or as a WebAssembly module driven by WebUSB.

## Layout

- `src/protocol.zig` - protocol core: CCID framing, APDUs (incl. `61xx` GET
  RESPONSE), PN532 commands, `Device` (sync) and `OpEngine` (split-phase).
- `src/libusb_abi.zig` - minimal libusb-0.1 ABI declarations (no C headers needed).
- `src/libusb.zig` - bulk USB transport for native code.
- `src/main.zig` - CLI demo.
- `src/wasm.zig` - WASM exports used by the browser glue.
- `src/fake.zig` - software ACR122U for CI: interprets CCID/APDU/PN532
  commands behind the same `Usb` pipe as the real backend.
- `web/tapwire.js`, `web/index.html` - WebUSB glue and demo page.

## Native

Requires libusb-0.1 (`libusb-dev` on Debian/Ubuntu).

```sh
zig build          # zig-out/bin/tapwire, zig-out/bin/tapwire.wasm
zig build run      # open reader, print PN532 version, poll for a tag 5 times
zig build test     # 15 protocol tests against the fake, no hardware needed
node web/test.js   # mocked WebUSB/WASM boundary test
```

The fake reader lives in `src/fake.zig` and is exercised by the Zig test suite
and by `.github/workflows/ci.yml`. It answers power-on, PICC parameters, SAM
configuration, `GetFirmwareVersion`, `InListPassiveTarget`, `InDataExchange`,
`InRelease`, LED control and the `61xx` GET RESPONSE chain. Configure `uid`,
`has_target`, `packet_size`, `next_status`, etc. CI needs only Zig and
`libusb-dev` - no card reader:

```zig
const Fake = @import("fake.zig").Fake;
var fake = Fake{ .uid = .{ 4, 0x93, 0x1a, 0x12, 0x24 }, .uid_len = 5 };
var dev = core.Device.init(fake.usb());
try dev.setup();
const target = try core.parseTarget(try dev.poll(&out));
```

Use it from your own Zig code:

```zig
const core = @import("protocol.zig");
const native = @import("libusb.zig");

var usb = try native.NativeUsb.open();
defer usb.close();
var dev = core.Device.init(usb.usb());
try dev.setup();

var out: [core.max_frame]u8 = undefined;
const fw = try dev.firmwareVersion(&out);      // e.g. 32 01 06 07
const resp = try dev.poll(&out);                // InListPassiveTarget
const tag = try core.parseTarget(resp);        // tag.uid
try dev.release();
```

Other methods: `readerVersion`, `transceive`, `setLed`. All take a caller-owned
output buffer, so no allocator is needed on the native path.

On Linux, non-root access needs a udev rule for VID `072f` (for example
`SUBSYSTEM=="usb", ATTR{idVendor}=="072f", MODE="0666"`). Do not run
`usb_set_configuration` on an already-configured ACR122 - it wedges the bulk
endpoints; the kernel selects configuration 1 for you. If a kernel driver
(`pn533_usb` on Linux) owns interface 0, the backend detaches it after a failed
claim and retries, so repeated runs work without a manual USB reset.

## Browser (WebUSB)

```sh
zig build                        # emits zig-out/bin/tapwire.wasm
cd web && python3 -m http.server 8000
```

Open `http://localhost:8000/index.html` in Chrome/Edge, click **Connect
reader**, then **Poll for tag**. WebUSB needs localhost or HTTPS.

The WASM module has no imports and exports:

- `tapwire_alloc(size) -> ptr`, `tapwire_free(ptr, size)`
- `tapwire_begin(op, data, len, out, cap) -> i32`
- `tapwire_feed(resp, len, out, cap) -> i32`
- `tapwire_last_error() -> i32`
- `tapwire_parse_target(resp, len, uid_out, cap) -> i32`

Return convention: `-1` is an error, `<=-2` means "perform one USB write of
`-ret-2` bytes from `out` and feed back the CCID reply", `>=0` is the result
length in `out`. Ops are `init=0, readerVersion=1, pn532Version=2, poll=3,
transceive=4, release=5, setLed=6`. This split-phase design avoids blocking
the WASM thread on async WebUSB calls - no SharedArrayBuffer or worker needed.
`node web/test.js` exercises the whole JS/WASM boundary with a mocked device.

## Notes

- Verified on real ACR122U hardware with a card present: PN532 firmware
  `32 01 06 07` and UID `931a1224`. The poll reply layout includes both `NbTg`
  and `Tg` before ATQA/SAK/UID, as in libnfc.
- The reader-version APDU (`FF 00 00 00 00`) returned `ICC_MUTE` on the test
  device; `firmwareVersion()` (PN532) works and is used by the demo.
  `InRelease` also returns `ICC_MUTE` there, so `release()` treats that as
  benign cleanup.
- Reader PIDs: `2200`, `2214`, `2234`, `90cc`.

Skipped: card-emulation/target mode, MIFARE Classic key/auth helpers, and
hardware flow-control edge cases. The USB test host needed a port reset
between runs; that is a host quirk, not handled in the driver.
