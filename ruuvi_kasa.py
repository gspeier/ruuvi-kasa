#!/usr/bin/env python3
"""
ruuvi_kasa.py - switch a remote Kasa plug from a remote RuuviTag via cloud APIs,
with monitoring, alerting and a small status/override page.

  RuuviTag --BLE--> Ruuvi Gateway --> Ruuvi Cloud --HTTPS--> this script (Pi)
                                                                 |
  Kasa HS100 <------------ TP-Link Kasa cloud <------HTTPS-------+

  Monitoring:
    - Healthchecks.io heartbeat  -> alerts you if the Pi/script/internet dies
    - ntfy push alerts           -> temp out of range, stale data, Kasa errors,
                                    switch didn't take, plus "resolved" notices
    - Status page on 127.0.0.1   -> expose via Cloudflare Tunnel + Access

All configuration lives in a .env file next to this script (copy .env.example).
Real environment variables, if set, take precedence. Use --env PATH for another file.

Usage:
  python3 ruuvi_kasa.py              # run forever
  python3 ruuvi_kasa.py --check      # print temp + plug state once, change nothing
  python3 ruuvi_kasa.py --test-alert # send a test push notification and heartbeat
  python3 ruuvi_kasa.py --show-config # list every setting in effect (secrets masked)
  python3 ruuvi_kasa.py --env /path/to/other.env
"""

import asyncio
import collections
import json
import logging
import os
import sys
import time
from datetime import datetime

import ipaddress
import socket

import aiohttp
import jwt
import requests
from aiohttp import web
from jwt.algorithms import RSAAlgorithm
from ruuvitag_sensor.data_formats import DataFormats
from ruuvitag_sensor.decoder import get_decoder
from tplinkcloud import TPLinkDeviceManager

# ======================================================================= config
def load_dotenv(path):
    """Minimal .env reader: KEY=VALUE lines, # comments, optional quotes. No dependency."""
    if not os.path.exists(path):
        sys.exit(f"Config file not found: {path}  (copy .env.example to .env and fill it in)")
    values = {}
    with open(path) as f:
        for n, line in enumerate(f, 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[7:]
            if "=" not in line:
                sys.exit(f"{path} line {n}: expected KEY=VALUE")
            key, val = (x.strip() for x in line.split("=", 1))
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "'\"":
                val = val[1:-1]
            else:
                val = val.split(" #", 1)[0].strip()  # allow trailing comments on unquoted values
            values[key] = val  # later lines win within the file
    for key, val in values.items():
        os.environ.setdefault(key, val)  # real environment variables still win


_ENV_PATH = (sys.argv[sys.argv.index("--env") + 1] if "--env" in sys.argv
             else os.path.join(os.path.dirname(os.path.abspath(__file__)), ".env"))
load_dotenv(_ENV_PATH)


_DEFAULTS = {}  # setting -> built-in default, recorded as settings load (for --show-config)


def env(name, default=None, cast=str):
    _DEFAULTS[name] = default
    val = os.environ.get(name, default)
    if val is None:
        sys.exit(f"Missing required setting: {name}")
    if val == "" and cast is not str:
        return None  # optional numeric setting left blank
    return cast(val)


RUUVI_TOKEN     = env("RUUVI_TOKEN")
RUUVI_MAC       = env("RUUVI_MAC").upper()
KASA_USER       = env("KASA_USER")
KASA_PASS       = env("KASA_PASS")
KASA_PLUG_NAME  = env("KASA_PLUG_NAME")

MODE            = env("MODE", "heat").lower()
ON_AT_F         = env("ON_AT_F", "33", float)
OFF_AT_F        = env("OFF_AT_F", "50", float)
POLL_SECONDS    = env("POLL_SECONDS", "120", int)
STALE_MINUTES   = env("STALE_MINUTES", "15", int)
FAILSAFE        = env("FAILSAFE", "on").lower()
MIN_SWITCH_SEC  = env("MIN_SWITCH_SECONDS", "300", int)
VERIFY_SECONDS  = env("VERIFY_SECONDS", "10", int)    # wait before confirming a switch

# Monitoring (all optional - leave blank to disable)
HC_URL          = env("HEALTHCHECK_URL", "")          # https://hc-ping.com/<uuid>
NTFY_URL        = env("NTFY_URL", "")                 # https://ntfy.sh/<secret-topic>
NTFY_TOKEN      = env("NTFY_TOKEN", "")               # only if your ntfy topic needs auth
ALERT_LOW_F     = env("ALERT_LOW_F", "31", float)     # push alert below this (blank = off)
ALERT_HIGH_F    = env("ALERT_HIGH_F", "60", float)    # push alert above this (blank = off)
ALERT_CLEAR_F   = env("ALERT_CLEAR_MARGIN_F", "1", float)  # must recover this far before "Resolved"
BATTERY_LOW_MV  = env("BATTERY_LOW_MV", "2500", int)  # RuuviTag low-battery alert
KASA_FAIL_LOOPS = env("KASA_FAIL_LOOPS", "3", int)    # consecutive failures before alerting
REALERT_HOURS   = env("REALERT_HOURS", "6", float)    # repeat an unresolved alert this often

STATUS_PORT     = env("STATUS_PORT", "8088", int)     # 0 disables the status page
STATUS_BIND     = env("STATUS_BIND", "127.0.0.1")
# Extra host names allowed for local (non-Cloudflare) requests, comma-separated (e.g. a Tailscale name)
STATUS_ALLOWED_HOSTS = {h.strip().lower() for h in env("STATUS_ALLOWED_HOSTS", "").split(",") if h.strip()}
# Cloudflare Access (same model as vbhub): requests arriving through the tunnel must carry a valid
# Access token for this application, or they are refused.
CF_TEAM_DOMAIN  = env("CF_TEAM_DOMAIN", "").removeprefix("https://").rstrip("/")
CF_AUD          = env("CF_AUD", "")
CF_ALLOWED_EMAILS = {e.strip().lower() for e in env("CF_ALLOWED_EMAILS", "").split(",") if e.strip()}
STATE_FILE      = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                               env("STATE_FILE", "/var/lib/ruuvi-kasa/state.json"))  # relative = next to script
MAX_OVERRIDE_H  = env("MAX_OVERRIDE_HOURS", "72", float)

RUUVI_URL = "https://network.ruuvi.com/get"
log = logging.getLogger("ruuvi_kasa")


# ======================================================================= Ruuvi
def decode_ruuvi(hexdata: str):
    """Ruuvi Cloud returns the raw BLE advertisement as hex. Decode to a dict."""
    raw = hexdata.upper()
    # ruuvitag_sensor expects a leading overall-length byte; gateway data has none.
    fmt, payload = DataFormats.convert_data(f"{len(raw) // 2:02X}{raw}")
    if fmt is None:
        fmt, payload = DataFormats.convert_data(raw)
    if fmt is None:
        raise ValueError(f"Unrecognized Ruuvi payload: {hexdata}")
    return get_decoder(fmt).decode_data(payload)


def read_sensor():
    """Return dict(temp_f, humidity, battery_mv, age_s) for the latest cloud reading."""
    r = requests.get(
        RUUVI_URL,
        params={"sensor": RUUVI_MAC, "limit": 1, "mode": "mixed"},
        headers={"Authorization": f"Bearer {RUUVI_TOKEN}"},
        timeout=20,
    )
    if r.status_code == 401:
        raise RuntimeError("Ruuvi Cloud rejected the token (401) - generate a new RUUVI_TOKEN")
    r.raise_for_status()
    body = r.json()
    if body.get("result") != "success":
        raise RuntimeError(f"Ruuvi Cloud error: {body}")
    data = body["data"]
    meas = data.get("measurements") or []
    if not meas:
        raise RuntimeError("Ruuvi Cloud returned no measurements for this sensor")
    latest = max(meas, key=lambda m: m["timestamp"])
    d = decode_ruuvi(latest["data"])
    if d.get("temperature") is None:
        raise RuntimeError("Reading has no temperature value")
    temp_c = d["temperature"] + float(data.get("offsetTemperature") or 0)
    temp_f = temp_c * 9 / 5 + 32
    if not -60 <= temp_f <= 200:
        raise RuntimeError(f"Implausible temperature {temp_f:.1f}F - ignoring")
    return {
        "temp_f": round(temp_f, 1),
        "humidity": d.get("humidity"),
        "battery_mv": d.get("battery"),
        "age_s": max(0, time.time() - latest["timestamp"]),
        "timestamp": latest["timestamp"],
    }


# ======================================================================= Kasa
def _terminal_id():
    """A stable device ID for TP-Link logins.

    The TP-Link library otherwise invents a random device ID per login, so every login looks
    like a brand-new phone and TP-Link emails a "new login" alert. Derived from this machine's
    ID and the account, so it never changes and needs no file.
    """
    import uuid
    try:
        with open("/etc/machine-id") as f:
            machine = f.read().strip()
    except OSError:
        machine = os.uname().nodename
    return str(uuid.uuid5(uuid.NAMESPACE_DNS, f"ruuvi-kasa.{machine}.{KASA_USER.lower()}"))


class Plug:
    """Finds the plug in TP-Link's Kasa *or* Tapo cloud.

    TP-Link has been moving Kasa devices to the Tapo cloud, and some accounts can no longer
    log in to the old Kasa cloud at all, so both are tried; the cloud that worked last time
    is tried first. Logins are reused: a fresh login happens only when there is no session
    yet or TP-Link rejects the current one, always with the same stable device ID.
    """

    def __init__(self):
        self.device = None
        self.cloud = None          # "kasa" or "tapo" once found
        self.online = None         # TP-Link's own online flag for the plug
        self.term_id = _terminal_id()
        self._mgr = None
        self._sessions = {}        # cloud -> (token, refresh_token)
        self.logins = 0            # count of real logins (for logs/tests)

    def _manager(self):
        if self._mgr is None:
            # No credentials here: we log in per cloud ourselves, with the stable device ID.
            self._mgr = TPLinkDeviceManager(include_tapo=True, term_id=self.term_id)
        return self._mgr

    def _login(self, cloud, api):
        self.logins += 1
        log.info("Logging in to TP-Link %s cloud (device id %s...)", cloud, self.term_id[:8])
        res = api.login(KASA_USER, KASA_PASS) or {}
        token = res.get("token")
        if not token:
            raise RuntimeError("login returned no token")
        self._sessions[cloud] = (token, res.get("refreshToken"))

    async def _devices(self, cloud, api):
        """Device list for one cloud, reusing the session; one fresh login if it looks rejected."""
        mgr = self._manager()
        if cloud in self._sessions:
            token, refresh = self._sessions[cloud]
            devices = await mgr._get_cloud_devices(api, token, refresh, cloud)
            if devices:
                return devices
            # The library returns [] for any error, including an expired session: log in once.
            self._sessions.pop(cloud, None)
        self._login(cloud, api)
        token, refresh = self._sessions[cloud]
        return await mgr._get_cloud_devices(api, token, refresh, cloud)

    async def _connect(self):
        mgr = self._manager()
        apis = {"kasa": mgr._kasa_api, "tapo": mgr._tapo_api}
        # Last good cloud first; otherwise Tapo, where TP-Link is moving Kasa devices.
        order = sorted(apis, key=lambda c: (c != self.cloud, c != "tapo"))
        names, errors = [], []
        for cloud in order:
            try:
                devices = await self._devices(cloud, apis[cloud])
            except Exception as e:
                self._sessions.pop(cloud, None)
                errors.append(f"{cloud}: {type(e).__name__}: {e}")
                continue
            for d in devices:
                names.append(f"{d.get_alias()} ({cloud})")
                if d.get_alias() == KASA_PLUG_NAME:
                    if self.cloud != cloud:
                        log.info("Found plug '%s' in the %s cloud", KASA_PLUG_NAME, cloud)
                    self.device, self.cloud = d, cloud
                    self.online = d.device_info.status == 1
                    return
        raise RuntimeError(f"Plug '{KASA_PLUG_NAME}' not found. Devices: {names or 'none'}. "
                           f"Cloud errors: {errors or 'none'}")

    async def _call(self, fn):
        last = None
        for attempt in (1, 2):
            try:
                if self.device is None:
                    await self._connect()
                return await fn(self.device)
            except Exception as e:
                last = e
                log.warning("TP-Link cloud call failed (attempt %d): %s", attempt, e)
                self.device = None
        raise RuntimeError(f"TP-Link cloud unreachable: {last}")

    async def is_on(self):
        state = await self._call(lambda d: d.is_on())
        if state is None:
            self.device = None  # look the plug up again next time (refreshes its online status)
            if self.online is False:
                raise RuntimeError(f"TP-Link reports '{KASA_PLUG_NAME}' OFFLINE - check its power "
                                   f"and Wi-Fi at the site")
            raise RuntimeError("Plug state unknown - plug may be offline")
        return state

    async def set(self, on: bool):
        await self._call(lambda d: d.power_on() if on else d.power_off())


# ======================================================================= alerts
class Alerter:
    """Push alerts via ntfy with de-duplication, repeat interval and 'resolved' notices."""

    def __init__(self):
        self.active = {}  # key -> last sent epoch

    def _send(self, title, message, priority="default", tags=""):
        log.warning("ALERT %s: %s", title, message)
        if not NTFY_URL:
            return
        headers = {"Title": title, "Priority": priority}
        if tags:
            headers["Tags"] = tags
        if NTFY_TOKEN:
            headers["Authorization"] = f"Bearer {NTFY_TOKEN}"
        try:
            requests.post(NTFY_URL, data=message.encode(), headers=headers, timeout=15)
        except Exception as e:
            log.error("Could not send push alert: %s", e)

    def raise_(self, key, title, message, priority="high", tags="warning"):
        now = time.time()
        last = self.active.get(key)
        if last is None or now - last >= REALERT_HOURS * 3600:
            self._send(title, message, priority, tags)
            self.active[key] = now

    def clear(self, key, message):
        if key in self.active:
            del self.active[key]
            self._send("Resolved", message, "default", "white_check_mark")

    def info(self, title, message):
        self._send(title, message, "low", "information_source")


def heartbeat(ok: bool, message: str = ""):
    """Healthchecks.io: success ping, or /fail with a reason. Missed pings = Pi down."""
    if not HC_URL:
        return
    try:
        url = HC_URL if ok else HC_URL.rstrip("/") + "/fail"
        requests.post(url, data=message.encode()[:10000], timeout=10)
    except Exception as e:
        log.error("Heartbeat failed: %s", e)


# ======================================================================= state
class State:
    """Shared state for the control loop and status page; override persists to disk."""

    def __init__(self):
        self.started = time.time()
        self.reading = None
        self.plug_on = None
        self.last_ok = None
        self.last_switch = 0.0
        self.last_error = None
        self.override = {"mode": "auto", "until": None}
        self.events = collections.deque(maxlen=50)
        self.history = collections.deque(maxlen=max(1, 86400 // POLL_SECONDS))  # 24 h of readings
        self._load()

    def _load(self):
        try:
            with open(STATE_FILE) as f:
                saved = json.load(f)
            ov = saved.get("override") or {}
            if ov.get("mode") in ("on", "off") and (ov.get("until") or 0) > time.time():
                self.override = ov
        except FileNotFoundError:
            pass
        except Exception as e:
            log.warning("Could not read state file: %s", e)

    def save(self):
        try:
            tmp = STATE_FILE + ".tmp"
            with open(tmp, "w") as f:
                json.dump({"override": self.override}, f)
            os.replace(tmp, STATE_FILE)
        except Exception as e:
            log.warning("Could not write state file: %s", e)

    def event(self, msg):
        self.events.appendleft({"t": time.time(), "msg": msg})
        log.info(msg)

    def active_override(self):
        ov = self.override
        if ov["mode"] in ("on", "off") and ov["until"] and ov["until"] > time.time():
            return ov["mode"]
        if ov["mode"] != "auto":
            self.override = {"mode": "auto", "until": None}
            self.save()
            self.event("Manual override expired - back to automatic")
        return None


# ======================================================================= logic
def desired_state(temp_f, currently_on):
    """Hysteresis: only change state when a threshold is crossed."""
    if MODE == "heat":
        if temp_f <= ON_AT_F:
            return True
        if temp_f >= OFF_AT_F:
            return False
    else:
        if temp_f >= ON_AT_F:
            return True
        if temp_f <= OFF_AT_F:
            return False
    return currently_on


def validate_config():
    problems = []
    if MODE not in ("heat", "cool"):
        problems.append("MODE must be 'heat' or 'cool'")
    if FAILSAFE not in ("off", "on", "hold"):
        problems.append("FAILSAFE must be 'off', 'on' or 'hold'")
    if MODE == "heat" and not ON_AT_F < OFF_AT_F:
        problems.append("In heat mode ON_AT_F must be lower than OFF_AT_F")
    if MODE == "cool" and not ON_AT_F > OFF_AT_F:
        problems.append("In cool mode ON_AT_F must be higher than OFF_AT_F")
    if POLL_SECONDS < 30:
        problems.append("POLL_SECONDS should be at least 30 (cloud rate limits)")
    if ALERT_LOW_F is not None and MODE == "heat" and ALERT_LOW_F >= ON_AT_F:
        problems.append("ALERT_LOW_F should be below ON_AT_F, or it alerts before the heat tape turns on")
    if ALERT_CLEAR_F is None or ALERT_CLEAR_F < 0:
        problems.append("ALERT_CLEAR_MARGIN_F must be 0 or more")
    if STALE_MINUTES * 60 <= POLL_SECONDS:
        problems.append("STALE_MINUTES must be longer than POLL_SECONDS")
    if bool(CF_TEAM_DOMAIN) != bool(CF_AUD):
        problems.append("Set both CF_TEAM_DOMAIN and CF_AUD (or neither)")
    if CF_TEAM_DOMAIN and not CF_TEAM_DOMAIN.endswith(".cloudflareaccess.com"):
        problems.append("CF_TEAM_DOMAIN must look like <team>.cloudflareaccess.com")
    if problems:
        sys.exit("Config errors:\n  - " + "\n  - ".join(problems))


async def control_loop(plug: Plug, st: State, alerts: Alerter, wait=asyncio.sleep):
    kasa_fails = 0
    st.event(f"Started: mode={MODE} on_at={ON_AT_F}F off_at={OFF_AT_F}F "
             f"failsafe={FAILSAFE} poll={POLL_SECONDS}s")
    alerts.info("Ruuvi-Kasa started",
                f"Mode {MODE}: on at {ON_AT_F}F, off at {OFF_AT_F}F. Failsafe: {FAILSAFE}.")

    while True:
        problems = []
        try:
            # ---- sensor
            try:
                rd = read_sensor()
                st.reading = rd
                stale = rd["age_s"] > STALE_MINUTES * 60
                st.history.append((rd["timestamp"], rd["temp_f"]))
            except Exception as e:
                rd, stale = None, True
                problems.append(f"Ruuvi: {e}")

            if stale:
                age = "unknown" if rd is None else f"{rd['age_s'] / 60:.0f} min"
                alerts.raise_("stale", "No fresh temperature",
                              f"Last reading age: {age}. Failsafe '{FAILSAFE}' applied. "
                              f"Check the Ruuvi gateway / site internet.")
                problems.append(f"stale reading ({age})")
            else:
                alerts.clear("stale", f"Temperature data is back: {rd['temp_f']}F")

            # ---- temperature range alerts (independent of control)
            if rd and not stale:
                t = rd["temp_f"]
                if ALERT_LOW_F is not None and t < ALERT_LOW_F:
                    alerts.raise_("low", "Temperature LOW", f"{t}F (alert below {ALERT_LOW_F}F)",
                                  "urgent", "cold_face")
                elif ALERT_LOW_F is not None and t >= ALERT_LOW_F + ALERT_CLEAR_F:
                    alerts.clear("low", f"Temperature back up: {t}F")
                if ALERT_HIGH_F is not None and t > ALERT_HIGH_F:
                    alerts.raise_("high", "Temperature HIGH", f"{t}F (alert above {ALERT_HIGH_F}F)",
                                  "urgent", "hot_face")
                elif ALERT_HIGH_F is not None and t <= ALERT_HIGH_F - ALERT_CLEAR_F:
                    alerts.clear("high", f"Temperature back down: {t}F")
                if BATTERY_LOW_MV and rd.get("battery_mv") and rd["battery_mv"] < BATTERY_LOW_MV:
                    alerts.raise_("battery", "RuuviTag battery low",
                                  f"{rd['battery_mv']} mV - replace the CR2477 soon", "default", "battery")

            # ---- plug
            try:
                on = await plug.is_on()
                st.plug_on = on
                if kasa_fails >= KASA_FAIL_LOOPS:
                    alerts.clear("kasa", "Kasa plug reachable again")
                kasa_fails = 0
            except Exception as e:
                kasa_fails += 1
                problems.append(f"Kasa: {e}")
                if kasa_fails >= KASA_FAIL_LOOPS:
                    alerts.raise_("kasa", "Can't reach Kasa plug",
                                  f"{kasa_fails} checks in a row failed: {e}")
                raise  # can't control without knowing plug state

            # ---- decide
            override = st.active_override()
            if override:
                want, why = override == "on", f"manual override ({override})"
            elif stale:
                want, why = {"off": False, "on": True, "hold": on}[FAILSAFE], f"failsafe ({FAILSAFE})"
            else:
                want, why = desired_state(rd["temp_f"], on), f"{rd['temp_f']}F"

            # ---- act + verify
            if want != on:
                hold_s = MIN_SWITCH_SEC - (time.time() - st.last_switch)
                if hold_s > 0 and not stale and not override:
                    log.info("Would switch %s but holding %ds to protect relay",
                             "ON" if want else "OFF", hold_s)
                else:
                    await plug.set(want)
                    st.last_switch = time.time()
                    await asyncio.sleep(VERIFY_SECONDS)
                    actual = await plug.is_on()
                    st.plug_on = actual
                    if actual != want:
                        alerts.raise_("switch", "Plug didn't switch",
                                      f"Commanded {'ON' if want else 'OFF'} ({why}) but plug reports "
                                      f"{'ON' if actual else 'OFF'}.", "urgent")
                        problems.append("switch not confirmed")
                    else:
                        alerts.clear("switch", "Plug is responding to commands again")
                        st.event(f"Switched {'ON' if want else 'OFF'} - {why}")
            elif rd and not stale:
                log.info("%.1fF (%.0fs old), plug %s", rd["temp_f"], rd["age_s"], "ON" if on else "OFF")

        except Exception as e:
            log.error("Loop error: %s", e)
            if not problems:  # e.g. the switch command itself failed
                problems.append(f"error: {e}")

        # ---- heartbeat
        if problems:
            st.last_error = {"t": time.time(), "msg": "; ".join(problems)}
            heartbeat(False, "; ".join(problems))
        else:
            st.last_ok = time.time()
            heartbeat(True, f"{st.reading['temp_f']}F plug {'ON' if st.plug_on else 'OFF'}")

        await wait(POLL_SECONDS)


# ======================================================================= status page
def status_dict(st: State):
    now = time.time()
    rd = st.reading
    ov = st.active_override()
    return {
        "now": now,
        "uptime_s": round(now - st.started),
        "temp_f": rd["temp_f"] if rd else None,
        "humidity": rd["humidity"] if rd else None,
        "battery_mv": rd["battery_mv"] if rd else None,
        "reading_age_s": round(now - rd["timestamp"]) if rd else None,
        "plug_on": st.plug_on,
        "mode": MODE, "on_at_f": ON_AT_F, "off_at_f": OFF_AT_F, "failsafe": FAILSAFE,
        "override": ov or "auto",
        "override_until": st.override["until"] if ov else None,
        "last_ok": st.last_ok,
        "last_error": st.last_error,
        "healthy": bool(st.last_ok and now - st.last_ok < POLL_SECONDS * 3),
        "events": list(st.events)[:20],
        "history": list(st.history),
    }


PAGE = """<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Ruuvi-Kasa</title>
<style>
body{font-family:-apple-system,system-ui,sans-serif;max-width:560px;margin:0 auto;padding:16px;color:#1d1d1f;background:#f5f5f7}
.card{background:#fff;border-radius:14px;padding:16px;margin-bottom:12px;box-shadow:0 1px 3px #0001}
.big{font-size:56px;font-weight:600;line-height:1}.muted{color:#6e6e73;font-size:14px}
.pill{display:inline-block;padding:4px 10px;border-radius:99px;font-weight:600;font-size:14px}
.ok{background:#e3f6e8;color:#1a7f37}.bad{background:#fde7e7;color:#c62828}.warn{background:#fff4dc;color:#9a6700}
button{font-size:16px;padding:10px 14px;border-radius:10px;border:1px solid #d2d2d7;background:#fff;margin:4px 4px 0 0}
button.sel{background:#1d1d1f;color:#fff}select{font-size:16px;padding:8px;border-radius:8px}
svg{width:100%;height:90px}li{margin:4px 0;font-size:14px}
</style></head><body>
<div class="card"><div class="muted">Temperature</div><div class="big" id="t">--</div>
<div class="muted" id="sub"></div><svg id="spark" viewBox="0 0 300 90" preserveAspectRatio="none"></svg></div>
<div class="card"><span class="pill" id="plug">Plug --</span> <span class="pill" id="health">--</span>
<div class="muted" id="rule" style="margin-top:8px"></div><div class="muted" id="err"></div></div>
<div class="card"><div class="muted">Control</div>
<button data-m="auto">Auto</button><button data-m="on">Force ON</button><button data-m="off">Force OFF</button>
<select id="hrs"><option value="1">1 h</option><option value="4" selected>4 h</option><option value="12">12 h</option><option value="24">24 h</option><option value="72">72 h</option></select>
<div class="muted" id="ov" style="margin-top:8px"></div></div>
<div class="card"><div class="muted">Recent events</div><ul id="ev"></ul></div>
<script>
const fmt=t=>new Date(t*1000).toLocaleString();
const ago=s=>s==null?'?':s<90?Math.round(s)+'s':s<5400?Math.round(s/60)+' min':(s/3600).toFixed(1)+' h';
async function load(){
 const s=await (await fetch('api/status')).json();
 t.textContent=s.temp_f==null?'--':s.temp_f+'°F';
 sub.textContent=(s.humidity!=null?s.humidity.toFixed(0)+'% RH · ':'')+'reading '+ago(s.reading_age_s)+' old'+(s.battery_mv?' · battery '+s.battery_mv+' mV':'');
 plug.textContent='Plug '+(s.plug_on==null?'unknown':s.plug_on?'ON':'OFF');plug.className='pill '+(s.plug_on?'ok':'warn');
 health.textContent=s.healthy?'Healthy':'Problem';health.className='pill '+(s.healthy?'ok':'bad');
 rule.textContent=`${s.mode}: on at ${s.on_at_f}°F, off at ${s.off_at_f}°F · failsafe ${s.failsafe}`;
 err.textContent=s.last_error&&!s.healthy?'Last error: '+s.last_error.msg+' ('+fmt(s.last_error.t)+')':'';
 document.querySelectorAll('button').forEach(b=>b.classList.toggle('sel',b.dataset.m==s.override));
 ov.textContent=s.override=='auto'?'Automatic control':'Override '+s.override.toUpperCase()+' until '+fmt(s.override_until);
 ev.innerHTML=s.events.map(e=>`<li>${fmt(e.t)} — ${e.msg.replace(/</g,'&lt;')}</li>`).join('');
 const h=s.history;if(h.length>1){const v=h.map(x=>x[1]),lo=Math.min(...v,s.on_at_f)-1,hi=Math.max(...v,s.off_at_f)+1,
  X=i=>i/(h.length-1)*300,Y=x=>90-(x-lo)/(hi-lo)*90;
  spark.innerHTML=`<rect x="0" y="${Y(s.off_at_f)}" width="300" height="${Y(s.on_at_f)-Y(s.off_at_f)}" fill="#0071e31a"/>`+
  `<polyline fill="none" stroke="#0071e3" stroke-width="2" points="${v.map((x,i)=>X(i)+','+Y(x)).join(' ')}"/>`;}
}
document.querySelectorAll('button').forEach(b=>b.onclick=async()=>{
 await fetch('api/override',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({mode:b.dataset.m,hours:+hrs.value})});load();});
load();setInterval(load,30000);
</script></body></html>"""


class AccessDenied(Exception):
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status, self.message = status, message


class CloudflareAccess:
    """Verifies Cloudflare Access tokens (Cf-Access-Jwt-Assertion), as vbhub does: signed by the
    team's published keys, issued by the team, for this application's AUD tag, not expired."""

    def __init__(self, team_domain: str, aud: str):
        self.team, self.aud = team_domain, aud
        self._keys = {}
        self._fetched = 0.0
        self.min_refetch = 60.0  # unknown key IDs can't force more than one download a minute

    async def _fetch_keys(self):
        async with aiohttp.ClientSession() as http:
            async with http.get(f"https://{self.team}/cdn-cgi/access/certs",
                                timeout=aiohttp.ClientTimeout(total=10)) as r:
                r.raise_for_status()
                data = await r.json()
        self._keys = {k["kid"]: RSAAlgorithm.from_jwk(json.dumps(k)) for k in data.get("keys", [])}
        self._fetched = time.time()

    async def verify(self, token: str) -> dict:
        try:
            kid = jwt.get_unverified_header(token).get("kid")
        except jwt.PyJWTError:
            raise AccessDenied(401, "malformed Cloudflare token") from None
        stale = time.time() - self._fetched > 3600
        unknown = kid not in self._keys and time.time() - self._fetched > self.min_refetch
        if not self._keys or stale or unknown:
            try:
                await self._fetch_keys()   # keys rotate: refresh hourly, or (throttled) on an unknown key
            except Exception as e:
                if not self._keys:
                    raise AccessDenied(503, f"can't fetch Cloudflare's signing keys: {e}") from None
        key = self._keys.get(kid)
        if key is None:
            raise AccessDenied(401, "Cloudflare token signed with an unknown key")
        try:
            return jwt.decode(token, key=key, algorithms=["RS256"], audience=self.aud,
                              issuer=f"https://{self.team}", leeway=30)
        except jwt.PyJWTError as e:
            raise AccessDenied(401, f"Cloudflare token rejected: {e}") from None


def host_allowed(host_header: str) -> bool:
    """Defends against DNS rebinding: local requests must name the Pi by IP, localhost,
    its hostname (or .local), or a host listed in STATUS_ALLOWED_HOSTS."""
    host = host_header.strip().lower()
    if host.startswith("["):                       # [IPv6]:port
        host = host[1:host.find("]")] if "]" in host else host
    elif host.count(":") == 1:
        host = host.split(":")[0]
    if not host:
        return False
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        pass
    me = socket.gethostname().lower()
    return host in {"localhost", me, f"{me}.local"} | STATUS_ALLOWED_HOSTS


def make_access_guard(cf):
    @web.middleware
    async def guard(request, handler):
        h = request.headers
        token = h.get("Cf-Access-Jwt-Assertion")
        try:
            if token or h.get("Cf-Ray") or h.get("Cf-Connecting-Ip"):   # arrived through Cloudflare
                if cf is None:
                    raise AccessDenied(503, "not set up for Cloudflare Access yet (CF_TEAM_DOMAIN, CF_AUD in .env)")
                if not token:
                    raise AccessDenied(401, "sign in through Cloudflare Access")
                claims = await cf.verify(token)
                email = str(claims.get("email") or "").lower()
                if not email:
                    raise AccessDenied(403, "service tokens aren't accepted here")
                if CF_ALLOWED_EMAILS and email not in CF_ALLOWED_EMAILS:
                    raise AccessDenied(403, f"{email} isn't in CF_ALLOWED_EMAILS")
                request["who"] = email
            else:
                if not host_allowed(h.get("Host", "")):
                    raise AccessDenied(403, "unrecognized host name; add it to STATUS_ALLOWED_HOSTS if it's yours")
                request["who"] = "local"
        except AccessDenied as e:
            log.warning("Status page refused %s %s: %s", request.method, request.path, e.message)
            return web.json_response({"error": e.message}, status=e.status)
        return await handler(request)
    return guard


def make_app(st: State, wake: asyncio.Event):
    async def index(_):
        return web.Response(text=PAGE, content_type="text/html")

    async def status(_):
        return web.json_response(status_dict(st))

    async def health(_):
        s = status_dict(st)
        return web.json_response({"healthy": s["healthy"]}, status=200 if s["healthy"] else 503)

    async def override(req):
        try:
            body = await req.json()
            mode = body.get("mode")
            hours = float(body.get("hours", 4))
        except Exception:
            return web.json_response({"error": "bad request"}, status=400)
        if mode not in ("auto", "on", "off") or not 0 < hours <= MAX_OVERRIDE_H:
            return web.json_response({"error": f"mode auto|on|off, hours 0-{MAX_OVERRIDE_H}"}, status=400)
        who = req.get("who", "local")   # verified email when via Cloudflare
        if mode == "auto":
            st.override = {"mode": "auto", "until": None}
            st.event(f"Override cleared by {who}")
        else:
            st.override = {"mode": mode, "until": time.time() + hours * 3600}
            st.event(f"Override {mode.upper()} for {hours:g}h by {who}")
        st.save()
        wake.set()  # act now instead of waiting for the next poll
        return web.json_response({"ok": True, "override": st.override})

    cf = CloudflareAccess(CF_TEAM_DOMAIN, CF_AUD) if CF_TEAM_DOMAIN and CF_AUD else None
    app = web.Application(middlewares=[make_access_guard(cf)])
    app.add_routes([web.get("/", index), web.get("/api/status", status),
                    web.get("/healthz", health), web.post("/api/override", override)])
    return app


# ======================================================================= main
SECRET_KEYS = {"RUUVI_TOKEN", "KASA_PASS", "NTFY_TOKEN", "HEALTHCHECK_URL", "NTFY_URL"}


def show_config():
    """Print every setting in effect, and where it came from. Secrets are masked."""
    example = os.path.join(os.path.dirname(os.path.abspath(__file__)), ".env.example")
    keys, example_vals = [], {}
    with open(example) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = (x.strip() for x in line.split("=", 1))
                keys.append(k)
                example_vals[k] = v.strip("'\"")
    in_file = set()
    with open(_ENV_PATH) as f:
        for line in f:
            line = line.strip()
            if line.startswith("export "):
                line = line[7:]
            if line and not line.startswith("#") and "=" in line:
                in_file.add(line.split("=", 1)[0].strip())
    print(f"Settings in effect (from {_ENV_PATH}):\n")
    missing = []
    for k in keys:
        if k in os.environ:
            v = os.environ[k]
        else:  # not set: what the code actually uses (backup.sh settings: the template default)
            v = _DEFAULTS.get(k, example_vals.get(k))
        src = ".env" if k in in_file else "built-in default"
        if k not in in_file:
            missing.append(k)
        if v is None or v == "":
            shown = "(blank)"
        elif k in SECRET_KEYS:
            shown = v[:4] + "..." if len(v) > 8 else "***"
        else:
            shown = v
        print(f"  {k:22} {shown:40} {src}")
    if missing:
        print(f"\n{len(missing)} setting(s) not in .env yet (using the defaults shown). "
              f"'sudo bash install.sh' writes them into .env so you can see and edit them.")


async def check_once():
    plug = Plug()
    rd = read_sensor()
    print(f"Ruuvi {RUUVI_MAC}: {rd['temp_f']}°F, {rd['humidity']}% RH, battery {rd['battery_mv']} mV "
          f"(reading is {rd['age_s'] / 60:.1f} min old)")
    try:
        on = await plug.is_on()
    except Exception as e:
        print(f"Plug '{KASA_PLUG_NAME}': ERROR - {e}")
        return
    print(f"Plug '{KASA_PLUG_NAME}': {'ON' if on else 'OFF'} (via {plug.cloud} cloud, "
          f"TP-Link status {'online' if plug.online else 'OFFLINE'})")
    print(f"Rule ({MODE}): on at {ON_AT_F}°F, off at {OFF_AT_F}°F -> would be "
          f"{'ON' if desired_state(rd['temp_f'], on) else 'OFF'}")


async def serve():
    st, alerts, plug = State(), Alerter(), Plug()
    wake = asyncio.Event()
    if STATUS_PORT:
        runner = web.AppRunner(make_app(st, wake), access_log=None)
        await runner.setup()
        await web.TCPSite(runner, STATUS_BIND, STATUS_PORT).start()
        log.info("Status page on http://%s:%d", STATUS_BIND, STATUS_PORT)

    async def poll_wait(sec):
        """Sleep until the next poll, or wake early when an override is set."""
        try:
            await asyncio.wait_for(wake.wait(), timeout=sec)
        except asyncio.TimeoutError:
            pass
        wake.clear()

    await control_loop(plug, st, alerts, wait=poll_wait)


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    if "--show-config" in sys.argv:
        show_config()
        validate_config()
        print("\nConfig is valid.")
        return
    validate_config()
    if "--check" in sys.argv:
        asyncio.run(check_once())
    elif "--test-alert" in sys.argv:
        Alerter().info("Ruuvi-Kasa test", f"Test alert from {os.uname().nodename} at {datetime.now():%H:%M}")
        heartbeat(True, "test")
        print("Sent test alert" + ("" if NTFY_URL else " (NTFY_URL not set - logged only)") +
              (" and heartbeat" if HC_URL else " (HEALTHCHECK_URL not set)"))
    else:
        asyncio.run(serve())


if __name__ == "__main__":
    main()
