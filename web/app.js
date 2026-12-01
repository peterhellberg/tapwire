import { PROXY_URL, Tapwire, loadWasm } from "./tapwire.js";
import { identiconSvg } from "./identicon.js";

const AUTO_INTERVAL_MS = 300;
const RETRY_MS = 2000;

const $ = (sel) => document.querySelector(sel);
const logEl = $("#log");
const connectBtn = $("#connect");
const pollBtn = $("#poll");
const autoEl = $("#auto");
const statusEl = $("#status");
const tagEl = $("#tag");
let reader;
let lastUid = "";      // UID shown in the panel, as copied by Copy UID
let presentUid = null; // UID currently on the reader in auto mode, "" = none
let autoTimer = null;
let autoRunning = false;
let busy = false;      // the proxy serves one exchange at a time

// -- Settings, remembered per browser -------------------------------------

const proxyUrlEl = $("#proxy-url");
const flashEl = $("#flash");
const beepEl = $("#beep");

function load(key, fallback) {
  try {
    return localStorage.getItem(`tapwire.${key}`) ?? fallback;
  } catch {
    return fallback;
  }
}

function save(key, value) {
  try {
    localStorage.setItem(`tapwire.${key}`, value);
  } catch {
    // Storage blocked (private mode etc.): settings just won't persist.
  }
}

function validProxyUrl(text) {
  try {
    const url = new URL(text);
    return url.protocol === "http:" || url.protocol === "https:" ? url : null;
  } catch {
    return null;
  }
}

const URL_HINT = "Changes reconnect automatically.";

function proxyUrl() {
  return validProxyUrl(proxyUrlEl.value.trim())?.href ?? PROXY_URL;
}

function showProxyHost() {
  $("#firmware").textContent = `proxy ${new URL(proxyUrl()).host}`;
}

proxyUrlEl.value = load("proxyUrl", PROXY_URL);
proxyUrlEl.placeholder = PROXY_URL;
// "feedback" is the older combined flash+beep setting; use it as the default.
const legacyFeedback = load("feedback", "on");
flashEl.checked = load("flash", legacyFeedback) === "on";
beepEl.checked = load("beep", legacyFeedback) === "on";
autoEl.checked = load("auto", "on") === "on";

let urlTimer = null;

proxyUrlEl.oninput = () => {
  const text = proxyUrlEl.value.trim();
  const ok = text === "" || validProxyUrl(text);
  proxyUrlEl.setAttribute("aria-invalid", String(!ok));
  const hint = $("#proxy-url-hint");
  hint.textContent = ok ? URL_HINT : "Enter an http:// or https:// URL.";
  hint.classList.toggle("err", !ok);
  clearTimeout(urlTimer);
  if (!ok) return;
  save("proxyUrl", text || PROXY_URL);
  // Reconnect once typing settles.
  urlTimer = setTimeout(() => {
    waitingLogged = false;
    connect();
  }, 800);
};

flashEl.onchange = () => save("flash", flashEl.checked ? "on" : "off");
beepEl.onchange = () => save("beep", beepEl.checked ? "on" : "off");

const hex = (bytes) => [...bytes].map((b) => b.toString(16).padStart(2, "0")).join(" ");
// Display and clipboard form of a UID: 04:0A:40:72:8C:58:85.
const uidText = (bytes) => [...bytes].map((b) => b.toString(16).padStart(2, "0").toUpperCase()).join(":");
const now = () => new Date().toLocaleTimeString();

// One activity entry: time, marker, "Label: detail".
//
// `kind` sets the color and is the only thing that does:
//   ok    - things working (connected, tag detected): green
//   err   - failures (connection lost, LED or clipboard errors): red
//   muted - routine noise (waiting, no tag, removed, copied): grey
// The marker is the tag's identicon when `uid` is given, otherwise a dot in
// the kind's color; the label takes that color and the detail stays plain.
function log(kind, label, detail = "", uid = null) {
  const li = document.createElement("li");
  li.className = kind;

  const time = document.createElement("time");
  time.textContent = now();

  const marker = document.createElement("span");
  marker.className = "marker";
  if (uid) marker.innerHTML = identiconSvg(uid); // generated markup, no input text

  const msg = document.createElement("span");
  msg.className = "msg";
  const strong = document.createElement("b");
  strong.textContent = detail ? `${label}:` : label;
  msg.append(strong);
  if (detail) msg.append(` ${detail}`);

  li.append(time, marker, msg);
  logEl.append(li);
  logEl.scrollTop = logEl.scrollHeight;
}

function setStatus(state, text) {
  statusEl.dataset.state = state;
  $("#status-text").textContent = text;
}

function idleStatus() {
  // The Auto-read switch already shows the mode; the status only says
  // whether the reader is reachable.
  setStatus("connected", "Connected");
}

function showTag(uid) {
  lastUid = uidText(uid);
  tagEl.dataset.state = "present";
  $("#tag-icon").innerHTML = identiconSvg(uid, 64); // generated markup, no input text
  // <wbr> after each colon so long UIDs wrap between bytes, not inside one.
  const uidEl = $("#uid");
  uidEl.replaceChildren();
  lastUid.split(":").forEach((byte, i) => {
    if (i) uidEl.append(":", document.createElement("wbr"));
    uidEl.append(byte);
  });
  $("#uid-hint").textContent = `${uid.length}-byte UID · read ${now()}`;
}

function showRemoved() {
  tagEl.dataset.state = "gone";
  $("#uid-hint").textContent = `Removed ${now()}`;
}

// Before the first connection, point at the help instead of asking for a
// tag the page cannot read yet. Only touches the empty panel.
function showWaiting(waiting) {
  if (tagEl.dataset.state !== "empty" || lastUid) return;
  $("#uid").textContent = waiting ? "Waiting for tapwire-proxy…" : "Place a tag on the reader.";
  $("#uid-hint").textContent = waiting ? "Open Help to see how to start it." : "";
}

function showNoTag() {
  lastUid = "";
  tagEl.dataset.state = "empty";
  $("#tag-icon").replaceChildren();
  $("#uid").textContent = "No tag in the field";
  $("#uid-hint").textContent = "Place a tag on the reader and try again.";
}

// One InListPassiveTarget round trip; releases the tag again if found.
async function readTag() {
  busy = true;
  try {
    const uid = await reader.poll();
    if (uid) await reader.release();
    return uid;
  } finally {
    busy = false;
  }
}

// Green flash and/or beep on the reader, per Settings. Cosmetic, so failures
// only get logged.
async function signalTag() {
  if (!flashEl.checked && !beepEl.checked) return;
  busy = true;
  try {
    await reader.signal({ flash: flashEl.checked, beep: beepEl.checked });
  } catch (err) {
    log("err", "LED/buzzer failed", err.message ?? String(err));
  } finally {
    busy = false;
  }
}

// -- Connection: connect on load, retry quietly until the proxy answers ----

let wasm;                // loaded once, reused across reconnects
let connecting = false;
let retryTimer = null;
let waitingLogged = false; // log "waiting for proxy" once per outage

function scheduleRetry(delay = RETRY_MS) {
  clearTimeout(retryTimer);
  retryTimer = !reader && !document.hidden ? setTimeout(connect, delay) : null;
}

function updateControls() {
  connectBtn.textContent = reader ? "Reconnect" : "Connect";
  pollBtn.disabled = !reader || autoEl.checked;
  pollBtn.title = !reader ? "Not connected" : autoEl.checked ? "Turn off Auto-read to read on demand" : "";
  pollBtn.classList.toggle("primary", !!reader && !autoEl.checked);
  connectBtn.classList.toggle("primary", !reader);
}

async function connect() {
  clearTimeout(retryTimer);
  retryTimer = null;
  if (connecting) return;
  connecting = true;
  stopAuto();
  reader = undefined;
  updateControls();
  showProxyHost();
  setStatus("busy", "Connecting…");
  try {
    wasm ??= await loadWasm("./tapwire.wasm");
    const candidate = await Tapwire.connect(wasm, proxyUrl());
    // The WASM engine runs one operation at a time; let an in-flight read finish.
    while (busy) await new Promise((r) => setTimeout(r, 20));
    busy = true;
    try {
      await candidate.setup();
      const fw = hex(await candidate.firmwareVersion());
      reader = candidate;
      $("#firmware").textContent = `PN532 ${fw}`;
      log("ok", "Connected", `${new URL(proxyUrl()).host} · PN532 ${fw}`);
    } finally {
      busy = false;
    }
    waitingLogged = false;
    showWaiting(false);
    idleStatus();
    // Keep presentUid: the same tag still on the reader after a reconnect
    // is not a new detection (no repeat log line or beep).
    scheduleAuto(0);
  } catch (err) {
    setStatus("idle", "Waiting for proxy…");
    showWaiting(true);
    if (!waitingLogged) {
      // Normal while the proxy is starting, so not styled as an error.
      log("muted", "Waiting for proxy", `${new URL(proxyUrl()).host} (${err.message ?? err})`);
      waitingLogged = true;
    }
    scheduleRetry();
  } finally {
    connecting = false;
    updateControls();
  }
}

// A failed exchange usually means the proxy or reader went away: drop the
// session and fall back to the retry loop.
function connectionLost(err) {
  stopAuto();
  reader = undefined;
  log("err", "Connection lost", err.message ?? String(err));
  waitingLogged = true;
  setStatus("error", "Connection lost, retrying…");
  updateControls();
  scheduleRetry();
}

// -- Auto-read --------------------------------------------------------------

function stopAuto() {
  clearTimeout(autoTimer);
  autoTimer = null;
}

function startAuto() {
  presentUid = null; // report whatever is on the reader right now
  scheduleAuto(0);
}

function scheduleAuto(delay = AUTO_INTERVAL_MS) {
  clearTimeout(autoTimer);
  autoTimer = reader && autoEl.checked && !document.hidden ? setTimeout(autoTick, delay) : null;
}

async function autoTick() {
  autoTimer = null;
  if (!reader || !autoEl.checked || document.hidden || autoRunning) return;
  if (busy) return scheduleAuto();
  autoRunning = true;
  const session = reader;
  try {
    const uid = await readTag();
    // Switched off, or reconnected, while the read was in flight.
    if (!autoEl.checked || reader !== session) return;
    const key = uid ? hex(uid) : "";
    if (key !== presentUid) {
      if (uid) {
        showTag(uid);
        log("ok", "Tag detected", uidText(uid), uid);
        await signalTag();
      } else if (presentUid) {
        showRemoved();
        const gone = presentUid.split(" ").map((h) => parseInt(h, 16));
        log("muted", "Tag removed", uidText(gone), gone);
      }
      presentUid = key;
    }
    scheduleAuto();
  } catch (err) {
    if (reader === session) connectionLost(err);
  } finally {
    autoRunning = false;
  }
}

connectBtn.onclick = () => connect();

pollBtn.onclick = async () => {
  if (busy || !reader) return;
  pollBtn.disabled = true;
  setStatus("busy", "Reading…");
  const session = reader;
  try {
    const uid = await readTag();
    if (uid) showTag(uid); else showNoTag();
    if (uid) log("ok", "Tag detected", uidText(uid), uid); else log("muted", "No tag");
    if (uid) await signalTag();
    idleStatus();
  } catch (err) {
    if (reader === session) connectionLost(err);
  } finally {
    updateControls();
  }
};

autoEl.onchange = () => {
  save("auto", autoEl.checked ? "on" : "off");
  updateControls();
  if (!reader) return;
  idleStatus();
  if (autoEl.checked) startAuto(); else stopAuto();
};

// Don't keep the reader (or the retry loop) busy for a hidden tab.
document.addEventListener("visibilitychange", () => {
  if (document.hidden) {
    stopAuto();
    clearTimeout(retryTimer);
    retryTimer = null;
  } else if (reader) {
    scheduleAuto(0);
  } else {
    scheduleRetry(0);
  }
});

$("#copy").onclick = async () => {
  if (!lastUid) return;
  try {
    await navigator.clipboard.writeText(lastUid);
    log("muted", "Copied", lastUid);
  } catch {
    log("err", "Copy failed", "clipboard not available");
  }
};

$("#clear").onclick = () => logEl.replaceChildren();

$("#proxy-url-hint").textContent = URL_HINT;
updateControls();
connect();
