# Security Policy

## Threat model

Warp is designed for **streaming between machines you own on a trusted local
network** (home / office LAN), Parsec-style. It is *not* hardened for hostile or
shared networks, and should not be exposed directly to the public internet.

Concretely, when you host with Warp:

- Anyone who can reach the host's ports (default `9750` and `9752`) **and**
  knows the pairing code, or holds the key of a previously paired device, can
  view the host's screens and control its mouse, keyboard and clipboard.
- Nothing is encrypted in transit. Pairing, the picture, sound, input and the
  clipboard travel over plain WebSocket (`ws://`). **Treat your LAN as the
  trust boundary.**

For access across the internet, tunnel Warp over a VPN (e.g.
WireGuard/Tailscale) rather than forwarding the ports to the open internet.

## What is hardened

- **Pairing brute-force protection.** Five wrong codes from one address lock
  that address out for a minute, so the 6-digit code space can't be swept over
  the network.
- **Constant-time comparison** of codes and device keys.
- **Per-device keys.** After pairing, each device holds its own random key
  (CSPRNG). A device can be removed again under *Paired devices* on the host.
- **Session tokens.** The picture and input sockets only accept a random token
  that the control connection handed out for that session.
- **Electron hardening.** Renderers run with `contextIsolation: true`,
  `nodeIntegration: false`, a `contextBridge` preload, no `webview` tag, and a
  Content-Security-Policy; no remote content is ever loaded.
- **Defensive input parsing.** The engine validates message types, key codes,
  button numbers and coordinates before injecting anything.

## Known limitations

- No transport encryption (see above).
- LAN discovery is an unauthenticated UDP broadcast (host name, address and
  version are visible to anyone on the LAN); this is inherent to zero-config
  discovery.

## Reporting a vulnerability

Please report security issues **privately** to **info@tovix.nl** rather than
opening a public issue. Include steps to reproduce and the affected version. We
aim to acknowledge reports within a few days and will coordinate a fix and
disclosure with you.

## Supported versions

Warp auto-updates to the latest release; only the latest published version is
supported. Please make sure you are up to date before reporting.
