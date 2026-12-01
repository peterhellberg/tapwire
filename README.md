# tapwire

tapwire is a small, dependency-free Zig driver for the ACS ACR122/U NFC reader (USB CCID,
PN532 inside). The protocol core is transport-independent, so the same code
runs natively via libusb-0.1 or as a WebAssembly module driven from the browser.
Since Chrome treats CCID readers as a "protected class" and disallows WebUSB
for them (and Firefox has no WebUSB), the browser talks to a small native HTTP
proxy over loopback instead.

## Layout

- `src/protocol.zig` - protocol core: CCID framing, APDUs (incl. `61xx` GET
  RESPONSE), PN532 commands, `Device` (sync) and `OpEngine` (split-phase).
- `src/libusb_abi.zig` - minimal libusb-0.1 ABI declarations (no C headers needed).
- `src/libusb.zig` - bulk USB transport for native code.
- `src/main.zig` - CLI demo.
- `src/proxy.zig` - native HTTP bridge: one CCID exchange per POST on loopback.
- `src/wasm.zig` - WASM exports used by the browser glue.
- `src/fake.zig` - software ACR122U for CI: interprets CCID/APDU/PN532
  commands behind the same `Usb` pipe as the real backend.
- `web/tapwire.js` - browser glue: WASM protocol engine plus WebUSB and proxy
  transports; `web/index.html` is the demo page.
- `web/fake.js`, `web/test.js`, `web/proxy-test.js`, `web/proxy-e2e.js` - JS
  tests for both transports; the last one runs the real proxy with `--fake`.

## Native

Requires libusb-0.1 (`libusb-dev` on Debian/Ubuntu). CI runs on both Ubuntu
24.04 and 26.04; `libusb-dev` (libusb 0.1.12) is still in the 26.04 `main`
repository.

On macOS, install the compatibility layer with `brew install libusb-compat` —
Homebrew's `libusb` formula is 1.0 only and does not provide the 0.1 ABI this
driver uses. Zig finds the Homebrew library path automatically
(`/opt/homebrew/lib` on Apple Silicon, `/usr/local/lib` on Intel), and the
libusb-0.1 path-buffer layout uses the platform's `PATH_MAX` (1025 bytes on
macOS, 4097 on Linux).

The ACR122U PICC Interface is claimed exclusively by macOS's CCID driver.
libusb needs root privilege (or the `com.apple.vm.device-access` entitlement)
to detach it, so run the built binaries as root rather than via `zig build run`:

```sh
zig build
sudo ./zig-out/bin/tapwire                  # print version, poll for a tag
sudo ./zig-out/bin/tapwire-proxy            # bridge it to the browser
```

Without that privilege the driver reports `AccessDenied` with an explicit
hint; it no longer misleadingly says the reader was not found.

```sh
zig build                    # tapwire, tapwire-proxy and tapwire.wasm
zig build run                # open reader, print PN532 version, poll for a tag 5 times
zig build run-proxy          # bridge the reader to http://127.0.0.1:8765/exchange
zig build run-proxy -- --fake # same, with the software reader (no hardware)
zig build test               # protocol tests against the fake, no hardware needed
node web/test.js             # mocked WebUSB/WASM boundary test
node web/proxy-test.js       # mocked proxy/WASM boundary test
node web/proxy-e2e.js        # real proxy + WASM, with the software reader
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

## Browser (native proxy)

```sh
zig build                             # emits zig-out/bin/tapwire.wasm and tapwire-proxy
zig build run-proxy                   # bridge the real reader, or:
zig build run-proxy -- --fake         # bridge a software reader (no hardware)
cd web && python3 -m http.server 8000
```

Open `http://localhost:8000/index.html` in Chrome, Firefox or Safari, click
**Connect via proxy**, then **Poll for tag**. The page and the proxy both need
localhost or HTTPS. `tapwire-proxy` listens only on `127.0.0.1` (default port
`8765`; `--port 0` prints a free port), and accepts browser requests only from
localhost/127.0.0.1 origins. Nothing is exposed to the LAN.

The protocol stays in WASM: the JS transport just POSTs each CCID frame to
`/exchange` and returns the reply. `GET /health` is a liveness check and
`OPTIONS` handles CORS preflight. In JS:

```js
import { Acr122, loadWasm } from "./tapwire.js";
const wasm = await loadWasm("../zig-out/bin/tapwire.wasm");
const reader = await Acr122.connectProxy(wasm); // or connectProxy(wasm, url)
await reader.setup();
const uid = await reader.poll();
```

The legacy `Acr122.connect(wasm)` WebUSB path is still available for other
devices, but Chrome blocks this CCID reader as a protected-class device and
Firefox has no WebUSB. The proxy therefore replaces only the transport; the
WASM ABI is unchanged:

- `tapwire_alloc(size) -> ptr`, `tapwire_free(ptr, size)`
- `tapwire_begin(op, data, len, out, cap) -> i32`
- `tapwire_feed(resp, len, out, cap) -> i32`
- `tapwire_last_error() -> i32`
- `tapwire_parse_target(resp, len, uid_out, cap) -> i32`

Return convention: `-1` is an error, `<=-2` means "perform one USB write of
`-ret-2` bytes from `out` and feed back the CCID reply", `>=0` is the result
length in `out`. Ops are `init=0, readerVersion=1, pn532Version=2, poll=3,
transceive=4, release=5, setLed=6`. This split-phase design avoids blocking
the WASM thread on async I/O - no SharedArrayBuffer or worker needed.
`node web/test.js` and `node web/proxy-test.js` exercise both JS/WASM
transports with mocked devices; `node web/proxy-e2e.js` runs the real proxy
against the software reader.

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
