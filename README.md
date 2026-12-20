# rdesk

Remote desktop for Macs. Put the same app on each Mac and give each one the same network key. Any of them can connect to any other that has sharing turned on, and you can have several open at once. It needs macOS 14 or later and works on Intel and Apple silicon.

[Download the latest release](https://github.com/chrisguilbeau/rdesk/releases/latest)

The remote desktop resizes to match your screen. In full screen, shortcuts like Cmd-Tab go to the remote Mac. Copied text is shared both ways. You can also listen to the remote Mac and use your own microphone on it (the microphone needs macOS 14.2). It lists the Macs it finds on your local network or your Tailscale network.

## How it works

It's written in Swift. ScreenCaptureKit captures the screen, VideoToolbox encodes it as HEVC, and everything goes over QUIC, encrypted with TLS 1.3. Both Macs prove they have the same network key before anything else is sent. Most screen updates are small, so they go as QUIC datagrams and a lost one doesn't hold up the ones behind it. If a piece goes missing, the viewer asks for a fresh copy of just that strip. If QUIC can't get through, rdesk falls back to TCP with TLS. Sound uses Core Audio taps, so there's no audio driver to install. Resizing the desktop uses CGVirtualDisplay, a private Apple API that a macOS update could break.

Most of the speed comes from cutting the screen into 8 strips and only encoding the ones that changed. Two frames can be encoding at once. On an M1 at 5120x2880, typing shows up in a few milliseconds, and when the whole screen moves it runs at about 52 frames a second. If the network falls behind, it skips to the newest frame. The viewer reports four times a second how much arrived and whether video is queuing in the network, and the Mac being viewed fits its budget to that: about 50 to 75 Mbps over good Wi-Fi, and up to 400 Mbps over a Thunderbolt cable. On Apple silicon, the parts of the screen that stop changing are sent again at much higher quality a moment later, so text is sharp once it settles, while moving parts stay fast. When both Macs have Apple silicon, video is sent in 4:4:4 color, with full color detail, so colored text stays clean; each Mac checks its video hardware when rdesk starts (`rdesk check` shows the result), and an Intel Mac uses 4:2:0. The Mac in front of you draws the mouse pointer itself, so the pointer doesn't lag.

## Setup

1. Put rdesk on each Mac and open it.
2. macOS will block it the first time because it isn't notarized. Go to System Settings > Privacy & Security and click Open Anyway.
3. Choose Set Network Key from rdesk's menu bar icon and type a few words, the same on each Mac. rdesk turns them into a key with 2 million rounds of PBKDF2 and keeps only the key, in a file only your user can read.
4. On a Mac you want to control, choose Share This Mac from the same menu. Sharing is off until you do. Allow Screen Recording and Accessibility, then quit and reopen rdesk.
5. On the other Mac, pick it from the list. Only Macs with your network key are listed.

A Mac that is sharing listens on port 5999, UDP for QUIC and TCP for the fallback. Use it on a network you trust or over Tailscale, and don't open the port to the internet. Anyone with your network key can connect to every Mac that is sharing, so pick words that are hard to guess.

To build it yourself, run `./make-app.sh`. The app ends up in `build/`.

MIT license.
