# DualCursor

A small macOS menu-bar app that gives each pointing device its own cursor position. Use the
trackpad, switch to the mouse, and the cursor jumps back to where the mouse left it, and the
other way round. Works with any number of pointing devices. macOS 13+.

## Install

```bash
brew tap vepkenez/tap
brew trust --tap vepkenez/tap
brew install --cask dualcursor
```

Or download the DMG from [Releases](https://github.com/vepkenez/DualCursor/releases). Either
way, see [INSTALL.md](INSTALL.md) for the one-time "Open Anyway" step and the two permissions.

## How it works

- **IOHIDManager** watches raw HID input, so the app knows which device just produced
  activity. Normal pointer events don't say which device moved the cursor.
- A **CGEvent tap** sees each pointer move and click. When the device behind it isn't the one
  last used, the app saves the cursor position for the old device and warps the cursor to the
  new device's saved position.
- Real movement and button presses win over mere touch-surface contact, so a palm resting on
  the trackpad doesn't take the cursor while you use the mouse.
- All of this runs in a small helper process that the menu-bar app starts. While a game is in
  front, macOS throttles menu-bar apps, which delayed the cursor by up to 60 ms; the helper isn't
  affected.

It needs **Input Monitoring** (to read HID input) and **Accessibility** (for the event tap).
All of the code is in [`Sources/main.swift`](Sources/main.swift). Installing a shared copy:
[INSTALL.md](INSTALL.md).

## Games

Some games (World of Warcraft, for one) draw their own cursor and move it by adding up mouse
movement, so they never see a warp. DualCursor also writes the jump into the switching event's
movement, which lets those cursors follow. It leaves the cursor alone mid-drag and while a game
has it locked for mouselook, so the camera doesn't spin. If a game still misbehaves, open the
menu-bar icon → **Pause In** and tick the game: DualCursor stays out of the way while it's in
front.

## The Ouija effect

Move both devices at the same time and the cursor looks possessed. One device wins, and the
other device's saved position gets overwritten with the winner's, so both end up in the same
place. From then on they take turns: each move pushes the one cursor onward from wherever the
other device left it, like a planchette with two sets of fingers on it. It's harmless; go back
to one device at a time and each carries on with its own position from that shared spot. Just
don't click mid-séance, because the click lands wherever the cursor is at that instant.

(Why it merges: during rapid switching, a pointer event can still carry a location worked out
before the last warp, so the position saved for the outgoing device is really the other
device's spot.)

It also makes a decent party game. Plug in three or more mice, give one to each person, and
have the group steer the one cursor together: spell a word on the on-screen keyboard, close a
window, draw something. With everyone moving, all the mice share one spot and take turns
nudging it, so the result is a lot like a real Ouija board.

## Build

```bash
./build.sh      # build and install to /Applications (your Mac's architecture)
./package.sh    # universal build + dist/DualCursor-<version>.dmg to share
```

Both sign with a self-signed code-signing certificate named "DualCursor Local Signing" from your
keychain, so macOS keeps the two permissions across builds and upgrades. Releases must always use
the same certificate. Without it, `package.sh` stops and `build.sh` signs ad-hoc, which makes each
build look like a new app, so you'll need to re-grant the permissions. Shared copies need "Open Anyway" once (see
[INSTALL.md](INSTALL.md)).

After publishing a new release, update `version` and `sha256` in
[vepkenez/homebrew-tap](https://github.com/vepkenez/homebrew-tap) `Casks/dualcursor.rb`.
Don't replace the DMG on an existing release: each rebuild changes its checksum, which breaks
`brew install` until the cask is updated. Release a new version instead.

Debug output: run `/Applications/DualCursor.app/Contents/MacOS/DualCursor --log` from a terminal.
It includes how late mouse input arrives (median/99th percentile/worst, in ms).

## License

MIT. See [LICENSE](LICENSE).
