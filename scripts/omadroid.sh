#!/usr/bin/env bash
# omadroid.sh — helper for the Omadroid Omarchy plugin
#
# Subcommands:
#   status [--serial S]              -> JSON {connected, ip, model, battery}
#   connect [--wifi] [--ip IP[:PORT]] -> JSON status (USB first, optional WiFi)
#   wake [--serial S]                -> wake the device screen (keyevent WAKEUP)
#   disconnect [--serial S]          -> disconnect (one network device, or all) and
#                                       close the scrcpy child we launched
#   preview <outfile> [--serial S]   -> write a PNG screenshot to <outfile>
#   open [--serial S|--wifi --ip IP[:PORT]] -> launch the interactive scrcpy window
#   devices                          -> JSON array of {serial, transport, name, host}
#   netlist                          -> JSON array of every network device: connected
#                                       ones plus everything advertised over mDNS
#   connect-net IP:PORT              -> connect to one advertised/typed endpoint, JSON status
#   save [dest]                     -> copy the current preview PNG to <dest>
#   brightness [up|down|set N]       -> adjust screen brightness (0-255)
#   sysinfo [--serial S]             -> JSON {ram_*, cpu_load, storage_free, ssid, rssi}
#   toggles [--serial S]             -> JSON {wifi, bt, data, airplane} (bool)
#   toggle <wifi|bt|data|airplane>   -> flip a connectivity setting
#   config dump                      -> key=value lines (wifi_ip, max_size, mode)
#   config set <k> <v>               -> persist a setting
#   discover                         -> JSON {mdns, qrencode, connect[], pairing[]}
#   pair-code IP:PORT                -> pair with the six-digit code read from stdin
#   pair-qr                          -> JSON lines: QR matrix, then pairing progress
#
# Security model:
#  * USB is the default transport. WiFi is opt-in and only used when the user
#    explicitly selects the WiFi mode (and provides the phone IP).
#  * No network listener: the previous HLS live-streaming/recording features were
#    removed. The preview is a local screenshot file owned by the user.
#  * State/config live only in a private per-user directory; all reads go through
#    a bounded, O_NOFOLLOW descriptor reader and all writes through an exclusive
#    0600 temp fd + fsync + atomic rename (see omadroid-io.py). No /tmp fallback.
#  * Device strings are validated and JSON-escaped; every adb call is timeout and
#    byte bounded; the screenshot is captured through a byte cap and validated as
#    a real PNG before it is published.

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ADB_PORT="${ADB_PORT:-5555}"
ADB_TIMEOUT=15
IO="$SCRIPT_DIR/omadroid-io.py"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy"
CONFIG_FILE="$CONFIG_DIR/omadroid.conf"
# Model names of devices seen connected, "MDNS-ID=Model" per line, so a device
# that is advertised but not connected can still be listed by name.
NAMES_FILE="$CONFIG_DIR/omadroid-devices"

# Per-user private runtime dir. XDG_RUNTIME_DIR is unique per user and 0700; we
# require it and refuse to fall back to a shared location.
RUNTIME_BASE="${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is required and unset}"
OMA_DIR="$RUNTIME_BASE/omadroid"

if [ ! -d "$OMA_DIR" ]; then
  mkdir -m 0700 "$OMA_DIR" 2>/dev/null || { echo '{"error":"cannot create runtime dir"}' >&2; exit 1; }
fi
if [ -L "$OMA_DIR" ] \
   || [ "$(stat -c '%u' "$OMA_DIR" 2>/dev/null)" != "$(id -u)" ] \
   || [ "$(stat -c '%A' "$OMA_DIR" 2>/dev/null | cut -c6)" != "-" ] \
   || [ "$(stat -c '%A' "$OMA_DIR" 2>/dev/null | cut -c9)" != "-" ]; then
  echo '{"error":"insecure runtime dir"}' >&2
  exit 1
fi

PREVIEW_FILE="$OMA_DIR/omadroid-preview.png"
SCRCPY_PID_FILE="$OMA_DIR/omadroid-scrcpy.pid"

# ── helpers ──────────────────────────────────────────────────────────────────
adbw() { timeout "$ADB_TIMEOUT" adb "$@"; }

io_write() { python3 "$IO" write "$1"; }
io_writetmp() { python3 "$IO" write-tmp "$1" "${2:-}"; }
io_read() { python3 "$IO" read "$1" "$2"; }

jstr() {
  local s="$1"
  s=${s:0:256}
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/ }
  s=${s//$'\r'/ }
  s=${s//$'\t'/ }
  printf '"%s"' "$s"
}

valid_serial() {
  [ ${#1} -le 64 ] || return 1
  [[ "$1" =~ ^[A-Za-z0-9._:/-]+$ ]] || return 1
  return 0
}

valid_ip() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(:[0-9]{1,5})?$ ]] || return 1
  local o1 o2 o3 o4
  IFS=. read -r o1 o2 o3 o4 _ <<< "${1%%:*}"
  for o in "$o1" "$o2" "$o3" "$o4"; do [ "$o" -le 255 ] || return 1; done
  case "$1" in *:*) [ "${1##*:}" -le 65535 ] || return 1 ;; esac
  return 0
}

# IP or IP:PORT -> IP:PORT, adding the classic ADB port only when none was given.
wifi_target() {
  case "$1" in
    *:*|*._tcp) printf '%s' "$1" ;;
    *)          printf '%s:%s' "$1" "$ADB_PORT" ;;
  esac
}

coerce_serial() {
  local s="$1"
  valid_serial "$s" && [ -n "$s" ] && printf '%s' "$s" || printf ''
}

# ── config helpers (descriptor-based, atomic) ─────────────────────────────────
cfg_get() {
  local key="$1" def="$2" val=""
  val=$(io_read "$CONFIG_FILE" 65536 2>/dev/null | grep -E "^${key}=" | head -1 | cut -d= -f2-)
  printf '%s' "${val:-$def}"
}

cfg_set() {
  local key="$1" val="$2"
  case "$key" in
    wifi_ip)  valid_ip "$val" || return 1 ;;
    max_size) [[ "$val" =~ ^[0-9]{1,5}$ ]] || return 1 ;;
    mode)     [ "$val" = "usb" ] || [ "$val" = "wifi" ] || return 1 ;;
    *)        return 1 ;;
  esac
  mkdir -p "$CONFIG_DIR"
  local cur newcfg
  cur=$(io_read "$CONFIG_FILE" 65536 2>/dev/null || true)
  if printf '%s\n' "$cur" | grep -qE "^${key}="; then
    newcfg=$(printf '%s\n' "$cur" | sed "s|^${key}=.*|${key}=${val}|")
  else
    newcfg=$(printf '%s\n%s=%s\n' "$cur" "$key" "$val")
  fi
  printf '%s' "$newcfg" | io_write "$CONFIG_FILE"
}

# ── device detection ────────────────────────────────────────────────────────────
# A network device shows up either as ip:port (after `adb connect`) or, when
# adb's own mDNS auto-connect picked up a paired phone, under its service name
# "adb-SERIAL-xxxx._adb-tls-connect._tcp". Everything else is USB.
is_net_serial() { case "$1" in *:*|*._tcp) return 0 ;; esac; return 1; }
connected_serials() {
  adbw devices 2>/dev/null | head -c 65536 | awk 'NR>1 && $2=="device" {print $1}' | grep -E '^[A-Za-z0-9._:/-]+$'
}
# IP address behind a network serial. A service name carries no address, and
# mDNS stops answering for a phone that is already connected, so ask the phone.
net_host() {
  case "$1" in
    *._tcp)
      # </dev/null: adb shell would otherwise eat the stdin of a caller's read loop.
      adbw -s "$1" shell ip -4 -o addr show scope global 2>/dev/null </dev/null | head -c 4096 | tr -d '\r' \
        | awk '{sub(/\/.*/, "", $4); if ($2 ~ /^wlan/) {print $4; f=1; exit} if (!a) a=$4} END {if (!f && a) print a}' \
        | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' ;;
    *:*) printf '%s' "${1%:*}" ;;
  esac
}
usb_device() {
  connected_serials | grep -v -E ':|\._tcp$' | head -1
}
wifi_device() {
  local all; all=$(connected_serials)
  { grep ':' <<< "$all"; grep -E '\._tcp$' <<< "$all"; } | head -1
}
# Serial of the connected WiFi device at this IP, whatever port or name it uses.
wifi_device_at() {
  local s all
  all=$(connected_serials)
  s=$(awk -v h="$1" 'index($1, h ":")==1 {print $1; exit}' <<< "$all")
  [ -n "$s" ] && { printf '%s' "$s"; return; }
  while read -r s; do
    case "$s" in *._tcp) [ "$(net_host "$s")" = "$1" ] && { printf '%s' "$s"; return; } ;; esac
  done <<< "$all"
}
# "NAME IP:PORT" lines for every mDNS service of this type on the network.
# Asks adb first; falls back to avahi-browse for an adb built without mDNS (or
# one that has not seen the service yet). Empty when nothing is advertised.
mdns_services() {
  local type="$1" out=""
  out=$(adbw mdns services 2>/dev/null | head -c 65536 \
    | awk -v t="$type" '$2==t {print $1, $3}')
  if [ -z "$out" ] && [ -z "${MDNS_ADB_ONLY:-}" ] && command -v avahi-browse >/dev/null 2>&1; then
    out=$(timeout 6 avahi-browse -rpt "$type" 2>/dev/null | head -c 65536 \
      | awk -F';' '$1=="=" && $3=="IPv4" {print $4, $8 ":" $9}' | sort -u)
  fi
  printf '%s\n' "$out" | grep -E '^[A-Za-z0-9._-]{1,64} ([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]{1,5}$'
}
# IP:PORT advertised over mDNS by Android's Wireless debugging (random TLS port)
# for this IP. Empty when nothing is advertised or no mDNS source is available.
tls_endpoint_at() {
  mdns_services _adb-tls-connect._tcp \
    | awk -v h="$1" 'index($2, h ":")==1 {print $2; exit}'
}
any_device() {
  local u w
  u=$(usb_device); [ -n "$u" ] && { printf '%s' "$u"; return; }
  w=$(wifi_device); [ -n "$w" ] && { printf '%s' "$w"; return; }
  printf ''
}

take_serial() {
  local serial=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --serial) serial="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '%s' "$serial"
}

emit_status_json() {
  local connected="$1" ip="$2" dev="$3" model="" battery="" w="" h=""
  [ -z "$dev" ] && dev="$ip"
  [ "$connected" = "wifi" ] && dev=$(wifi_target "$dev")
  if [ -n "$dev" ] && valid_serial "$dev"; then
    model=$(adbw -s "$dev" shell getprop ro.product.model 2>/dev/null | head -c 128 | tr -d '\r')
    battery=$(adbw -s "$dev" shell dumpsys battery 2>/dev/null | head -c 4096 | grep -i "level:" | grep -oE '[0-9]+' | head -1)
    local res
    res=$(adbw -s "$dev" shell wm size 2>/dev/null | head -c 4096 | grep -i "Physical size" | grep -oE '[0-9]+x[0-9]+' | head -1)
    w=$(printf '%s' "$res" | cut -d x -f1 | head -c 8)
    h=$(printf '%s' "$res" | cut -d x -f2 | head -c 8)
  fi
  printf '{"connected":%s,"ip":%s,"serial":%s,"model":%s,"battery":%s,"w":%s,"h":%s}' \
    "$(jstr "$connected")" "$(jstr "$ip")" "$(jstr "$dev")" "$(jstr "$model")" "$(jstr "$battery")" "$(jstr "$w")" "$(jstr "$h")"
}

cmd_status() {
  adbw start-server >/dev/null 2>&1
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local target="$serial"
  [ -z "$target" ] && target=$(any_device)
  [ -z "$target" ] && { printf '%s' '{"connected":"none","ip":"","model":"","battery":""}'; return; }
  local transport="usb" ip="$target" host
  if is_net_serial "$target"; then
    transport="wifi"
    host=$(net_host "$target")
    [ -n "$host" ] && ip="$host"
  fi
  emit_status_json "$transport" "$ip" "$target"
}

# Status of the WiFi phone at this IP, not whichever device status would pick
# (it prefers USB). Falls back to the general status when it is not connected.
wifi_status_at() {
  local s; s=$(wifi_device_at "$1")
  if [ -n "$s" ]; then cmd_status --serial "$s"; else cmd_status; fi
}

cmd_connect() {
  local mode="usb" ip=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --wifi) mode="wifi" ;;
      --ip)   ip="$2"; shift ;;
    esac
    shift
  done
  adbw start-server >/dev/null 2>&1

  if [ "$mode" = "wifi" ]; then
    [ -z "$ip" ] && ip=$(cfg_get wifi_ip "")
    [ -z "$ip" ] && { printf '%s' '{"connected":"none","error":"WiFi IP required"}'; return; }
    valid_ip "$ip" || { printf '%s' '{"connected":"none","error":"Invalid WiFi IP"}'; return; }
    cfg_set wifi_ip "$ip"
    local host="${ip%%:*}" target
    # Already connected at that address (e.g. through Wireless debugging)?
    target=$(wifi_device_at "$host")
    [ -n "$target" ] && { cmd_status --serial "$target"; return; }
    # Wireless debugging (Android 11+) listens on a random TLS port that the
    # phone advertises over mDNS. Prefer it; it never needs the plaintext 5555
    # listener, so do not fall through to the tcpip bootstrap if it refuses.
    case "$ip" in *:*) target="" ;; *) target=$(tls_endpoint_at "$host") ;; esac
    if [ -n "$target" ]; then
      if adbw connect "$target" 2>&1 | grep -qi connected; then
        wifi_status_at "$host"; return
      fi
      printf '%s' '{"connected":"none","needs_pairing":true,"error":"Phone found but not paired"}'
      return
    fi
    target=$(wifi_target "$ip")
    if adbw connect "$target" 2>&1 | grep -qi connected; then
      wifi_status_at "$host"; return
    fi
    # Only bootstrap the classic port over USB. A typed port is most likely a
    # Wireless debugging (TLS) port; tcpip would reopen it as plaintext.
    local u=""; [ "${target##*:}" = "$ADB_PORT" ] && u=$(usb_device)
    if [ -n "$u" ]; then
      adbw -s "$u" tcpip "$ADB_PORT" >/dev/null 2>&1
      sleep 2
      adbw connect "$target" >/dev/null 2>&1
    fi
    wifi_status_at "$host"; return
  fi

  local u; u=$(usb_device)
  [ -n "$u" ] && { cmd_status; return; }
  local w; w=$(wifi_device)
  [ -n "$w" ] && { cmd_status; return; }
  printf '%s' '{"connected":"none","error":"No USB device detected"}'
}

cmd_wake() {
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  [ -z "$dev" ] && { echo '{"ok":false}'; return; }
  adbw -s "$dev" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1
  echo '{"ok":true}'
}

cmd_disconnect() {
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  # One network device when asked for it; otherwise every network device.
  if [ -n "$serial" ] && is_net_serial "$serial"; then adbw disconnect "$serial" >/dev/null 2>&1
  else adbw disconnect >/dev/null 2>&1; fi
  if [ -f "$SCRCPY_PID_FILE" ]; then
    local pid
    pid=$(io_read "$SCRCPY_PID_FILE" 32 2>/dev/null | tr -d ' \n' | grep -E '^[0-9]+$')
    if [ -n "$pid" ] && [ -d "/proc/$pid" ] && [ "$(cat "/proc/$pid/comm" 2>/dev/null | tr -d '\n')" = "scrcpy" ]; then
      kill "$pid" 2>/dev/null || true
      sleep 0.3
      [ -d "/proc/$pid" ] && kill -9 "$pid" 2>/dev/null || true
    fi
    rm -f "$SCRCPY_PID_FILE"
  fi
  echo '{"ok":true}'
}

cmd_preview() {
  local out="$1"; shift
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  adbw start-server >/dev/null 2>&1
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  [ -z "$dev" ] && { echo '{"ok":false}'; exit 1; }
  local tmp
  tmp=$(adbw -s "$dev" exec-out screencap -p 2>/dev/null | head -c 20971520 | python3 "$IO" write-tmp "$out" --png-check)
  [ -z "$tmp" ] && { echo '{"ok":false}'; exit 1; }
  if [ -s "$out" ] && cmp -s "$tmp" "$out"; then
    rm -f "$tmp"
    echo '{"ok":true,"changed":false}'; exit 3
  fi
  mv -f "$tmp" "$out"
  echo '{"ok":true,"changed":true}'
}

cmd_input() {
  local key="$1"; shift
  [[ "$key" =~ ^[A-Za-z_]+$ ]] || { echo '{"ok":false}'; exit 1; }
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  [ -z "$dev" ] && { echo '{"ok":false}'; exit 1; }
  adbw -s "$dev" shell input keyevent "$key" >/dev/null 2>&1
  echo '{"ok":true}'
}

cmd_swipe() {
  local x1="$1" y1="$2" x2="$3" y2="$4" dur="$5"; shift 5
  for n in "$x1" "$y1" "$x2" "$y2" "$dur"; do
    [[ "$n" =~ ^-?[0-9]+$ ]] || { echo '{"ok":false}'; exit 1; }
  done
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  [ -z "$dev" ] && { echo '{"ok":false}'; exit 1; }
  adbw -s "$dev" shell input swipe "$x1" "$y1" "$x2" "$y2" "$dur" >/dev/null 2>&1
  echo '{"ok":true}'
}

cmd_save() {
  local dest="${1:-$HOME/Pictures/omadroid-$(date +%Y%m%d-%H%M%S).png}"
  [ -f "$PREVIEW_FILE" ] || { echo '{"ok":false,"error":"no preview yet"}'; exit 1; }
  mkdir -p "$(dirname "$dest")"
  cp "$PREVIEW_FILE" "$dest"
  command -v notify-send >/dev/null 2>&1 && notify-send "Omadroid" "Screenshot saved to $dest"
  echo "{\"ok\":true,\"path\":$(jstr "$dest")}"
}

cmd_open() {
  local mode="usb" ip="" max="1080" serial=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --wifi) mode="wifi" ;;
      --ip)   ip="$2"; shift ;;
      --max-size) max="$2"; shift ;;
      --serial) serial="$2"; shift ;;
    esac
    shift
  done
  serial=$(coerce_serial "$serial")
  [[ "$max" =~ ^[0-9]{1,4}$ ]] || max=1080
  [ -z "$ip" ] && ip=$(cfg_get wifi_ip "")

  if [ -n "$serial" ]; then
    local args=("-s" "$serial" "--video-bit-rate" "16M" "--max-fps" "60" "--window-title" "Omadroid")
    [ "$max" != "0" ] && args+=("--max-size" "$max")
    [ -n "${SCRCPY_OPTS:-}" ] && args+=($SCRCPY_OPTS)
    setsid scrcpy "${args[@]}" >/dev/null 2>&1 &
    printf '%s' "$!" | io_write "$SCRCPY_PID_FILE"
    echo '{"launched":true}'; return
  fi

  local u; u=$(usb_device)
  local w; w=$(wifi_device)
  local args=("--video-bit-rate" "16M" "--max-fps" "60" "--window-title" "Omadroid")
  [ "$max" != "0" ] && args+=("--max-size" "$max")
  [ -n "${SCRCPY_OPTS:-}" ] && args+=($SCRCPY_OPTS)
  if { [ "$mode" != "wifi" ] || [ -z "$w" ]; } && [ -n "$u" ]; then
    args=("-s" "$u" "${args[@]}")
    setsid scrcpy "${args[@]}" >/dev/null 2>&1 &
    printf '%s' "$!" | io_write "$SCRCPY_PID_FILE"
    echo '{"launched":true}'; return
  fi
  if [ -n "$w" ]; then
    args=("-s" "$w" "${args[@]}")
    setsid scrcpy "${args[@]}" >/dev/null 2>&1 &
    printf '%s' "$!" | io_write "$SCRCPY_PID_FILE"
    echo '{"launched":true}'; return
  fi
  if [ "$mode" = "wifi" ] && [ -n "$ip" ] && valid_ip "$ip"; then
    args+=("--tcpip=$(wifi_target "$ip")")
    setsid scrcpy "${args[@]}" >/dev/null 2>&1 &
    printf '%s' "$!" | io_write "$SCRCPY_PID_FILE"
    echo '{"launched":true}'; return
  fi
  echo '{"error":"No device detected (connect USB or set WiFi IP)"}'
  exit 1
}

# Connected devices, one per line: SERIAL|TRANSPORT|MODEL|HOST (HOST only for
# network devices). TRANSPORT is usb, wifi, or dup for the second listing of a
# phone that is already there as ip:port.
device_lines() {
  local raw line serial transport model host
  raw=$(adbw devices -l 2>/dev/null | head -c 65536 | awk 'NR>1 && $2=="device"')
  while read -r line; do
    [ -z "$line" ] && continue
    serial=$(printf '%s' "$line" | awk '{print $1}')
    valid_serial "$serial" || continue
    transport="usb"; host=""
    if is_net_serial "$serial"; then
      transport="wifi"
      host=$(net_host "$serial")
      # The same phone can be listed twice: once as ip:port and once under its
      # mDNS service name. Keep the ip:port entry.
      case "$serial" in *._tcp)
        [ -n "$host" ] && awk -v h="$host" 'index($1, h ":")==1 {f=1} END {exit !f}' <<< "$raw" && transport="dup" ;;
      esac
    fi
    model=$(printf '%s' "$line" | grep -oE 'model:[^ ]+' | head -1 | sed 's/model://' | tr -cd 'A-Za-z0-9._-' | head -c 64)
    printf '%s|%s|%s|%s\n' "$serial" "$transport" "$model" "$host"
  done <<< "$raw"
}

cmd_devices() {
  adbw start-server >/dev/null 2>&1
  local out="[" first=1 serial transport model host
  while IFS='|' read -r serial transport model host; do
    [ -z "$serial" ] || [ "$transport" = "dup" ] && continue
    [ "$first" -eq 0 ] && out="$out,"
    first=0
    out="$out{\"serial\":$(jstr "$serial"),\"transport\":$(jstr "$transport"),\"name\":$(jstr "$model"),\"host\":$(jstr "$host")}"
  done < <(device_lines)
  printf '%s]' "$out"
}

# ── network device list ──────────────────────────────────────────────────────
# mDNS instance name -> the device's own serial: "adb-SERIAL-xxxxxx" for
# Wireless debugging, "adb-SERIAL" for the classic plain-TCP service.
mdns_id() {
  local id="${1#adb-}"
  [ "$2" = "tls" ] && id="${id%-*}"
  printf '%s' "$id"
}
known_name() {
  [ -n "$2" ] && awk -F= -v k="$2" '$1==k {print $2; exit}' <<< "$1"
}

# Every network device worth showing: the ones adb is connected to, plus every
# advertisement on the network — Wireless debugging (_adb-tls-connect._tcp, TLS)
# and classic adb over TCP (_adb._tcp, unencrypted). Nothing is filtered out.
#   {serial, endpoint, host, name, connected, secure}
# serial is empty for a device that is only advertised.
cmd_netlist() {
  adbw start-server >/dev/null 2>&1
  local tls plain names newnames out="[" first=1
  local serial transport model host ep secure name id mname
  # This runs every few seconds while the panel is open. When adb's own mDNS
  # works, an empty answer means "nothing advertised" (connected phones go
  # quiet), so do not spend avahi's multi-second browse on it.
  local MDNS_ADB_ONLY=""
  adbw mdns check 2>/dev/null | head -c 4096 | grep -qi 'mdns daemon version' && MDNS_ADB_ONLY=1
  tls=$(mdns_services _adb-tls-connect._tcp)
  plain=$(mdns_services _adb._tcp)
  names=$(io_read "$NAMES_FILE" 65536 2>/dev/null | grep -E '^[A-Za-z0-9._-]{1,64}=[A-Za-z0-9._-]{1,64}$' || true)
  newnames="$names"
  local hosts=" " eps=" " lines
  lines=$(device_lines)

  while IFS='|' read -r serial transport model host; do
    [ "$transport" = "wifi" ] || continue
    ep="$serial"; secure="true"; id=""
    case "$serial" in
      *._tcp)
        mname="${serial%%._*}"
        case "$serial" in
          *._adb._tcp) secure="false"; id=$(mdns_id "$mname" plain)
                       ep=$(awk -v n="$mname" '$1==n {print $2; exit}' <<< "$plain") ;;
          *)           id=$(mdns_id "$mname" tls)
                       ep=$(awk -v n="$mname" '$1==n {print $2; exit}' <<< "$tls") ;;
        esac
        [ -z "$ep" ] && ep="$host" ;;
      *)
        mname=$(awk -v e="$serial" '$2==e {print $1; exit}' <<< "$tls")
        if [ -n "$mname" ]; then id=$(mdns_id "$mname" tls)
        else
          mname=$(awk -v e="$serial" '$2==e {print $1; exit}' <<< "$plain")
          if [ -n "$mname" ]; then secure="false"; id=$(mdns_id "$mname" plain)
          elif [ "${serial##*:}" = "$ADB_PORT" ]; then secure="false"; fi
        fi
        # mDNS goes quiet for a connected phone; its second listing still
        # carries the name, and failing that the phone knows its own serial.
        [ -z "$id" ] && id=$(awk -F'|' -v h="$host" '$2=="dup" && $4==h {sub(/\._.*/, "", $1); sub(/^adb-/, "", $1); sub(/-[^-]*$/, "", $1); print $1; exit}' <<< "$lines")
        [ -z "$id" ] && id=$(adbw -s "$serial" shell getprop ro.serialno 2>/dev/null </dev/null | head -c 128 | tr -cd 'A-Za-z0-9._-' | head -c 64) ;;
    esac
    if [ -n "$id" ] && [ -n "$model" ] && [ "$(known_name "$newnames" "$id")" != "$model" ]; then
      newnames=$(printf '%s\n%s=%s' "$(grep -v -E "^${id//./\\.}=" <<< "$newnames")" "$id" "$model" | grep -v '^$')
    fi
    name="$model"; [ -z "$name" ] && name="${id:-$serial}"
    [ -n "$host" ] && [ "$secure" = "true" ] && hosts="$hosts$host "
    eps="$eps$ep "
    [ "$first" -eq 0 ] && out="$out,"
    first=0
    out="$out{\"serial\":$(jstr "$serial"),\"endpoint\":$(jstr "$ep"),\"host\":$(jstr "$host"),\"name\":$(jstr "$name"),\"connected\":true,\"secure\":$secure}"
  done <<< "$lines"

  local kind list
  for kind in tls plain; do
    list="$tls"; secure="true"
    [ "$kind" = "plain" ] && { list="$plain"; secure="false"; }
    while read -r mname ep; do
      [ -z "$mname" ] && continue
      host="${ep%:*}"
      case "$eps" in *" $ep "*) continue ;; esac
      # A connected Wireless debugging device re-advertises under the same host.
      [ "$kind" = "tls" ] && case "$hosts" in *" $host "*) continue ;; esac
      id=$(mdns_id "$mname" "$kind")
      name=$(known_name "$newnames" "$id"); [ -z "$name" ] && name="$id"
      eps="$eps$ep "
      [ "$first" -eq 0 ] && out="$out,"
      first=0
      out="$out{\"serial\":\"\",\"endpoint\":$(jstr "$ep"),\"host\":$(jstr "$host"),\"name\":$(jstr "$name"),\"connected\":false,\"secure\":$secure}"
    done <<< "$list"
  done

  if [ "$newnames" != "$names" ]; then
    mkdir -p "$CONFIG_DIR"
    printf '%s\n' "$newnames" | tail -n 200 | io_write "$NAMES_FILE"
  fi
  printf '%s]' "$out"
}

# connect-net IP:PORT — connect to exactly this endpoint (a row of the network
# list, or a typed address with a port). Never touches USB and never opens a
# port on the device. Prints the status JSON plus saved_ip (what was remembered
# as the WiFi device), or connected:none with an error.
cmd_connect_net() {
  local ep="${1:-}" host out state="" tlsep save
  valid_ip "$ep" && case "$ep" in *:*) true ;; *) false ;; esac \
    || { printf '%s' '{"connected":"none","error":"Address must be ip:port"}'; return; }
  adbw start-server >/dev/null 2>&1
  host="${ep%%:*}"
  tlsep=$(tls_endpoint_at "$host")
  out=$(adbw connect "$ep" 2>&1 | head -c 4096)
  if grep -qi 'connected to' <<< "$out"; then
    for _ in 1 2 3 4 5 6; do
      state=$(adbw devices 2>/dev/null | head -c 65536 | awk -v e="$ep" '$1==e {print $2; exit}')
      [ "$state" = "device" ] && break
      sleep 0.5
    done
  fi
  if [ "$state" = "device" ]; then
    save="$ep"; [ "$tlsep" = "$ep" ] && save="$host"
    cfg_set wifi_ip "$save"
    cfg_set mode wifi
    out=$(cmd_status --serial "$ep")
    printf '{"saved_ip":%s,%s' "$(jstr "$save")" "${out#\{}"
    return
  fi
  if [ "$state" = "unauthorized" ]; then
    printf '%s' '{"connected":"none","error":"Accept the “Allow USB debugging?” prompt on the device, then try again"}'
  elif [ "$tlsep" = "$ep" ]; then
    printf '%s' '{"connected":"none","needs_pairing":true,"error":"Device found but not paired"}'
  else
    printf '%s' '{"connected":"none","error":"Could not connect"}'
  fi
}

# ── Wireless debugging pairing (Android 11+) ─────────────────────────────────
# JSON array of {name, endpoint} for one mDNS service type.
services_json() {
  local out="[" first=1 name ep
  while read -r name ep; do
    [ -z "$name" ] && continue
    [ "$first" -eq 0 ] && out="$out,"
    first=0
    out="$out{\"name\":$(jstr "$name"),\"endpoint\":$(jstr "$ep")}"
  done < <(mdns_services "$1")
  printf '%s]' "$out"
}

# What the pairing guide needs to know: which mDNS source works, whether a QR
# can be drawn, which phones have Wireless debugging on ("connect") and which
# have a pairing screen open ("pairing").
cmd_discover() {
  adbw start-server >/dev/null 2>&1
  local mdns="none" qr="false"
  if adbw mdns check 2>/dev/null | head -c 4096 | grep -qi 'mdns daemon version'; then mdns="adb"
  elif command -v avahi-browse >/dev/null 2>&1; then mdns="avahi"; fi
  command -v qrencode >/dev/null 2>&1 && qr="true"
  printf '{"mdns":%s,"qrencode":%s,"connect":%s,"pairing":%s}' \
    "$(jstr "$mdns")" "$qr" \
    "$(services_json _adb-tls-connect._tcp)" "$(services_json _adb-tls-pairing._tcp)"
}

# Pair with the phone's pairing service. The secret (six-digit code or QR
# password) is fed to adb on stdin so it never shows up in a process list.
PAIR_OUT=""
do_pair() {
  local ep="$1" secret="$2"
  PAIR_OUT=$(printf '%s\n' "$secret" | timeout 30 adb pair "$ep" 2>&1 | head -c 4096 | tr -d '\r')
  grep -q 'Successfully paired' <<< "$PAIR_OUT"
}

# After a successful pairing: connect over the phone's Wireless debugging port,
# remember it as the WiFi phone, and print the status JSON (plus paired:true).
# adb may connect on its own once paired, so look for that before dialling.
after_pair() {
  local host="$1" extra="${2:-}" target="" ep s
  for _ in 1 2 3 4 5 6; do
    target=$(wifi_device_at "$host")
    [ -n "$target" ] && break
    ep=$(tls_endpoint_at "$host")
    [ -n "$ep" ] && adbw connect "$ep" >/dev/null 2>&1
    target=$(wifi_device_at "$host")
    [ -n "$target" ] && break
    sleep 2
  done
  cfg_set wifi_ip "$host"
  cfg_set mode wifi
  if [ -z "$target" ]; then
    printf '{%s"paired":true,"connected":"none","ip":%s,"error":"Paired, but could not connect yet — press Connect"}\n' "$extra" "$(jstr "$host")"
    return
  fi
  s=$(cmd_status --serial "$target")
  printf '{%s"paired":true,%s\n' "$extra" "${s#\{}"
}

pair_error() {
  local extra="${1:-}" msg="Pairing failed"
  case "$PAIR_OUT" in
    *"Wrong password"*|*"wrong password"*) msg="Wrong pairing code — check the phone and try again" ;;
    *"protocol fault"*|*"Unable to start pairing client"*|*"refused"*|*"failed to connect"*) msg="The phone's pairing screen is closed — open it again" ;;
  esac
  printf '{%s"paired":false,"connected":"none","error":%s}\n' "$extra" "$(jstr "$msg")"
}

# pair-code IP:PORT   (six-digit code on stdin)
cmd_pair_code() {
  local ep="${1:-}" code=""
  valid_ip "$ep" && case "$ep" in *:*) true ;; *) false ;; esac \
    || { printf '%s\n' '{"paired":false,"connected":"none","error":"Pairing address must be ip:port"}'; return; }
  IFS= read -r -n 16 code || true
  [[ "$code" =~ ^[0-9]{6}$ ]] \
    || { printf '%s\n' '{"paired":false,"connected":"none","error":"The pairing code is six digits"}'; return; }
  adbw start-server >/dev/null 2>&1
  if do_pair "$ep" "$code"; then after_pair "${ep%%:*}"; else pair_error; fi
}

rand_token() { LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$1"; }

# pair-qr: prints one JSON object per line as the pairing progresses.
#   {"state":"qr","rows":[...]}   the QR to show, as rows of 0/1 modules
#   {"state":"found",...}         the phone scanned it and opened its pairing port
#   {"state":"done",...}          final result, same fields as pair-code
#   {"state":"timeout"}           nobody scanned it in time
# The QR carries a one-off service name and password; the phone then advertises
# a pairing service under that name, which is how we know where to pair. Both
# live only in this process — never on disk and never in argv.
cmd_pair_qr() {
  command -v qrencode >/dev/null 2>&1 \
    || { printf '%s\n' '{"state":"done","paired":false,"connected":"none","error":"qrencode is not installed"}'; return; }
  adbw start-server >/dev/null 2>&1
  local name pass ascii line row col rows="" first=1
  name="omadroid-$(rand_token 8)"
  pass=$(rand_token 12)
  [ ${#name} -eq 17 ] && [ ${#pass} -eq 12 ] \
    || { printf '%s\n' '{"state":"done","paired":false,"connected":"none","error":"Could not generate a pairing secret"}'; return; }
  # ASCII output uses two characters per module; collapse each pair to 0/1.
  ascii=$(printf 'WIFI:T:ADB;S:%s;P:%s;;' "$name" "$pass" | qrencode --type ASCII --margin 4 --output - 2>/dev/null)
  [ -n "$ascii" ] \
    || { printf '%s\n' '{"state":"done","paired":false,"connected":"none","error":"Could not generate the QR code"}'; return; }
  while IFS= read -r line; do
    row=""
    for ((col = 0; col < ${#line}; col += 2)); do
      [[ ${line:col:2} == *#* ]] && row+="1" || row+="0"
    done
    [ "$first" -eq 0 ] && rows+=","
    first=0
    rows+="\"$row\""
  done <<< "$ascii"
  printf '{"state":"qr","rows":[%s]}\n' "$rows"

  local ep="" deadline=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$deadline" ]; do
    ep=$(mdns_services _adb-tls-pairing._tcp | awk -v n="$name" '$1==n {print $2; exit}')
    [ -n "$ep" ] && break
    sleep 2
  done
  [ -z "$ep" ] && { printf '%s\n' '{"state":"timeout"}'; return; }
  printf '{"state":"found","endpoint":%s}\n' "$(jstr "$ep")"
  if do_pair "$ep" "$pass"; then after_pair "${ep%%:*}" '"state":"done",'; else pair_error '"state":"done",'; fi
}

cmd_config() {
  local sub="$1"; shift
  case "$sub" in
    dump)
      {
        echo "wifi_ip=$(cfg_get wifi_ip "")"
        echo "max_size=$(cfg_get max_size 1080)"
        echo "mode=$(cfg_get mode usb)"
      }
      ;;
    set)
      local key="$1" val="$2"
      cfg_set "$key" "$val" || { echo "invalid config"; exit 1; }
      ;;
  esac
}

cmd_brightness() {
  local action="${1:-up}" setval="${2:-}" serial
  serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  [ -z "$dev" ] && { echo '{"ok":false}'; exit 1; }
  local cur new
  cur=$(adbw -s "$dev" shell settings get system screen_brightness 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[0-9]+' | head -1)
  cur=${cur:-128}
  new=$cur
  case "$action" in
    up)   new=$((cur + 25)) ;;
    down) new=$((cur - 25)) ;;
    set)  new=${setval:-$cur} ;;
    *)    new=$cur ;;
  esac
  [[ "$new" =~ ^[0-9]+$ ]] || new=128
  [ "$new" -lt 5 ] && new=5
  [ "$new" -gt 255 ] && new=255
  adbw -s "$dev" shell settings put system screen_brightness "$new" >/dev/null 2>&1
  echo "{\"level\":$new}"
}

cmd_sysinfo() {
  adbw start-server >/dev/null 2>&1
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  if [ -z "$dev" ]; then
    printf '%s' '{"ram_used":0,"ram_total":0,"cpu_load":0,"storage_free":0,"storage_total":0,"ssid":"","rssi":""}'
    return
  fi
  local out ram_total ram_avail ram_used_gb ram_total_gb cpu_load ssid rssi diskline storage_free_k storage_total_k
  out=$(adbw -s "$dev" shell "echo MEM; grep -E '^MemTotal|^MemAvailable' /proc/meminfo; echo LOAD; cat /proc/loadavg; echo CPU; top -n 1 2>/dev/null | grep -E '[0-9]+%cpu'; echo DISK; dumpsys diskstats 2>/dev/null | grep -i 'Data-Free:'; echo WIFI; dumpsys wifi 2>/dev/null | grep -E 'SSID:'" 2>/dev/null | head -c 65536 | tr -d '\r')

  ram_total=$(printf '%s' "$out" | awk '/^MEM$/{f=1;next} f&&/MemTotal/{print $2;f=0}')
  ram_avail=$(printf '%s' "$out" | awk '/^MEM$/{f=1;next} f&&/MemAvailable/{print $2}')
  diskline=$(printf '%s' "$out" | awk '/^DISK$/{f=1;next} f{print;f=0}')
  storage_free_k=$(printf '%s' "$diskline" | sed -n 's/.*Data-Free:[[:space:]]*\([0-9]*\)K.*/\1/p')
  storage_total_k=$(printf '%s' "$diskline" | sed -n 's/.*\/[[:space:]]*\([0-9]*\)K.*/\1/p')

  ram_total_gb=$(awk -v t="$ram_total" 'BEGIN{printf "%.1f", t/1048576}')
  ram_used_gb=$(awk -v t="$ram_total" -v a="$ram_avail" 'BEGIN{printf "%.1f", (t-a)/1048576}')
  cpu_load=$(printf '%s' "$out" | awk '/^CPU$/{f=1;next} f&&/%cpu/{match($0,/([0-9]+)%cpu/,a); mt=a[1]; match($0,/([0-9]+)%idle/,b); id=b[1]; if(mt>0) printf "%d", (mt-id)*100/mt+0.5; f=0}')
  storage_free_gb=$(awk -v f="$storage_free_k" 'BEGIN{printf "%.1f", f/1048576}')
  storage_total_gb=$(awk -v f="$storage_total_k" 'BEGIN{printf "%.1f", f/1048576}')

  ssid=$(printf '%s' "$out" | sed -n 's/.*SSID:[[:space:]]*"\([^"]*\)".*/\1/p' | head -c 64 | head -1)
  rssi=$(printf '%s' "$out" | grep -oE 'mRssi=-?[0-9]+' | head -1 | sed 's/mRssi=//' | head -c 8)

  printf '{"ram_used":%s,"ram_total":%s,"cpu_load":%s,"storage_free":%s,"storage_total":%s,"ssid":%s,"rssi":%s}' \
    "$(jstr "$ram_used_gb")" "$(jstr "$ram_total_gb")" "$(jstr "$cpu_load")" "$(jstr "$storage_free_gb")" "$(jstr "$storage_total_gb")" "$(jstr "$ssid")" "$(jstr "$rssi")"
}

cmd_toggles() {
  adbw start-server >/dev/null 2>&1
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  if [ -z "$dev" ]; then
    printf '%s' '{"wifi":false,"bt":false,"data":false,"airplane":false}'
    return
  fi
  local wifi bt data airplane
  wifi=$(adbw -s "$dev" shell settings get global wifi_on 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
  bt=$(adbw -s "$dev" shell settings get global bluetooth_on 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
  data=$(adbw -s "$dev" shell settings get global mobile_data 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
  airplane=$(adbw -s "$dev" shell settings get global airplane_mode_on 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
  [ -z "$wifi" ] && wifi=0
  [ -z "$bt" ] && bt=0
  [ -z "$data" ] && data=0
  [ -z "$airplane" ] && airplane=0
  printf '{"wifi":%s,"bt":%s,"data":%s,"airplane":%s}' \
    "$([ "$wifi" = "1" ] && echo true || echo false)" \
    "$([ "$bt" = "1" ] && echo true || echo false)" \
    "$([ "$data" = "1" ] && echo true || echo false)" \
    "$([ "$airplane" = "1" ] && echo true || echo false)"
}

cmd_toggle() {
  local what="$1"; shift
  case "$what" in
    wifi|bt|data|airplane) ;;
    *) printf '%s' '{"ok":false,"error":"unknown toggle"}'; exit 1 ;;
  esac
  adbw start-server >/dev/null 2>&1
  local serial; serial=$(coerce_serial "$(take_serial "$@")")
  local dev="$serial"; [ -z "$dev" ] && dev=$(any_device)
  [ -z "$dev" ] && { printf '%s' '{"ok":false}'; exit 1; }
  local s
  case "$what" in
    wifi)
      s=$(adbw -s "$dev" shell settings get global wifi_on 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
      if [ "$s" = "1" ]; then adbw -s "$dev" shell svc wifi disable >/dev/null 2>&1
      else adbw -s "$dev" shell svc wifi enable >/dev/null 2>&1; fi ;;
    bt)
      s=$(adbw -s "$dev" shell settings get global bluetooth_on 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
      if [ "$s" = "1" ]; then adbw -s "$dev" shell svc bluetooth disable >/dev/null 2>&1
      else adbw -s "$dev" shell svc bluetooth enable >/dev/null 2>&1; fi ;;
    data)
      s=$(adbw -s "$dev" shell settings get global mobile_data 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
      if [ "$s" = "1" ]; then adbw -s "$dev" shell svc data disable >/dev/null 2>&1
      else adbw -s "$dev" shell svc data enable >/dev/null 2>&1; fi ;;
    airplane)
      s=$(adbw -s "$dev" shell settings get global airplane_mode_on 2>/dev/null | head -c 16 | tr -d '\r' | grep -oE '[01]' | head -1)
      if [ "$s" = "1" ]; then
        adbw -s "$dev" shell settings put global airplane_mode_on 0 >/dev/null 2>&1
        adbw -s "$dev" shell am broadcast -a android.intent.action.AIRPLANE_MODE --ez state false >/dev/null 2>&1
      else
        adbw -s "$dev" shell settings put global airplane_mode_on 1 >/dev/null 2>&1
        adbw -s "$dev" shell am broadcast -a android.intent.action.AIRPLANE_MODE --ez state true >/dev/null 2>&1
      fi ;;
  esac
  cmd_toggles --serial "$dev"
}

case "${1:-status}" in
  status)     shift; cmd_status "$@" ;;
  connect)    shift; cmd_connect "$@" ;;
  wake)       shift; cmd_wake "$@" ;;
  disconnect) shift; cmd_disconnect "$@" ;;
  open)       shift; cmd_open "$@" ;;
  preview)    shift; cmd_preview "$@" ;;
  devices)    cmd_devices ;;
  netlist)    cmd_netlist ;;
  connect-net) shift; cmd_connect_net "$@" ;;
  input)      shift; cmd_input "$@" ;;
  swipe)      shift; cmd_swipe "$@" ;;
  save)       shift; cmd_save "$@" ;;
  brightness) shift; cmd_brightness "$@" ;;
  sysinfo)    shift; cmd_sysinfo "$@" ;;
  toggles)    shift; cmd_toggles "$@" ;;
  toggle)     shift; cmd_toggle "$@" ;;
  config)     shift; cmd_config "$@" ;;
  discover)   cmd_discover ;;
  pair-code)  shift; cmd_pair_code "$@" ;;
  pair-qr)    cmd_pair_qr ;;
  *)         echo '{"error":"unknown command"}'; exit 1 ;;
esac
