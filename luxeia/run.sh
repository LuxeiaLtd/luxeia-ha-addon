#!/bin/bash
# The Luxeia add-on (secure_updates_plan.md, stage 4). Serves the dashboard
# only to people signed in to this home (HA's ingress), and keeps it up to
# date from Luxeia's update server with the same updater homes use today
# (check-update.sh, both signatures, seq). See DOCS.md.
#
#   - on start, then once a night at a random time between 2am and 5am
#     (every 15 minutes on test homes, so a build approved for them arrives
#     within minutes), and
#     whenever "check" arrives on stdin ("Check for updates" in the app,
#     through hassio.addon_stdin), it runs the updater;
#   - serve.py serves the build to HA's ingress proxy only, telling phones
#     to keep each file until the next build;
#   - update-status.json beside the build says how the last check went
#     ({running, finished, result, message}), for the app;
#   - for homes with Shelly Wall Displays fitted (set on the admin page), it
#     also fetches the touch display app (the updater with
#     LUXEIA_PRODUCT=display, its own keys in display-keys/), serves it at
#     display/ under ingress, and puts its opener at
#     /config/www/luxeia-display/index.html for the displays' dashboard;
#   - for homes with wall tablets fitted, the same for the wall tablet app
#     (LUXEIA_PRODUCT=tablet, tablet-keys/), at tablet/ under ingress, with
#     its opener at /config/www/luxeia-tablet/index.html;
#   - every 5 minutes it tells the update server it's running, and whether
#     Home Assistant itself answers (the heartbeat), so Luxeia hears within
#     minutes when a home goes offline, and every 30 minutes how it is
#     (health.py: disk, backups, add-ons, integrations, offline devices).
#     Report only: the server can't ask anything of the home;
#   - with "Keep only the guest page public" on, /config/www/luxeia-dashboard
#     (HA's public /local/ folder) holds just the guest page's files
#     (guest-files.txt in each build), so guest links keep working, and the
#     opener as its index.html (opener.html), so the home's Webpage
#     dashboard, the app's default screen, still opens Luxeia Home by itself.
#
# The home key comes from the add-on's options: never on a command line,
# never in HA's log. That box takes the key itself (lxh_...) or, for a new
# home, the short set-up code from the admin page, which is swapped for the
# key once (the server's /v1/enrol) and kept in $STATE/home-key.
#
# For tests, LUXEIA_ONCE=1 runs one check and stops (no web server or
# timer), LUXEIA_ONCE=stdin handles stdin's lines and stops at its end, and
# LUXEIA_ONCE=next prints the seconds until the next check, and
# LUXEIA_ONCE=beat sends one heartbeat and prints the seconds until the next
# (LUXEIA_ONCE=health: the same for the health report).
# LUXEIA_APP_DIR, LUXEIA_DATA_DIR, HA_CONFIG_DIR, LUXEIA_SERVER_CMD,
# LUXEIA_PORT, LUXEIA_ALLOW_IP, LUXEIA_CORE_API, LUXEIA_S6_ENV and LUXEIA_TEST_SERVER replace the
# add-on's own paths and settings.
set -uo pipefail

APP="${LUXEIA_APP_DIR:-/opt/luxeia}"
DATA="${LUXEIA_DATA_DIR:-/data}"
HA_CONFIG="${HA_CONFIG_DIR:-/homeassistant}"
SERVER_CMD="${LUXEIA_SERVER_CMD:-python3 -I}"
PORT="${LUXEIA_PORT:-8099}"
# Requests come only from HA's ingress proxy (the Supervisor's address)
ALLOW_IP="${LUXEIA_ALLOW_IP:-172.30.32.2}"

STATE="$DATA/luxeia"          # update.conf, seq, version, previous build
ASKED="$STATE/check-asked"    # left by serve.py when the app asks for a check
WWW="$DATA/www"
LIVE="$WWW/luxeia-dashboard"  # what's served
WAITING="$WWW/waiting"        # served until the first build arrives
PUBLIC="$HA_CONFIG/www/luxeia-dashboard"
# The touch display app (homes with Shelly Wall Displays): its own state, build and public opener
DISPLAY_STATE="$STATE/display"
DISPLAY_LIVE="$WWW/luxeia-display"
DISPLAY_PUBLIC="$HA_CONFIG/www/luxeia-display"
# The wall tablet app (homes with wall tablets), the same way
TABLET_STATE="$STATE/tablet"
TABLET_LIVE="$WWW/luxeia-tablet"
TABLET_PUBLIC="$HA_CONFIG/www/luxeia-tablet"

log() { echo "[luxeia] $*"; }

# The Supervisor's token, for asking Home Assistant (the heartbeat and the
# health report). The add-on base image starts us through s6-overlay, which
# clears the environment the Supervisor gave the container and keeps it in
# files instead (what with-contenv reads back): without this, 1.6.1 sent
# empty health reports ("no access to Home Assistant") and the heartbeat
# couldn't tell whether Home Assistant answers. Exported, never put on a
# command line.
S6_ENV="${LUXEIA_S6_ENV:-/run/s6/container_environment}"
for name in SUPERVISOR_TOKEN HASSIO_TOKEN; do
  [ -n "${SUPERVISOR_TOKEN:-}" ] && break
  [ -r "$S6_ENV/$name" ] && SUPERVISOR_TOKEN="$(cat "$S6_ENV/$name")"
done
[ -n "${SUPERVISOR_TOKEN:-}" ] && export SUPERVISOR_TOKEN

# This add-on's id: local_luxeia when copied in by hand, <code>_luxeia from
# the add-on store. Home Assistant names its container after it, with "-"
# for "_".
SLUG="${LUXEIA_SLUG:-$(hostname 2>/dev/null | tr '-' '_')}"
case "$SLUG" in
  *[!a-z0-9_]*|"") SLUG=local_luxeia ;;
esac
# This add-on's version (its config.yaml is copied in), for the check-in
ADDON_VERSION="$(sed -n 's/^version: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' "$APP/config.yaml" 2>/dev/null | head -n1)"
# How often test homes check (seconds)
TEST_EVERY="${LUXEIA_TEST_EVERY:-900}"

option() { # name: its value from options.json ("" when unset)
  python3 -I -c '
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    v = None
print("" if v is None else (str(v).lower() if isinstance(v, bool) else v))
' "$DATA/options.json" "$1"
}

mkdir -p "$STATE" "$WWW"
chmod 700 "$STATE"
KEY_OPTION="$(option home_key | tr -d '[:space:]')"
SERVER="$(option server)"
# Only Luxeia's own servers: anyone who can change a home's add-on settings could otherwise
# send its key to a server of theirs and download builds as that home (the update server
# review, 15 December 2026). LUXEIA_TEST_SERVER lets the tests use their pretend server.
SERVER="${SERVER%/}"
if [ -n "$SERVER" ] && [ "$SERVER" != "${LUXEIA_TEST_SERVER:-}" ] \
    && ! printf '%s\n' "$SERVER" | grep -Eq '^https://([a-z0-9-]+\.)*luxeia\.co\.uk$'; then
  log "Update server: ${SERVER} isn't one of Luxeia's (https://….luxeia.co.uk), so it's ignored"
  SERVER=""
fi
GUEST_ONLY="$(option public_guest_page_only)"
HOME_KEY=""
KEY_FROM=""     # key | code | none, for the app's set-up check
KEY_PROBLEM=""  # why a set-up code didn't work

# The updater reads its key from update.conf, never its command line (the
# touch display and wall tablet apps' runs have a copy in their own folders)
write_conf() {
  mkdir -p "$DISPLAY_STATE" "$TABLET_STATE"
  chmod 700 "$DISPLAY_STATE" "$TABLET_STATE"
  local f
  for f in "$STATE/update.conf" "$DISPLAY_STATE/update.conf" "$TABLET_STATE/update.conf"; do
    (umask 077; {
      echo "HOME_KEY=${HOME_KEY}"
      [ -n "$SERVER" ] && echo "SERVER=${SERVER}"
    } > "$f")
  done
}

# The home key, from the add-on's options: the key itself, or a set-up code
# swapped for it once. A code already swapped is remembered (by its hash),
# so restarting doesn't spend it again; a different code is swapped anew.
find_key() {
  KEY_PROBLEM=""
  case "$KEY_OPTION" in
    "") HOME_KEY=""; KEY_FROM=none; write_conf; return 0 ;;
    lxh_*) HOME_KEY="$KEY_OPTION"; KEY_FROM=key; write_conf; return 0 ;;
  esac
  KEY_FROM=code
  local code hash answer
  code="$(printf '%s' "$KEY_OPTION" | tr 'a-z' 'A-Z' | tr -cd 'A-Z0-9')"
  hash="$(printf '%s' "$code" | sha256sum | cut -d' ' -f1)"
  if [ -s "$STATE/home-key" ] && [ "$(cat "$STATE/home-key-code" 2>/dev/null)" = "$hash" ]; then
    HOME_KEY="$(cat "$STATE/home-key")"
    write_conf
    return 0
  fi
  HOME_KEY=""
  write_conf
  log "Using the set-up code to get this home's key"
  # The code goes to curl on its standard input, never as an argument
  rm -f "$STATE/enrol.json"
  if ! printf '{"code": "%s"}' "$code" | curl -sS -m 30 -X POST -H 'Content-Type: application/json' \
      --data-binary @- -o "$STATE/enrol.json" "${SERVER:-https://updates.luxeia.co.uk}/v1/enrol" 2>/dev/null; then
    KEY_PROBLEM="Couldn't reach Luxeia's update server to use the set-up code. It'll try again at the next check."
    log "$KEY_PROBLEM"
    return 1
  fi
  answer="$(python3 -I -c '
import json, re, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
key = d.get("key") or ""
if re.fullmatch(r"lxh_[A-Za-z0-9_-]{20,200}", key):
    print("key " + key)
else:
    print("error " + str(d.get("error") or "the update server did not give a key")[:200])
' "$STATE/enrol.json")"
  rm -f "$STATE/enrol.json"
  case "$answer" in
    "key "*)
      (umask 077; printf '%s\n' "${answer#key }" > "$STATE/home-key"; printf '%s\n' "$hash" > "$STATE/home-key-code")
      HOME_KEY="${answer#key }"
      write_conf
      log "This home is set up with Luxeia's update server (the set-up code is used up now)"
      return 0 ;;
    *)
      KEY_PROBLEM="The set-up code didn't work: ${answer#error }"
      log "$KEY_PROBLEM"
      return 1 ;;
  esac
}

# --- What the app reads -------------------------------------------------------

# update-status.json: how the last check went, and how this home is set up
# (for the app's Settings › Home system › Luxeia set-up)
status() { # running(true|false) result message
  local dir="$LIVE"
  # Never makes the build folder itself: one swapped in at that moment would
  # land inside an empty one it had just made
  [ -d "$dir" ] || { dir="$WAITING"; mkdir -p "$dir"; }
  python3 -I -c '
import datetime, json, os, sys
d, running, result, message, addon, slug, key, guest, channel = sys.argv[1:]
out = {"running": running == "true", "finished": datetime.datetime.now(datetime.timezone.utc).isoformat(), "result": result, "message": message[:300],
       "addon": addon, "slug": slug, "key": key, "guestOnly": guest == "true", "channel": channel}
tmp = os.path.join(d, ".update-status.json")
try:
    json.dump(out, open(tmp, "w"))
    os.replace(tmp, os.path.join(d, "update-status.json"))
except OSError:
    pass  # the build folder was being swapped: the next status lands in the new one
' "$dir" "$1" "$2" "${3:-}" "$ADDON_VERSION" "$SLUG" "${KEY_FROM:-none}" "$GUEST_ONLY" "$(cat "$STATE/channel" 2>/dev/null)"
}

waiting_page() { # message
  mkdir -p "$WAITING"
  python3 -I -c '
import html, sys
open(sys.argv[1], "w").write("""<!doctype html><html lang="en-GB"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1"><meta http-equiv="refresh" content="20">
<title>Luxeia Home</title><style>body{margin:0;min-height:100vh;display:grid;place-items:center;background:#161616;color:#F2EFE9;
font:17px/1.5 Montserrat,Roboto,system-ui,sans-serif;text-align:center;padding:24px;box-sizing:border-box}
@media (prefers-color-scheme: light){body{background:#F5F1EA;color:#222222}} svg{width:56px;height:56px;margin-bottom:16px}</style></head>
<body><main><svg viewBox="37 42 1032 1032" aria-hidden="true"><polygon points="553,42 1069,558 553,1074 37,558" fill="#BA9947"/>
<path d="M454 383H540V649H659V730H454Z" fill="#FFFFFF"/></svg><p>%s</p></main></body></html>""" % html.escape(sys.argv[2]))
' "$WAITING/index.html" "$1"
}

# --- The web server -----------------------------------------------------------

# serve.py (Python's standard library): it tells phones to keep each file
# of a build until the next one, which BusyBox's httpd couldn't, and looks
# up the build folder on every request, so a swapped-in build needs no
# restart
start_server() {
  # shellcheck disable=SC2086
  $SERVER_CMD "$APP/serve.py" "$PORT" "$ALLOW_IP" "$LIVE" "$WAITING" "$ASKED" "$DISPLAY_LIVE" "$TABLET_LIVE" &
}

# --- Keeping only the guest page public -----------------------------------------

sync_guest_page() {
  [ "$GUEST_ONLY" = true ] || return 0
  local list="$LIVE/guest-files.txt" new="$HA_CONFIG/www/.luxeia-guest.new" old="$HA_CONFIG/www/.luxeia-guest.old" f
  if [ ! -f "$list" ]; then
    log "This build doesn't list the guest page's files, so www/luxeia-dashboard is left as it is."
    return 0
  fi
  if [ -f "$HA_CONFIG/scripts/check-update.sh" ]; then
    log "Note: the old nightly update (/config/scripts/check-update.sh) is still there. It puts the whole dashboard back in www/luxeia-dashboard each night: remove it (DOCS.md)."
  fi
  rm -rf "$new" "$old"
  mkdir -p "$new"
  while IFS= read -r f; do
    case "$f" in ''|/*|*..*) continue ;; esac
    [ -f "$LIVE/$f" ] || continue
    mkdir -p "$new/$(dirname "$f")" && cp "$LIVE/$f" "$new/$f" || { log "Couldn't copy the guest page's files"; rm -rf "$new"; return 1; }
  done < "$list"
  if [ ! -s "$new/guest.html" ]; then
    log "The guest page is missing from this build, so www/luxeia-dashboard is left as it is."
    rm -rf "$new"
    return 1
  fi
  # Where the app's default screen points: the opener takes people on to the
  # add-on, which it finds by this add-on's own id first (it depends on where
  # the add-on was installed from, and people who can't change settings can
  # only ask about an add-on whose id they know). Phones keep index.html, so
  # it only fetches opener.js, fresh each time, which holds the id.
  cp "$APP/opener.html" "$new/index.html" \
    && sed "s/var ADDON = 'local_luxeia';/var ADDON = '${SLUG}';/" "$APP/opener.js" > "$new/opener.js" \
    && grep -q "var ADDON = '${SLUG}';" "$new/opener.js" \
    || { log "Couldn't copy the opener"; rm -rf "$new"; return 1; }
  # Swapped in one step, so guest links never see a half-copied folder
  [ -d "$PUBLIC" ] && mv "$PUBLIC" "$old"
  mv "$new" "$PUBLIC" && rm -rf "$old"
  # The old updater's public copy of the previous build
  rm -rf "$HA_CONFIG/www/luxeia-dashboard.previous"
  log "Only the guest page and the opener are public now (www/luxeia-dashboard)."
}

# --- The touch display and wall tablet apps ----------------------------------------

# Which of them (display or tablet): its name in the log, its folders, its
# opener and keys, and what the updater says when the home hasn't got any
extra() {
  case "$1" in
    display) X_NAME="Touch displays"; X_WHOSE="touch displays'"; X_STATE="$DISPLAY_STATE"; X_LIVE="$DISPLAY_LIVE"
      X_PUBLIC="$DISPLAY_PUBLIC"; X_FOLDER=luxeia-display; X_NONE="No touch displays at this home" ;;
    tablet) X_NAME="Wall tablets"; X_WHOSE="wall tablets'"; X_STATE="$TABLET_STATE"; X_LIVE="$TABLET_LIVE"
      X_PUBLIC="$TABLET_PUBLIC"; X_FOLDER=luxeia-tablet; X_NONE="No wall tablets at this home" ;;
  esac
}

# Its opener, at /local/luxeia-display/index.html (or luxeia-tablet): the
# device's Home Assistant dashboard, or its own browser, shows it, and it
# goes on into display/ (or tablet/) under this add-on's ingress (opener.js,
# with this add-on's id, as the phone app's opener does)
extra_opener() { # display | tablet
  extra "$1"
  local new="$HA_CONFIG/www/.$X_FOLDER.new" old="$HA_CONFIG/www/.$X_FOLDER.old"
  rm -rf "$new" "$old"
  mkdir -p "$new"
  cp "$APP/$1-opener.html" "$new/index.html" \
    && sed "s/var ADDON = 'local_luxeia';/var ADDON = '${SLUG}';/" "$APP/opener.js" > "$new/opener.js" \
    && grep -q "var ADDON = '${SLUG}';" "$new/opener.js" \
    || { log "Couldn't copy the ${X_WHOSE} opener"; rm -rf "$new"; return 1; }
  if [ -d "$X_PUBLIC" ] && diff -r "$new" "$X_PUBLIC" >/dev/null 2>&1; then
    rm -rf "$new"
    return 0
  fi
  [ -d "$X_PUBLIC" ] && mv "$X_PUBLIC" "$old"
  mv "$new" "$X_PUBLIC" && rm -rf "$old"
  log "The ${X_WHOSE} dashboard address is /local/$X_FOLDER/index.html"
}

# What check-update.sh said, in the log: "Up to date" only when not quiet,
# and saying when it's a test home (which gets builds approved for test homes)
say_update() { # <prefix> <what it said>
  case "$2" in
    "Up to date: "*)
      [ -n "$quiet" ] && return 0
      local note=""
      [ "$(cat "$STATE/channel" 2>/dev/null)" = beta ] && note=" (a test home)"
      log "$1$2$note" ;;
    *) log "$1$2" ;;
  esac
}

check_extra() { # display | tablet
  local out code
  extra "$1"
  out="$(LUXEIA_PRODUCT="$1" LUXEIA_DIR="$X_STATE" WWW_DIR="$X_LIVE" VERSION_FILE="$X_STATE/version" \
    LUXEIA_ADDON_VERSION="$ADDON_VERSION" KEYS_DIR="$APP/$1-keys" APPROVAL_KEYS_DIR="$APP/approval-keys" \
    bash "$APP/check-update.sh" 2>&1)"
  code=$?
  case "$out" in
    *"$X_NONE"*)
      # Taken off on the admin page: nothing of it is served or left public
      if [ -d "$X_LIVE" ] || [ -d "$X_PUBLIC" ]; then
        rm -rf "$X_LIVE" "$X_PUBLIC" "$X_STATE/previous" "$X_STATE/version"
        log "$X_NAME: none at this home now, so their dashboard has been removed"
      fi
      return 0 ;;
  esac
  [ -n "$out" ] && say_update "$X_NAME: " "$out"
  [ -f "$X_LIVE/index.html" ] && extra_opener "$1"
  return "$code"
}

# --- Checking for a new build ----------------------------------------------------

# "Up to date: <build>" is logged when the add-on starts and when someone
# asks for a check, but not at each regular check (test homes check every
# 15 minutes): check quiet
check() {
  local quiet="${1:-}"
  (
    flock -n 9 || { log "Already checking"; exit 0; }
    # The key (a set-up code is swapped for it the first time; one that
    # couldn't be used yet, with no internet, is tried again at each check)
    find_key
    if [ -n "$KEY_PROBLEM" ]; then
      [ -f "$LIVE/index.html" ] || waiting_page "Luxeia Home is almost ready. ${KEY_PROBLEM}"
      status false failed "$KEY_PROBLEM"
      exit 1
    fi
    if [ -z "$HOME_KEY" ]; then
      log "No home key yet: add its key or set-up code in the add-on's Configuration"
      [ -f "$LIVE/index.html" ] || waiting_page "Luxeia Home is almost ready. Add this home's key or set-up code in the add-on's Configuration, then restart it."
      status false failed "No home key yet"
      exit 1
    fi
    status true running ""
    local out code
    out="$(LUXEIA_DIR="$STATE" WWW_DIR="$LIVE" VERSION_FILE="$STATE/version" LUXEIA_ADDON_VERSION="$ADDON_VERSION" \
      KEYS_DIR="$APP/keys" APPROVAL_KEYS_DIR="$APP/approval-keys" \
      bash "$APP/check-update.sh" 2>&1)"
    code=$?
    [ -n "$out" ] && say_update "" "$out"
    if [ "$code" != 0 ]; then
      [ -f "$LIVE/index.html" ] || waiting_page "Luxeia Home couldn't fetch the dashboard yet. It'll try again tonight, or restart the add-on to try now."
      status false failed "$(printf '%s' "$out" | tail -n1)"
    else
      case "$out" in
        *Installed*)
          status false installed "$(printf '%s' "$out" | tail -n1)"
          sync_guest_page ;;
        *paused*) status false paused "" ;;
        *) status false latest "" ;;
      esac
    fi
    # The touch display and wall tablet apps, whatever happened to the phone app's
    check_extra display
    check_extra tablet
    [ "$code" = 0 ] || exit 1
  ) 9>"$STATE/lock"
}

# Seconds until a random time between 2am and 5am (local time), so homes
# don't all ask the server at once
until_tonight() {
  python3 -I -c '
import datetime, random
now = datetime.datetime.now()
at = now.replace(hour=2, minute=0, second=0, microsecond=0) + datetime.timedelta(minutes=random.randint(0, 179))
if at <= now:
    at += datetime.timedelta(days=1)
print(int((at - now).total_seconds()))
'
}

# Until the next check: test homes (the server's "beta" channel, which
# check-update.sh keeps in $STATE/channel) every 15 minutes, others tonight
until_next() {
  if [ "$(cat "$STATE/channel" 2>/dev/null)" = beta ]; then echo "$TEST_EVERY"; else until_tonight; fi
}

# --- The heartbeat ------------------------------------------------------------------

# Home Assistant's own API, through the Supervisor (homeassistant_api in config.yaml)
CORE_API="${LUXEIA_CORE_API:-http://supervisor/core/api/}"
BEAT_EVERY=300

core_state() { # up | down | "" (can't tell: no access to Home Assistant)
  [ -n "${SUPERVISOR_TOKEN:-}" ] || return 0
  local code
  # The Supervisor's token goes to curl on its standard input, never as an argument
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$SUPERVISOR_TOKEN" | curl -K - -sS -m 20 -o /dev/null -w '%{http_code}' "$CORE_API" 2>/dev/null)"
  case "$code" in
    200) echo up ;;
    401|403) ;;
    *) echo down ;;
  esac
}

# Says it's running. The server answers how often it wants to hear (every,
# in seconds), so it can ask big fleets for fewer without an add-on update.
heartbeat() {
  local key answer every
  key="$(sed -n 's/^HOME_KEY=//p' "$STATE/update.conf" 2>/dev/null | tail -n1)"
  if [ -n "$key" ]; then
    answer="$(printf 'header = "Authorization: Bearer %s"\n' "$key" | curl -K - -sS -m 30 -X POST -H 'Content-Type: application/json' \
      --data-binary "{\"addon\": \"${ADDON_VERSION}\", \"core\": \"$(core_state)\"}" "${SERVER:-https://updates.luxeia.co.uk}/v1/heartbeat" 2>/dev/null)"
    every="$(printf '%s' "$answer" | sed -n 's/.*"every": *\([0-9][0-9]*\).*/\1/p')"
    if [ -n "$every" ] && [ "$every" -ge 60 ] && [ "$every" -le 3600 ]; then BEAT_EVERY="$every"; fi
  fi
  echo "$BEAT_EVERY"
}

# How the home is (health.py), every 30 minutes: it prints the seconds until the next
# What went wrong goes to the add-on's log (its stderr), never silently away
health() { python3 -I "$APP/health.py" "$STATE/update.conf" "$ADDON_VERSION" || echo 1800; }

# --- Running ---------------------------------------------------------------------

# "Check for updates" in the app (serve.py leaves the asked file)
watch_asked() {
  while true; do
    if [ -f "$ASKED" ]; then
      rm -f "$ASKED"
      log "Asked to check for updates (from the app)"
      check
    fi
    sleep "${LUXEIA_ASK_POLL:-3}"
  done
}

listen() { # handles "check" lines (hassio.addon_stdin sends them as JSON strings)
  local line
  while IFS= read -r line; do
    line="${line//\"/}"
    case "${line//[[:space:]]/}" in
      check|update) log "Asked to check for updates"; check ;;
      "") ;;
      *) log "Ignored: ${line:0:40}" ;;
    esac
  done
}

[ -f "$LIVE/index.html" ] || waiting_page "Setting up Luxeia Home. This page will refresh by itself."

case "${LUXEIA_ONCE:-}" in
  1) check; code=$?; sync_guest_page; exit "$code" ;;
  quiet) check quiet; exit $? ;; # a regular check, as the loop below does
  stdin) listen; exit 0 ;;
  next) until_next; exit 0 ;;
  beat) heartbeat; exit 0 ;;
  health) health; exit 0 ;;
esac

trap 'kill $(jobs -p) 2>/dev/null; exit 0' TERM INT
log "Running as ${SLUG}, version ${ADDON_VERSION:-unknown}"
start_server
sync_guest_page
check
( while true; do sleep "$(until_next)"; check quiet; done ) &
# After the first check, which gets the key (a set-up code is swapped for it then)
( while true; do sleep "$(heartbeat)"; done ) &
# The first report sent after a start is logged (health.py)
rm -f "$STATE/health-sent"
( while true; do sleep "$(health)"; done ) &
watch_asked &
listen
# stdin closed: keep serving until the add-on is stopped
wait
