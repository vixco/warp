# Warp

Use your Mac from the screens of your Windows PC. Every monitor on the PC
becomes a real extra screen of the Mac, at that monitor's own resolution and
refresh rate, over your local network. The MacBook can stay closed.

- **One click.** Macs on the network show up by themselves. Press *Connect*,
  type the six-digit code once, and after that never again.
- **All your monitors.** Up to five, each one full screen at its native size
  and refresh rate (240 Hz included), laid out the way Windows has them.
- **Feels local.** The pointer is drawn by the PC itself, so it never lags.
  Keyboard, scroll, clipboard (text and images), sound and microphone go along.
- **Lid closed.** Closing the MacBook changes nothing: it stays awake, its
  panel switches off, and its windows move to the PC's screens.
- **Light on the Mac.** One small native process captures the screen and
  encodes it on the Mac's video hardware. An idle screen costs nothing.
- **One version.** The app updates itself; a button appears when a new
  version is ready.

## Requirements

| Role | System |
|------|--------|
| The Mac you use (host) | Apple silicon Mac, macOS 13 or later |
| The computer you sit at (client) | Windows 10/11 with a GPU that decodes HEVC (any recent one), or another Mac |

Both on the same network. Wired is best; 5 GHz Wi-Fi works.

## Using it

**On the Mac**, open Warp once. It asks for two permissions, each with a button
that opens the right page in System Settings:

- *Screen & System Audio Recording* to show the screens and play the sound;
- *Accessibility* to move the pointer and type.

Warp then keeps running in the menu bar and is ready whenever the Mac is on.

**On the PC**, open Warp. Your Mac is in the list; press *Connect* and enter
the code the Mac shows. Every monitor now shows a Mac screen.

While connected:

- Move the pointer to the very top of your **main** monitor and leave it there
  for two seconds: a small bar appears with *Disconnect*, picture mode and the
  Ctrl/⌘ switch. `Ctrl+Shift+Q` disconnects at once.
- `Ctrl` works as `⌘` (so Ctrl+C copies), and Alt+Tab switches Mac apps. Both
  can be turned off.
- *Full refresh rate* gives the smoothest picture. *Lowest delay* trades frame
  rate for the shortest possible reaction time.

If the Mac is not found (some networks block discovery), use *Connect by
address* with the address the Mac shows.

### Closing the lid

While Warp is connected, the Mac stays awake with the lid closed, on mains
power or battery, and no other app is needed. With nobody connected, the Mac
stays reachable with the lid closed on mains power only; on battery it goes to
sleep as usual, so it does not drain in a bag.

### Sound and microphone

The Mac's sound plays on the PC; by default the Mac itself stays silent.
Sound needs no extra driver.

The PC's microphone can be sent to the Mac. macOS has no built-in way for an
app to appear as a microphone, so this needs a loopback audio device on the Mac
(for example BlackHole). Warp finds it by itself and plays the microphone into
it; select that device as the input in the app you are calling with.

## How it works

```
 Mac                                        PC
 ┌────────────────────────────┐             ┌──────────────────────────────┐
 │ Warp (Electron): window,   │  control    │ Warp (Electron): window,     │
 │ pairing, updates           │◄───────────►│ discovery, updates           │
 │   │ stdin/stdout           │  ws :9750   │   │                          │
 │ warp-host (Swift)          │             │ one full-screen viewer per   │
 │  virtual displays          │  video,     │ monitor:                     │
 │  ScreenCaptureKit capture  │  input,     │  WebCodecs hardware decode   │
 │  VideoToolbox HEVC encode  │◄───────────►│  local pointer               │
 │  pointer, keys, sound      │  ws :9752   │  input, sound, microphone    │
 └────────────────────────────┘             └──────────────────────────────┘
```

- `native/mac/engine/` is the host engine: one Swift program, `warp-host`. It
  creates a virtual display for each monitor of the client, captures them with
  ScreenCaptureKit, encodes HEVC on the hardware encoder and sends the frames
  over one WebSocket per display. Frames are only produced when the screen
  changes. It also injects input, reports the pointer's shape, captures system
  sound and keeps the Mac awake with the lid closed.
- `electron/` is the shell on both sides: pairing and sessions
  (`control.ts`), the client side (`client.ts`), discovery on the network
  (`discovery.ts`), clipboard, updates and the window.
- `src/` is the interface (`app.ts`) and the viewer (`viewer.ts`), which
  decodes with WebCodecs and draws to a low-latency canvas.

Ports: UDP 9751 (discovery), TCP 9750 (control), TCP 9752 (picture, input and
sound).

## Building

```bash
npm install
npm start
```

On macOS this also compiles the engine (needs the Xcode command line tools).
On Windows the engine is skipped; it is only needed on the Mac.

```bash
npm test
```

```bash
npm run dist:mac
```

```bash
npm run dist:win
```

Installers land in `release/`.

`npm start -- --loopback` runs host and client together on one Mac, which is
handy for testing without a second computer.

## Releases and updates

Every push to `main` builds the macOS and Windows installers with GitHub
Actions and publishes them as a release. Installed apps check for a new
release shortly after launch and every fifteen minutes, download it in the
background and show *Restart to update*.

The macOS build is signed with a self-signed certificate (see
`scripts/gen-signing-cert.sh`), which is enough for updates to install but not
for Gatekeeper. After the first download, clear the quarantine flag once:

```bash
xattr -cr ~/Downloads/Warp-*-arm64.dmg
```

## Limits

- Made for a network you trust; see [SECURITY.md](SECURITY.md).
- One client at a time. A new connection takes over.
- At 2560×1440 the Mac's encoder delivers roughly 200 frames per second, a
  little under a full 240.
- No HDR and no variable refresh rate (G-Sync/FreeSync) in the viewer.
- The virtual displays use a private macOS API (`CGVirtualDisplay`), which
  Apple could change in a future macOS.

## License

[MIT](LICENSE)
