# MeetRec

A macOS menu bar app that records meetings: everything your Mac plays (system audio) plus your microphone, mixed into one MP3.

<img src="docs/demo.gif" width="490" alt="MeetRec menu: start recording, timer in the menu bar, stop and save">

- Start and stop from the menu bar icon. While recording, the icon turns red and shows the elapsed time.
- Recordings go to `~/Desktop/meetrec` by default. Change the folder from the menu.
- The MP3 is written as it records, so it's playable at any moment. A crash, force quit or power loss costs at most the last second.
- If the microphone gets unplugged or system audio capture drops, it reconnects on its own and keeps going.

Requires macOS 14 or later.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/tawago/meetrec/main/install.sh | bash
```

This needs [Homebrew](https://brew.sh) and the Xcode Command Line Tools (`xcode-select --install`). It installs `lame`, builds the app and copies it to `/Applications`.

Or build it yourself:

```sh
brew install lame
git clone https://github.com/tawago/meetrec.git
cd meetrec
make install
```

## First run

macOS asks for two permissions:

1. **Microphone**: allow it when prompted.
2. **Screen & System Audio Recording**: needed to capture system audio. Enable MeetRec in System Settings > Privacy & Security, then quit and reopen MeetRec. Only audio is recorded; the screen isn't.

macOS ties these permissions to the app's signature. If you have an Apple Development or Developer ID certificate in your keychain, `make` signs with it and the permissions survive rebuilds. Without one the app is signed ad hoc, and macOS asks again after every rebuild or update. If the toggle in System Settings is on but MeetRec still says it has no permission, remove MeetRec from that list and allow it again.

## From the terminal

```sh
./meetrec            # records until Ctrl+C
MEETREC_DIR=~/rec ./meetrec
```

It uses the same app (the copy built in this folder, else `/Applications/MeetRec.app`) and saves to the folder chosen in the menu unless `MEETREC_DIR` is set. Run from a terminal, the permissions belong to the terminal app, not to MeetRec.

## Uninstall

```sh
make uninstall
```

## Note

Recording people without their consent is illegal in many places. Tell the other participants you're recording.

## License

MIT. MP3 encoding uses [LAME](https://lame.sourceforge.io) (LGPL), linked at build time on your machine.
