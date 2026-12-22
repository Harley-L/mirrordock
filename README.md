# mirrordock

**The macOS Dock on every display**, not just one.

macOS only ever shows the Dock on one screen at a time; on the others you have
to push the pointer against the bottom edge to drag it over. `mirrordock` puts
a live replica of your Dock on every display the real Dock isn't on:

- **Exact contents.** It reads the real Dock through Accessibility: same pinned
  apps, recent apps, dividers, folders and Trash, in the same order and at the
  same size, with running indicators, badges and download progress.
- **Real behaviour.** Clicking an icon presses the real Dock item, so launching,
  switching and un-minimizing work exactly like the Dock. Right-click menus are
  mirrored from the real Dock too, including each app's own items, its window
  list, Options, and the Option-key alternates (Hide Others, Force Quit).
- **Stacks.** Folders set to *Fan* open as the Dock's own fan: same arc, spacing,
  Quick Look previews and "N More in Finder", sized for that display. Sort order
  and *Display as* follow the Dock's settings. (Grid and List open as a menu.)
- **Windows fit.** Windows that are tiled, filled or stretched to the bottom of
  a mirrored display are resized to stop at the replica, the way macOS does for
  the real Dock. That includes terminals, which round their size to whole rows.
- **The real Dock stays put.** The pointer is held 2 pt above the bottom edge of
  mirrored displays, so the real Dock never hops across.
- **Automatic.** With a single display it goes fully dormant (no event taps, no
  timers, no windows) and comes back when you plug a monitor in.
- **Cheap.** Event-driven. ~0.1% CPU when idle, ~20 MB of memory (~35 MB once a fan has been opened).

## Install

Requires macOS 26 or later and the Xcode Command Line Tools
(`xcode-select --install`).

```sh
git clone https://github.com/Harley-L/mirrordock.git
cd mirrordock
./install.sh
```

Then turn on **MirrorDock** in **System Settings → Privacy & Security →
Accessibility** (the installer opens it for you). It starts working within
2 seconds. After that it runs at every login, and launchd restarts it if it ever
exits. No `sudo` needed.

Works best with **Automatically hide and show the Dock** turned off.

## Uninstall

```sh
./uninstall.sh
```

## Check it's running

```sh
launchctl print gui/$(id -u)/local.mirrordock | grep state
cat ~/Library/Logs/mirrordock.log   # "active (2 displays)" once permission is granted
```

## What gets installed

| Path | Purpose |
|---|---|
| `~/Applications/MirrorDock.app` | The compiled program (an app bundle so it shows by name in Accessibility) |
| `~/Library/LaunchAgents/local.mirrordock.plist` | Starts it at login, keeps it alive |
| `~/Library/Logs/mirrordock.log` | Status and error log |

## How it works

- **Contents:** the Dock exposes every item over Accessibility (title, URL,
  frame, running state, badge, progress). `mirrordock` re-reads it (~1 ms) when
  the Dock adds or removes an item or an app launches or quits, plus a 2 s poll
  for badge changes.
- **Menus:** on right-click it opens the real Dock's menu for that item, reads it,
  closes it, and shows a copy. Picking an item reopens the real menu and presses
  that entry, so the app's own handler runs.
- **Pointer:** a Core Graphics event tap clamps the pointer just above the bottom
  edge of mirrored displays.
- **Windows:** per-app Accessibility observers watch windows being moved and
  resized. Once the mouse is released, tiled windows are re-tiled into the area
  above the replica.

## Notes

- **Rebuilding asks for permission again.** The app is ad-hoc signed, and macOS
  ties the Accessibility grant to the exact build. `install.sh` clears the stale
  entry automatically when the build changed, so you just flip the switch once more.
- **Menus flash on the other screen.** Mirroring a right-click menu briefly opens
  the real one above the real Dock (on the other display) for a few frames.
- **Close, not identical.** The real Dock menu's pointer arrow and its exact
  material can't be reproduced with a standard menu. Folder stacks open as a
  menu of recent items rather than a fan.
- Only a bottom-positioned Dock is supported.

## License

MIT
