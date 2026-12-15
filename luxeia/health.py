#!/usr/bin/env python3
"""How this home is, for Luxeia's update server (the add-on's health report).

Every 30 minutes run.sh runs this. It reads, and only reads:
  - the Supervisor's own info (versions and updates, disk, backups, add-ons,
    and what it calls unhealthy), allowed by hassio_api with the default
    role, which can only read info;
  - Home Assistant's API (homeassistant_api): the integrations, and one
    template that counts offline devices by integration, low batteries,
    the Zigbee2MQTT bridge, remote access and the backup sensors.
  - Home Assistant's log (system_log/list, over its websocket): only
    Luxeia's own lines (loggers luxeia.*), which the opener and the display
    and tablet apps write when someone can't open Luxeia Home. Sent as which
    device, the step and a code, and how often: never the text. After the
    December 2026 Home Assistant update every display said "no_addon" there
    and nobody knew until a client rang.
Then it sends that to the update server (/v1/health), which decides what's a
problem (server/src/health.js), so the rules can change without an add-on
update. Report only: nothing here changes anything in the home. No names of
devices, rooms or people are sent, only counts by integration.

  health.py <update.conf> <add-on version>

The home key is read from update.conf and the Supervisor's token from
SUPERVISOR_TOKEN, never the command line. Prints the seconds until the next
report (the server's `every`, 600 to 21600; 1800 otherwise). A report that
can't be sent says why on stderr (the add-on's log) and is tried again
later; the first one sent after the add-on starts says so too (run.sh
removes health-sent, beside update.conf, at start).

It sends with its own name (User-Agent): Cloudflare's browser check turns
away Python's own ("Python-urllib", error 1010), so 1.6.0's reports never
arrived.
LUXEIA_SUPERVISOR replaces http://supervisor, for tests.
"""
import base64
import json
import os
import re
import socket
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

EVERY = 1800
AGENT = "LuxeiaHome-addon"
SUPERVISOR = os.environ.get("LUXEIA_SUPERVISOR", "http://supervisor")
TOKEN = os.environ.get("SUPERVISOR_TOKEN", "")

# Rendered by Home Assistant. A device counts as offline only when none of
# its entities has a value (one unavailable sensor on a working plug
# doesn't); "unknown" says nothing either way. Its integration is the first
# of its identifiers.
TEMPLATE = r"""
{%- set ns = namespace(off=[], seen=[]) -%}
{%- for s in states if s.state == 'unavailable' -%}
  {%- set d = device_id(s.entity_id) -%}
  {%- if d and d not in ns.seen -%}
    {%- set ns.seen = ns.seen + [d] -%}
    {%- set alive = device_entities(d) | map('states') | reject('in', ['unavailable', 'unknown']) | list -%}
    {%- if alive | count == 0 -%}
      {%- set ids = device_attr(d, 'identifiers') | list -%}
      {%- set ns.off = ns.off + [(ids | first)[0] if ids else 'other'] -%}
    {%- endif -%}
  {%- endif -%}
{%- endfor -%}
{%- set batteries = states.sensor | selectattr('attributes.device_class', 'defined') | selectattr('attributes.device_class', 'eq', 'battery')
    | map(attribute='state') | select('is_number') | map('float') | select('lt', 15) | list -%}
{%- set z2m = states.binary_sensor | selectattr('entity_id', 'search', 'zigbee2mqtt_bridge_connection_state') | map(attribute='state') | list -%}
{{ {
  'offline': ns.off,
  'batteriesLow': batteries | count,
  'zigbee': z2m | first | default(none),
  'remote': states('binary_sensor.remote_ui') if states('binary_sensor.remote_ui') in ['on', 'off'] else none,
  'backupOk': states('sensor.backup_last_successful_automatic_backup'),
  'backupTried': states('sensor.backup_last_attempted_automatic_backup'),
} | tojson }}
"""

PROBLEM_STATES = {"setup_error", "setup_retry", "migration_error", "failed_unload"}


def call(path, data=None, timeout=20):
    """The Supervisor's (or, under /core/api, Home Assistant's) answer, or None"""
    req = urllib.request.Request(SUPERVISOR + path, data=None if data is None else json.dumps(data).encode(),
                                 headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json", "User-Agent": AGENT})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as res:
            body = res.read(2_000_000).decode("utf-8", "replace")
    except Exception:
        return None
    if path.startswith("/core/api/template"):
        return body
    try:
        out = json.loads(body)
    except ValueError:
        return None
    # The Supervisor wraps its answers: {"result": "ok", "data": {...}}
    if isinstance(out, dict) and "result" in out and "data" in out:
        return out["data"] if out["result"] == "ok" else None
    return out


class WS:
    """Just enough of a websocket client for Home Assistant's API through the
    Supervisor (http://supervisor/core/websocket), with the standard library
    only: text frames, masked as a client's must be."""

    def __init__(self, url, timeout=20):
        u = urllib.parse.urlsplit(url)
        self.sock = socket.create_connection((u.hostname, u.port or 80), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nAuthorization: Bearer %s\r\n"
                           "User-Agent: %s\r\n\r\n" % (u.path or "/", u.netloc, key, TOKEN, AGENT)).encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk or len(head) > 65536:
                raise OSError("no websocket answer")
            head += chunk
        head, self.buf = head.split(b"\r\n\r\n", 1)
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise OSError("websocket refused: " + head.split(b"\r\n", 1)[0].decode("latin-1"))

    def _read(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise OSError("websocket closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def send(self, msg):
        data = json.dumps(msg).encode()
        n = len(data)
        head = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n) if n < 65536
                                else bytes([0x80 | 127]) + struct.pack(">Q", n))
        mask = os.urandom(4)
        self.sock.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def recv(self, limit=4_000_000):
        data = b""
        while True:
            b0, b1 = self._read(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", self._read(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", self._read(8))[0]
            if len(data) + n > limit:
                raise OSError("websocket message too big")
            mask = self._read(4) if b1 & 0x80 else None
            part = self._read(n)
            if mask:
                part = bytes(b ^ mask[i % 4] for i, b in enumerate(part))
            op = b0 & 0x0F
            if op == 8:
                raise OSError("websocket closed")
            if op in (9, 10):  # ping, pong: nothing to say back that matters here
                continue
            data += part
            if b0 & 0x80:
                return json.loads(data.decode("utf-8", "replace"))

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def ask_ha(kind):
    """One websocket request to Home Assistant, as the add-on (homeassistant_api), or None"""
    ws = None
    try:
        ws = WS(SUPERVISOR + "/core/websocket")
        if ws.recv().get("type") != "auth_required":
            return None
        ws.send({"type": "auth", "access_token": TOKEN})
        if ws.recv().get("type") != "auth_ok":
            return None
        ws.send({"id": 1, "type": kind})
        for _ in range(20):
            m = ws.recv()
            if m.get("id") == 1 and m.get("type") == "result":
                return m.get("result") if m.get("success") else None
        return None
    except (OSError, ValueError, struct.error):
        return None
    finally:
        if ws:
            ws.close()


# What the opener and the apps write (addon/opener.js report(), the display and tablet apps' report())
DEVICES = {"luxeia.opener": "phone", "luxeia.display": "display", "luxeia.tablet": "tablet"}


def app_problems(entries, now=None):
    """Luxeia's own lines from Home Assistant's log in the last day: [{device, kind, step, code, count, last}]"""
    now = now or time.time()
    out = []
    for e in entries if isinstance(entries, list) else []:
        if not isinstance(e, dict) or e.get("name") not in DEVICES:
            continue
        last = e.get("timestamp")
        if not isinstance(last, (int, float)) or now - last > 86400:
            continue
        text = " ".join(str(m) for m in (e.get("message") or [])[:1])
        opener = text.startswith("Luxeia Home opener:")
        m = re.search(r"step: ([a-z_]+) · ([a-z0-9_]+)", text) if opener else None
        out.append({"device": DEVICES[e["name"]], "kind": "opener" if opener else "app",
                    "step": m.group(1)[:20] if m else None, "code": m.group(2)[:30] if m else None,
                    "count": int(e.get("count") or 1), "last": int(last)})
    return sorted(out, key=lambda x: -x["last"])[:10]


def version(info):
    if not isinstance(info, dict):
        return None
    out = {"version": str(info.get("version") or "")[:40]}
    if info.get("update_available") and info.get("version_latest"):
        out["latest"] = str(info["version_latest"])[:40]
    return out


def report(missing):
    def need(name, value):
        if value is None:
            missing.append(name)
        return value

    out = {}
    if not TOKEN:
        missing.append("everything (no access to Home Assistant)")
        return out
    for name in ("core", "os", "supervisor"):
        v = version(call("/%s/info" % name))
        # A home without Home Assistant OS has no /os/info: not a problem
        if v is None and name != "os":
            missing.append(name)
        if v:
            out[name] = v
    host = need("disk", call("/host/info"))
    if isinstance(host, dict) and host.get("disk_total"):
        out["disk"] = {"total": round(float(host["disk_total"]), 1), "used": round(float(host.get("disk_used") or 0), 1)}
    backups = need("backups", call("/backups/info"))
    if isinstance(backups, dict):
        dates = sorted((str(b.get("date") or "") for b in backups.get("backups") or [] if isinstance(b, dict)), reverse=True)
        out["backups"] = {"count": len(dates), "newest": dates[0] if dates else None, "staleDays": backups.get("days_until_stale")}
    sup = call("/supervisor/info")
    if isinstance(sup, dict):
        out["addons"] = [{"name": str(a.get("name") or "")[:60], "slug": str(a.get("slug") or "")[:60], "state": str(a.get("state") or "")[:20],
                          **({"update": True} if a.get("update_available") else {})}
                         for a in (sup.get("addons") or [])[:80] if isinstance(a, dict)]
    res = need("system checks", call("/resolution/info"))
    if isinstance(res, dict):
        out["resolution"] = {"unhealthy": [str(x)[:40] for x in res.get("unhealthy") or []][:10],
                             "unsupported": [str(x)[:40] for x in res.get("unsupported") or []][:10]}
    entries = need("integrations", call("/core/api/config/config_entries/entry"))
    flows = call("/core/api/config/config_entries/flow") or []
    if isinstance(entries, list):
        bad = [{"domain": str(e.get("domain") or "")[:40], "title": str(e.get("title") or "")[:60], "state": e.get("state")}
               for e in entries if isinstance(e, dict) and e.get("state") in PROBLEM_STATES and not e.get("disabled_by")]
        for f in flows if isinstance(flows, list) else []:
            ctx = (f.get("context") or {}) if isinstance(f, dict) else {}
            if ctx.get("source") == "reauth":
                name = (ctx.get("title_placeholders") or {}).get("name") or f.get("handler") or ""
                bad.append({"domain": str(f.get("handler") or "")[:40], "title": str(name)[:60], "state": "reauth"})
        out["integrations"] = bad[:40]
    logged = ask_ha("system_log/list")
    if logged is None:
        missing.append("Home Assistant's log")
    else:
        out["apps"] = app_problems(logged)
    text = need("devices", call("/core/api/template", {"template": TEMPLATE}, timeout=60))
    try:
        t = json.loads(text) if text else None
    except ValueError:
        t = None
        missing.append("devices (the template didn't work)")
    if isinstance(t, dict):
        offline = {}
        for domain in t.get("offline") or []:
            domain = re.sub(r"[^a-z0-9_]", "", str(domain).lower())[:40] or "other"
            offline[domain] = offline.get(domain, 0) + 1
        out["offline"] = offline
        out["batteriesLow"] = int(t.get("batteriesLow") or 0)
        for k in ("zigbee", "remote"):
            if t.get(k) in ("on", "off"):
                out[k] = t[k]
        when = lambda v: v if isinstance(v, str) and re.match(r"^\d{4}-\d{2}-\d{2}T", v) else None
        out["backupOk"], out["backupTried"] = when(t.get("backupOk")), when(t.get("backupTried"))
    return out


def conf(path):
    values = {}
    try:
        for line in open(path):
            k, _, v = line.partition("=")
            values[k.strip()] = v.strip().strip("\"'\r")
    except OSError:
        pass
    return values


def log(text):
    print("[luxeia] Health report: " + text, file=sys.stderr, flush=True)


def why(e):
    """A failed send in a line: the server's status and the start of its answer"""
    if isinstance(e, urllib.error.HTTPError):
        try:
            body = e.read(300).decode("utf-8", "replace")
        except Exception:
            body = ""
        body = " ".join(body.split())[:200]
        return "the update server answered %s%s" % (e.code, ": " + body if body else "")
    return "couldn't reach the update server (%s)" % (getattr(e, "reason", None) or e)


def main():
    if len(sys.argv) < 3:
        print(EVERY)
        return
    c = conf(sys.argv[1])
    key = c.get("HOME_KEY", "")
    sent = os.path.join(os.path.dirname(sys.argv[1]) or ".", "health-sent")
    if not key:
        print(EVERY)
        return
    missing = []
    body = report(missing)
    body["addon"] = sys.argv[2][:20]
    if missing:
        body["missing"] = missing[:10]
    every = EVERY
    req = urllib.request.Request((c.get("SERVER") or "https://updates.luxeia.co.uk") + "/v1/health", data=json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + key, "Content-Type": "application/json", "User-Agent": AGENT + "/" + sys.argv[2][:20]})
    try:
        with urllib.request.urlopen(req, timeout=30) as res:
            n = int(json.loads(res.read(10_000)).get("every") or EVERY)
            if 600 <= n <= 21600:
                every = n
        if not os.path.exists(sent):
            log("sent" + (" (it couldn't read: %s)" % ", ".join(missing) if missing else "") + "; the next in %d minutes" % (every // 60))
            open(sent, "w").close()
    except Exception as e:
        log("not sent: %s. It'll try again in %d minutes." % (why(e), every // 60))
        try:
            os.remove(sent)
        except OSError:
            pass
    print(every)


if __name__ == "__main__":
    try:
        main()
    except Exception as e:
        log("not sent: something went wrong making it (%s: %s)" % (type(e).__name__, e))
        print(EVERY)
