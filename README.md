# 📱 Omadroid

An [Omarchy](https://omarchy.org) plugin to view and control an Android phone
right from the bar, using **scrcpy** and **ADB**.

The widget shows a 📱 icon in the bar. Clicking it opens a panel
organized in native Omarchy sections. The header carries a GitHub
mark linking to the [plugin repository](https://github.com/tug-benson/omadroid).

- **CONNECTION** (top of the panel) — USB / WiFi segmented pill with a
  sliding cursor and, on the same row, the active USB device (in USB mode,
  click to cycle through devices) or the network device button (in WiFi
  mode). The button shows the active device and how many devices are on
  the network; click it to open the list, then click a device to connect
  to it. Below the list are an **Other address** field (IP or IP:port) and
  **Pair device…**.
- **Hero card** — phone mock with a softly pulsing halo (green = USB,
  orange = WiFi, red = disconnected), device model, status, four slim
  BAT / RAM / CPU / DISK gauges (turn red when critical), a row of 8
  mini glyph keys (Connect ⇄ Disconnect, Wake, Back, Home, Recents,
  Power, Volume down/up), and four mini WiFi / BT / Data / Airplane
  tiles stacked on the right.
  **Click the phone mock (left side of the hero) to open
  the interactive scrcpy window — it is the Open screen button.**
- **Slim ▶ Open screen** CTA that launches the interactive scrcpy
  window (1080p equivalent; quality is fixed to keep the panel compact —
  override `max_size` in `~/.config/omarchy/omadroid.conf` if needed).
- **PREVIEW** (collapsible, closed by default) — a read-only
  auto-refreshing screenshot of the phone (rotate / expand /
  brightness / save-snapshot actions, revealed on hover). All
  interaction happens in the scrcpy window.
The last used WiFi device and mode are remembered between sessions.

> Unlocking the screen is done physically (fingerprint / PIN) on the device.
> The **Wake** button turns the screen on so the preview shows up.

![Omadroid panel](preview.png)

---

## 🔒 Security

- **USB is the default transport** (most secure — no network traffic).
- **WiFi is opt-in** and must be enabled manually in the panel. With Android's
  **Wireless debugging** (Android 11+) the link is TLS on a random port that the
  plugin discovers over mDNS; nothing is left listening when you turn it off.
  The classic `adb tcpip 5555` path is plaintext and stays open on every network
  the phone joins until it reboots. Prefer Wireless debugging where available.
- **No network server.** The plugin does not bind any HTTP/TCP listener; the
  preview is a local screenshot file read from a private per-user directory. The
  previous HLS live-streaming feature has been removed.
- **Private runtime state.** All state, config and the preview image are written
  to `$XDG_RUNTIME_DIR/omadroid`, created as a `0700` directory owned by the user
  (ownership/permissions/non-symlink verified at runtime; no `/tmp` fallback and
  no predictable world-writable path).
- **Descriptor-based, fsynced writes.** All file output goes through a small helper
  (`scripts/omadroid-io.py`) that writes to an `O_EXCL`/`O_NOFOLLOW` `0600` temp
  file, `fsync`s it, and atomically `rename`s it into place. Read paths are opened
  with `O_NOFOLLOW` and bounded to a fixed byte ceiling; the config file is read and
  parsed the same way (no `sed -i` / append / raw redirection).
- **No re-reading of mutable state from disk in the UI.** The panel reads command
  output directly from each `Process`'s stdout (`StdioCollector`) rather than
  `FileView`-watching state files, so a predictable path can never be swapped under
  it to inject data.
- **Only our own scrcpy is killed.** The launched scrcpy is tracked by PID (written
  via the fsynced helper). Disconnect kills exactly that child — after verifying
  `/proc/<pid>/comm` is `scrcpy` — instead of a blind `pkill -x scrcpy` that could
  hit unrelated instances.
- **Pairing secrets stay out of sight.** The six-digit pairing code and the
  one-off QR password are passed to `adb pair` on stdin, never as command-line
  arguments, and are never written to disk. A QR code that is closed or times
  out (two minutes) can no longer pair.
- **Input validation.** Device serials, WiFi IPs, ports, key names and swipe
  coordinates are validated against strict formats before being passed to `adb`.
  Device-supplied strings (model, SSID, RSSI, …) are length-capped and JSON-escaped.
- **Bounded operations.** Every `adb` invocation runs under a timeout, and large
  command output/streams are capped (`head -c`). The preview PNG is captured into a
  bounded temp file and validated (magic bytes + size) before it replaces the
  displayed image.

---

## 🛠️ Dependencies (prerequisites)

| Tool | Install (Arch / Omarchy) |
|------|--------------------------|
| `adb` | `sudo pacman -S android-tools` |
| `scrcpy` | `sudo pacman -S scrcpy` |

**On the phone:**
- Enable **Developer options** (Settings → About phone → tap *Build number* 7 times).
- Enable **USB debugging** (Settings → Developer options) for USB mode, or
  **Wireless debugging** (Android 11+) for WiFi mode. ADB/scrcpy cannot talk to
  the phone without one of them.
- Accept the ADB authorization prompt on first USB connection.

**WiFi mode (optional):**
- The phone and the computer must be on the **same Wi-Fi network**.
- Use a **stable IP** (static lease or DHCP reservation) so the IP does not
  change between sessions. If it changes, pick the phone from the device
  list again.

*Wireless debugging (Android 11+, recommended):*
- Pair once from the panel: pick **WiFi**, open the device list, click
  **Pair device…** and follow the three steps. You can either scan a **QR code** with the phone
  (Wireless debugging → *Pair device with QR code*) or type the six-digit
  **pairing code** it shows (*Pair device with pairing code*). The panel finds
  the phone and its pairing port by itself, connects when pairing succeeds,
  and remembers the phone's IP. No USB cable and no terminal needed.
- Afterwards the phone appears in the device list whenever Wireless debugging
  is on: click it to connect. The phone advertises its current debugging port
  over mDNS, so you never need to type the port (it changes every time
  Wireless debugging is switched on). Opening the panel reconnects to the
  phone used last.
- Discovery uses `adb`'s own mDNS (`adb mdns check`) and falls back to
  `avahi-browse`. It needs a network that lets devices see each other: guest
  and "client isolation" Wi-Fi networks block it. In that case use the pairing
  code and type the *IP address & Port* from the phone's pairing screen into
  the guide, and type `ip:port` in the **Other address** field of the device
  list to connect.
- The QR option needs `qrencode` (part of the Omarchy base install).
- If the panel says **Phone found but not paired**, the phone has forgotten
  this computer: pair again (clicking such a phone in the device list opens
  the pairing guide). To stop that happening after a week without
  contact, enable Developer options → **Disable adb authorization timeout**.

*Classic ADB over TCP (any Android, less secure):*
- For the **first** WiFi connection, keep the phone plugged in over USB and
  type the phone's IP (no port) in the **Other address** field: the plugin
  enables ADB-over-TCP (`adb tcpip 5555`) through the USB link, then
  switches to WiFi. After that you can unplug and reconnect over WiFi using
  only the phone IP. Such devices are marked **unencrypted** in the list.

**Quality (optional):** Omadroid already launches scrcpy with good defaults
(`--max-size 1080 --video-bit-rate 16M --max-fps 60`). To override or add
scrcpy flags, export `SCRCPY_OPTS` in your shell. The plugin appends it to the
command it builds.

```sh
# bash  → add to ~/.bashrc
# zsh   → add to ~/.zshrc
export SCRCPY_OPTS="--max-fps 60 --video-bit-rate 8M"
```

> Note: the variable above only reaches the plugin if it is exported in the
> session that starts Omarchy (your shell rc, or the environment of your
> display manager / WM). Since Omadroid already ships sensible quality defaults,
> this is optional.

---

## 🚀 Install

```sh
omarchy plugin add https://github.com/tug-benson/omadroid.git --enable
```

The widget appears in the `right` section of the bar (move it with
`omarchy bar move com.github.tug-benson.omadroid --section <left|center|right>`).

---

## 💡 Usage

1. Plug the phone in over USB and accept the ADB authorization.
2. Click the 📱 icon → the panel shows the phone status.
3. Click the **phone mock** (left side of the hero card) to launch
   the interactive scrcpy window — it acts as the Open screen button
   (hover shows a tooltip).
4. Unlock the phone physically, then use it like a window.

**WiFi mode (optional):** in the panel, pick **WiFi**, open the device list and
click your phone. The first time, pair it with **Pair device…** (Wireless
debugging, Android 11+); for classic ADB over TCP, plug the phone in over USB
and type its IP in **Other address** instead. See WiFi mode under
Dependencies.

---

## ⌨️ Keyboard shortcut (open screen directly)

The plugin can open the scrcpy window straight from a keybinding. Add it to
your Hyprland Lua config (`~/.config/hypr/bindings.lua`):

```lua
-- Free the combo used by the ChatGPT plugin, then bind it to Omadroid
hl.unbind("SUPER + SHIFT + A")
o.bind("SUPER + SHIFT + A", "Omadroid (open screen)", "$HOME/.config/omarchy/plugins/com.github.tug-benson.omadroid/scripts/omadroid.sh open")
```

`open` auto-detects the transport: it uses a plugged-in USB device, or falls
back to the saved WiFi IP. Set `SCRCPY_OPTS` (see Quality above) in the session
that starts Omarchy to tune it. Pick any free key combo — change
`SUPER + SHIFT + A` if that binding is already taken.

## ✨ Features

- **USB by default, WiFi optional** (remembers the last WiFi IP and mode).
- **Auto-connect over WiFi** when you open the panel and an IP is known.
- **Guided Wireless debugging pairing** by QR code or six-digit code, with
  step-by-step instructions for the phone.
- **Network device list**: in WiFi mode the panel lists every device adb is
  connected to or that is advertised on the network, by model name once it
  has been connected; click one to connect.
- **Connecting… feedback**: the morphing Connect button pulses while
  ADB is working.
- **Multiple devices**: if several phones are detected, click the USB
  slot in the transport row to cycle through them (the transport mode
  follows the selected device).
- **Resolution toggle** for the scrcpy window: **1080p** / **720p**.
- **Read-only preview** (auto-refreshing screenshot) with **Rotate**,
  **Expand**, brightness and **Save snapshot** actions. Touch control
  happens in the scrcpy window, not on the preview.
- **Save snapshot**: the 💾 button copies the current preview to
  `~/Pictures/omadroid-<timestamp>.png` (handy for grabbing a clean wallpaper
  shot without the apps).
- **Battery level** and a colored connection indicator in the status card.

## ⚙️ Configuration

Settings (WiFi IP, max size, mode) are persisted to
`~/.config/omarchy/omadroid.conf`.

| Setting | Description | Default |
|---------|-------------|---------|
| Mode | USB (default) or WiFi | `usb` |
| WiFi IP | Phone address in WiFi mode | _(empty)_ |
| Resolution | `--max-size` of the scrcpy window (config file only, no panel UI) | `1080` |

---

## 🔧 Troubleshooting

**The phone is not detected (status: "Not connected"):**
- Make sure **USB debugging** is enabled and you accepted the authorization
  prompt on the phone (Settings → Developer options).
- Try a different cable / port, then restart the ADB server:
  ```sh
  adb kill-server && adb start-server
  adb devices
  ```
- The widget only lists devices shown by `adb devices` as `device`.

**WiFi mode won't connect:**
- Check the phone is on the **same network** as the PC (and the address is
  correct if you typed one).
- Wireless debugging: make sure it is switched on (Android turns it off on
  reboot and when leaving the Wi-Fi network), check the phone shows up in
  `adb mdns services`, and if the status says "Phone found but not paired"
  open the device list and click **Pair device…** — the phone drops the pairing after 7 days without
  contact unless the authorization timeout is disabled.
- Classic TCP: the **first** connection must happen while the phone is plugged
  in over USB (the plugin runs `adb tcpip 5555` through the USB link). Manually
  verify with: `adb connect <ip>:5555`.

**Preview is blank / "Preview unavailable":**
- The screen may be off — click **Wake** to turn it on.
- Over WiFi, enable **USB debugging (Security settings)** on the phone if you
  want the preview/controls to work without re-authorizing after each unlock.

**"Open screen" does nothing:**
- `scrcpy` must be installed (`pacman -S scrcpy`).
- A device must be connected (USB or WiFi) before opening.
- A typo in `SCRCPY_OPTS` can make scrcpy exit immediately — test your flags
  from a terminal first.

**The preview does not react to clicks:**
- This is expected: the preview is read-only since the UX rework.
  Click **Open screen** and interact with the scrcpy window instead.
  The PHONE keys (Back / Home / …) still work directly from the panel.

**The widget does not appear in the bar:**
- Run `omarchy plugin validate com.github.tug-benson.omadroid` and
  `omarchy restart shell`.
- Make sure the plugin is enabled: `omarchy plugin list`.

**The keyboard shortcut does nothing:**
- Confirm the script path in your Hyprland bind matches the installed plugin
  directory.
- After editing the bind, reload Hyprland (or log out/in).

---

## 🗑️ Removal (uninstall)

```sh
omarchy plugin remove com.github.tug-benson.omadroid
```

---

## 📄 License

MIT — see [LICENSE](LICENSE).
