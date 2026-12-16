# rdesk

Fast Mac-to-Mac remote desktop. macOS 14+, Apple silicon and Intel.

[Download](https://github.com/chrisguilbeau/rdesk/releases/latest)

## What it does

- Full-screen remote control, with system shortcuts sent to the remote Mac
- The remote desktop takes your screen's resolution, Retina included
- Sound from the remote Mac, and your microphone to it (macOS 14.2+)
- Shared text clipboard
- Finds Macs on your local network and on Tailscale
- Encrypted, with a password

## What it uses

Swift and Apple frameworks only:

- ScreenCaptureKit to capture the screen
- VideoToolbox for HEVC video
- Network.framework for one TCP connection with TLS, and Bonjour
- Core Audio taps for sound, with no driver to install
- CGVirtualDisplay (a private macOS API) for the matching resolution

## Why it's fast

- The screen is split into 8 strips, encoded in parallel, and only strips that changed are sent. On an M1 at 5120x2880, a change in one strip encodes in about 8 ms instead of 36 ms for the whole frame.
- Old frames are dropped, never queued, so a slow network doesn't build up lag.
- The cursor is drawn by the viewer, so it moves without delay.

## Setup

1. Put **rdesk Server** on the Mac to control and **rdesk Viewer** on yours.
2. The apps aren't notarized, so macOS blocks the first launch. Allow them in System Settings > Privacy & Security > Open Anyway.
3. On the server, allow Screen Recording and Accessibility, then reopen it.
4. In the viewer, pick the Mac and enter the password from the server's menu.

The server uses TCP port 5999. Don't expose it directly to the internet.

## Build

`./make-app.sh` puts both apps in `build/`.

## License

MIT
