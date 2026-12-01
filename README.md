# Tapwire

[![CI](https://github.com/peterhellberg/tapwire/actions/workflows/ci.yml/badge.svg)](https://github.com/peterhellberg/tapwire/actions/workflows/ci.yml)
[![Zig 0.17.1](https://img.shields.io/badge/zig-0.17.1-f7a41d)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

A small, dependency-free Zig driver for the **ACS ACR122U** NFC reader
(USB CCID with a PN532 inside), that works both natively and in the browser.

- **One protocol core:** CCID framing, APDUs and PN532 commands, independent
  of the transport.
- **Native:** a CLI and a library on top of libusb-0.1.
- **Browser:** the same core compiled to WebAssembly, talking to the reader
  through a tiny loopback HTTP proxy.
- **No hardware needed for tests:** a software ACR122U runs in CI.

> [!NOTE]
> Why a proxy? Chrome treats CCID readers as a "protected class" and refuses
> WebUSB access to them, and Firefox has no WebUSB at all. `tapwire-proxy`
> forwards one CCID frame per HTTP request, so the protocol logic stays in
> WASM and the page works in Chrome, Firefox and Safari.

## Contents

- [Quick start](#quick-start)
- [Requirements](#requirements)
- [Usage](#usage)
  - [Command line](#command-line)
  - [Browser demo](#browser-demo)
  - [JavaScript API](#javascript-api)
  - [Zig API](#zig-api)
  - [LED and buzzer](#led-and-buzzer)
- [WebAssembly ABI](#webassembly-abi)
- [Proxy](#proxy)
- [Testing](#testing)
- [Project layout](#project-layout)
- [Hardware notes](#hardware-notes)
- [License](#license)

## Quick start

```sh
zig build                          # CLI, proxy, and web/tapwire.wasm
sudo ./zig-out/bin/tapwire-proxy   # terminal 1: bridge the reader to the browser
zig build web                      # terminal 2: serve the demo page
```

Open <http://localhost:8764/> (`zig build web` opens it for you) and place a
tag on the reader. The page connects by itself and reads tags automatically.

> [!TIP]
> `zig build web` uses [live](https://github.com/peterhellberg/live), a
> static server with live reload. Install it with
> `go install github.com/peterhellberg/live@latest`. It serves `web/` on
> `127.0.0.1:8764`, next to the proxy on `8765`, and reloads the page when
> files in `web/` change. Any other static server works too, as long as the
> page is opened from `localhost`.

> [!Note]
> No reader at hand? Run `zig build proxy -- --fake` instead to bridge a
> software ACR122U that always has a tag in the field, or
> `zig build proxy -- --demo` for one whose tags arrive, leave and swap on a
> 13-second loop, which exercises every state of the page.

## Requirements

- [Zig](https://ziglang.org/) 0.17.1
- libusb-0.1 for the native CLI and proxy _(the browser module needs nothing)_

| Platform      | Install                       | Notes                                                    |
| ------------- | ----------------------------- | -------------------------------------------------------- |
| Debian/Ubuntu | `sudo apt install libusb-dev` | libusb 0.1.12; CI uses Ubuntu 24.04 and 26.04            |
| macOS         | `brew install libusb-compat`  | Zig finds `/opt/homebrew/lib` or `/usr/local/lib` itself |

> [!NOTE]
> Homebrew's `libusb` formula is libusb 1.0 only. Tapwire uses the 0.1 ABI,
> which on macOS comes from `libusb-compat`.

> [!IMPORTANT]
> **macOS:** the system CCID driver claims the reader's PICC interface, and
> libusb needs root (or the `com.apple.vm.device-access` entitlement) to
> detach it. Run the built binaries with `sudo` rather than through
> `zig build run`. Without it the driver reports `AccessDenied` with a hint.

> [!TIP]
> **Linux:** for non-root access, add a udev rule for vendor ID `072f`, for
> example `SUBSYSTEM=="usb", ATTR{idVendor}=="072f", MODE="0666"`. If a
> kernel driver (`pn533_usb`) owns interface 0, Tapwire detaches it and
> retries automatically.

## Usage

### Command line

```sh
zig build                       # tapwire, tapwire-proxy and tapwire.wasm
zig build run                   # report tags as they arrive and leave
zig build run -- --demo         # same, with the software reader's demo cycle
zig build proxy                 # serve the reader on http://127.0.0.1:8765/exchange
zig build proxy -- --fake       # same, with the software reader
zig build proxy -- --demo       # software reader with tags coming and going
zig build web                   # build, then serve web/ with live reload
```

On macOS, run the binaries in `zig-out/bin/` with `sudo` instead (see above).

The `tapwire` CLI works like the web page's Auto-read: it polls the reader,
prints a line whenever a tag arrives or leaves, and flashes and beeps on each
new tag. Events go to stdout, status messages to stderr.

In a color terminal each event also shows the tag's identicon, the same
pattern and colors as on the web page, drawn with half-block characters. It
is left out when stdout is piped, with `--json`, with `--no-icons`, or when
`NO_COLOR` is set. Likewise, status lines on stderr are grey and errors red
when stderr is a terminal (in both `tapwire` and `tapwire-proxy`), so the
events stand out.

The reader's LEDs show its state, like the ACR122U's own convention: red
while the CLI is polling an empty field, green while a tag is present, and
off once the CLI exits (including on Ctrl+C). On a reader error the red LED
blinks three times before the CLI gives up.

```console
$ sudo ./zig-out/bin/tapwire
tapwire: ACR122U, PN532 firmware 32 01 06 07
tapwire: waiting for tags (Ctrl+C to quit)
TAG 04:0A:40:72:8C:58:85
REMOVED 04:0A:40:72:8C:58:85
```

| Option                    | Effect                                            |
| ------------------------- | ------------------------------------------------- |
| `--once`                  | Wait for one tag, print it and exit               |
| `--json`                  | One JSON object per line (NDJSON), see below      |
| `--fake`, `--demo`        | Software reader, constant or cycling tags         |
| `--no-flash`, `--no-beep` | Turn off the LED flash or the beep                |
| `--no-icons`              | Don't draw tag identicons                         |

With `--json`, every line is an event with a UTC `time`:

```json
{"event":"ready","reader":"ACR122U","firmware":"32010607","time":"2026-12-01T15:53:44.265Z"}
{"event":"tag","uid":"04:0A:40:72:8C:58:85","sak":"08","time":"2026-12-01T15:53:46.395Z"}
{"event":"removed","uid":"04:0A:40:72:8C:58:85","time":"2026-12-01T15:53:49.427Z"}
```

A reader failure ends with an `{"event":"error",…}` line and exit status 1.

> [!TIP]
> `uid=$(sudo ./zig-out/bin/tapwire --once 2>/dev/null | cut -d' ' -f2)` waits
> for a tag and stores its UID; `tapwire --json 2>/dev/null | jq` works too.
>
> Drop stderr (or send it to a file) when piping: the status lines would
> otherwise mix with the piped output on your terminal.

### Browser demo

The demo page in `web/` connects to the proxy as soon as it loads, retries
every two seconds until the proxy answers, and reconnects on its own if the
proxy or reader goes away.

- **Auto-read** (on by default) polls about every 300 ms and logs only
  changes: a tag arriving, being swapped, or being removed. It pauses while
  the tab is hidden.
- Turn Auto-read off to read on demand with **Read tag**.
- Each tag gets a generated icon (identicon) derived from its UID, in the tag
  panel and the activity log, so different cards are easy to tell apart.
  Colors come from the [Apollo](https://lospec.com/palette-list/apollo)
  palette: a mirrored silhouette in one ramp, with an accent band from a
  second ramp.
- UIDs are shown and copied (**Copy UID**) colon-separated, e.g.
  `93:1A:12:24`.
- Each newly detected tag gets a short green LED flash and a beep on the
  reader.
- **Settings** holds the proxy URL (for `--port`; changing it reconnects)
  and separate toggles for the LED flash and the beep. Settings and the
  Auto-read choice are remembered in the browser (`localStorage`).

> [!Important]
> Browsers only let the page reach the proxy from a secure context, 
> so serve it from `localhost` or over HTTPS.

### JavaScript API

```js
import { Tapwire, loadWasm } from "./tapwire.js";

const wasm = await loadWasm("./tapwire.wasm");
const reader = await Tapwire.connect(wasm); // or Tapwire.connect(wasm, url)
await reader.setup();

const uid = await reader.poll(); // Uint8Array, or null if no tag
if (uid) {
  await reader.release();
  await reader.signal(); // green flash + beep; or signal({ flash, beep })
}
```

Other methods: `firmwareVersion()`, `readerVersion()`, `transceive(data)`,
`setLed({ state, t1, t2, repeat, buzzer })` and `close()`.

> [!IMPORTANT]
> The proxy handles one exchange at a time. Await each call before starting
> the next; the demo's auto-read loop does exactly that.

### Zig API

```zig
const protocol = @import("protocol.zig");
const libusb = @import("libusb.zig");

var usb = try libusb.Native.open();
defer usb.close();

var dev = protocol.Device.init(usb.usb());
try dev.setup();

var out: [protocol.max_frame]u8 = undefined;
const fw = try dev.firmwareVersion(&out); // e.g. 32 01 06 07
const tag = try core.parseTarget(try dev.poll(&out));
// tag.uid, tag.sens_res, tag.sel_res
try dev.release();
```

Other methods: `readerVersion`, `transceive` and `setLed`. All of them write
into a caller-owned buffer, so the native path needs no allocator.

### LED and buzzer

`setLed` drives the ACR122U's bi-color LED and buzzer with the APDU
`FF 00 40 <state> 04 <t1> <t2> <repeat> <buzzer>`.

```zig
// Green flash with a 200 ms beep; the red LED is left as is.
try dev.setLed(.{ .state = 0xa8, .t1 = 2, .t2 = 1, .repeat = 1, .buzzer = 1 });
```

| Field    | Meaning                                                |
| -------- | ------------------------------------------------------ |
| `state`  | Bitmask, see below                                     |
| `t1`     | Initial blink duration, in 100 ms units                |
| `t2`     | Toggle blink duration, in 100 ms units                 |
| `repeat` | Number of blink repetitions                            |
| `buzzer` | `0` off, `1` during T1, `2` during T2, `3` during both |

| Bit | `state` meaning   | Bit | `state` meaning           |
| --: | ----------------- | --: | ------------------------- |
|   0 | Final red state   |   4 | Initial red blink state   |
|   1 | Final green state |   5 | Initial green blink state |
|   2 | Red state mask    |   6 | Red blink mask            |
|   3 | Green state mask  |   7 | Green blink mask          |

## WebAssembly ABI

The WASM module never touches USB. It hands JS one CCID frame at a time and
is fed the reply, so nothing blocks and no worker or `SharedArrayBuffer` is
needed.

| Export                                                  | Purpose                            |
| ------------------------------------------------------- | ---------------------------------- |
| `tapwire_alloc(size) -> ptr`, `tapwire_free(ptr, size)` | Buffers in WASM memory             |
| `tapwire_begin(op, data, len, out, cap) -> i32`         | Start an operation                 |
| `tapwire_feed(resp, len, out, cap) -> i32`              | Continue it with a CCID reply      |
| `tapwire_last_error() -> i32`                           | Error code after a `-1` return     |
| `tapwire_parse_target(resp, len, uid_out, cap) -> i32`  | Extract the UID from a poll result |

`begin` and `feed` return:

- `-1`: error, see `tapwire_last_error()`
- `<= -2`: send the `-ret - 2` bytes in `out` and feed back the reply
- `>= 0`: done, the result is that many bytes in `out`

Operations: `init=0`, `readerVersion=1`, `pn532Version=2`, `poll=3`,
`transceive=4`, `release=5`, `setLed=6`.

## Proxy

`tapwire-proxy` listens on `127.0.0.1:8765` only; nothing is exposed to the
network.

| Request          | Response                                  |
| ---------------- | ----------------------------------------- |
| `POST /exchange` | Body: one CCID command. Reply: CCID reply |
| `GET /health`    | `tapwire-proxy ok`                        |
| `OPTIONS /…`     | CORS preflight                            |

Options: `--port <n>` (`0` picks a free port and prints it), `--fake`,
`--demo` (the software reader with a repeating cycle of no tag, a 7-byte tag,
removal, a 4-byte tag, then a direct swap to another 7-byte tag; implies
`--fake`), and `--help`.

> [!CAUTION]
> Requests carrying an `Origin` header are rejected unless the origin is
> `localhost`, `127.0.0.1` or `[::1]`. This keeps other websites from
> reading tags through your browser. Don't loosen it without a reason.

## Testing

```sh
zig build test              # protocol tests against the software reader
node --test 'web/test/*.test.js' # JS: mocked proxy, real proxy + WASM + software reader
```

The software reader in `src/fake.zig` answers power-on, PICC parameters, SAM
configuration, `GetFirmwareVersion`, `InListPassiveTarget`, `InDataExchange`,
`InRelease`, LED control and the `61xx` GET RESPONSE chain. Configure it
through fields such as `uid`, `has_target`, `packet_size` and `next_status`:

```zig
const fake = @import("fake.zig");

var fake_reader = fake.Reader{ .uid = .{ 4, 0x93, 0x1a, 0x12, 0x24 }, .uid_len = 5 };
var dev = core.Device.init(fake_reader.usb());
try dev.setup();
const target = try core.parseTarget(try dev.poll(&out));
```

CI (`.github/workflows/ci.yml`) needs only Zig, `libusb-dev` and Node, with no
card reader.

## Project layout

| Path                                                | Contents                                                      |
| --------------------------------------------------- | ------------------------------------------------------------- |
| `src/abi.zig`                                       | Minimal libusb-0.1 ABI declarations, no C headers needed      |
| `src/protocol.zig`                                  | Protocol core: CCID, APDUs, PN532, `Device` and `Engine`      |
| `src/fake.zig`                                      | Software ACR122U for tests                                    |
| `src/identicon.zig`                                 | Terminal identicons, matching `web/identicon.js`              |
| `src/libusb.zig`                                    | Native bulk USB transport                                     |
| `src/main.zig`                                      | CLI: reports tags as they come and go, optionally as JSON     |
| `src/proxy.zig`                                     | Loopback HTTP bridge, one CCID exchange per POST              |
| `src/wasm.zig`                                      | WebAssembly exports                                           |
| `web/index.html`                                    | Demo page, with `style.css`, `app.js` and `identicon.js`      |
| `web/tapwire.js`                                    | Browser library: WASM driver and proxy transport              |
| `web/test/`                                         | JS tests: `proxy.test.js` (mocked HTTP), `e2e.test.js` (real proxy), `fake-reader.js` |

`Device` is the synchronous driver used natively; `Engine`
is its split-phase counterpart, used by the WASM exports.

## Hardware notes

- Verified on a real ACR122U with a card present: PN532 firmware `32 01 06 07`
  and UID `931a1224`. The poll reply includes both `NbTg` and `Tg` before
  ATQA/SAK/UID, as in libnfc.
- Supported product IDs (vendor `072f`): `2200`, `2214`, `2234`, `90cc`.
- The reader-version APDU (`FF 00 00 00 00`) answered `ICC_MUTE` on the test
  device, so the demo uses the PN532 `firmwareVersion()` instead.
- `InRelease` also answers `ICC_MUTE`, so `release()` treats that as success,
  natively and in WASM.
- LED control answers `90 <LED state>` rather than `90 00`; both drivers
  accept any `90 xx`.
- The reader beeps on its own whenever it detects a card. Setup turns that off
  (`FF 00 52 00 00`, best effort), so the only beep is the one asked for via
  `setLed`/`signal`.

> [!WARNING]
> Never call `usb_set_configuration` on an already-configured ACR122; it
> wedges the bulk endpoints. The kernel selects configuration 1 for you.

Not implemented: card emulation (target mode), MIFARE Classic key and
authentication helpers, and hardware flow-control edge cases. The USB test
host needed a port reset between runs; that is a host quirk the driver does
not handle.

## License

[MIT](LICENSE)
