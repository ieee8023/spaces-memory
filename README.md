# Spaces Memory

A small macOS menu bar app that remembers which windows live on which desktop (Space) and puts them back after a restart.

![Spaces Memory panel](docs/overview.png)

When you restart a Mac, apps reopen their windows, but not always on the desktop where they were. All the VS Code windows land on one desktop, browser windows end up on the wrong ones, and the desktops you set up for separate work get mixed together. Spaces Memory keeps track of where each window belongs and moves it back.

It is a small Swift app that uses only Apple's own frameworks, with no Hammerspoon, yabai or other dependencies, and you don't need to turn off System Integrity Protection.

## What it does

- **Shows every desktop and its windows.** Click ◫ in the menu bar to open the panel. The menu bar also shows the name of the desktop you are on, for example `◫ Focus`.
- **Pins a window to a desktop.** Check the circle next to a window. ⌥-click the circle to pin every window of that app (for example, all Terminal windows go to desktop 1).
- **Moves a window.** Drag a window onto another desktop in the panel, or right-click it and choose **Move to…**. The window is carried there and pinned there.
- **Restores your layout after a restart.** After you log in, it moves pinned windows back to their desktops (about 45 seconds after login and again at 2 minutes, while apps finish reopening). You can also click **Restore layout** at any time.
- **Keeps new windows where they belong.** When a pinned app opens a new window on the wrong desktop, it is moved to its desktop.
- **Moves all of an app's windows.** Right-click one of them and choose **Move all *App* windows here to…**.
- **Moves a whole desktop.** Click the ⇥ icon next to a desktop's name and choose **Move all windows to…**. Its windows and pins go to the other desktop. Or choose **Move this desktop to → A new desktop on…**: the app adds a desktop at the end of that display (it opens Mission Control and presses its + button), then moves the windows, the pins and the desktop's name there, and removes the old desktop once it is empty.
- **Removes empty desktops.** An empty desktop has a trash icon next to its name (unless it is the only one on its display).
- **Works with more than one display.** The desktops of each display are listed under its name. When you plug in a monitor that becomes the main display, the desktops that stay on the laptop are listed under the laptop's display, not lost. You can move their windows to the monitor one by one or all at once.
- **Finds a window.** Click a window in the panel to go to its desktop and bring it to the front (a minimized window is restored). Minimized windows are marked *minimized*.
- **Names desktops.** Click the pencil next to a desktop to rename it. Click the name itself to go to that desktop. Names and pins stay with their desktop when you add, remove or reorder desktops.
- **Turns off the settings that shuffle Spaces.** ⚙ → *Stop macOS from shuffling Spaces…* turns off "Automatically rearrange Spaces based on most recent use" and "When switching to an application, switch to a Space with open windows" (it asks first).

- **Checks itself.** ⚙ → *Run self-test…* carries a window of its own to the next desktop and back, to confirm moving works on your Mac. Every move the app makes is written to a log (⚙ → *Open log*).

In the panel, an orange **→ Name** means a window is pinned to a different desktop than the one it is on. Greyed-out **not open** rows are pinned windows that aren't open right now. Pins for a desktop you deleted are listed under *Desktop no longer exists*, where you can forget them.

## Install

You need macOS 14 or later and the Xcode Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/ieee8023/spaces-memory.git
cd spaces-memory
./build.sh
open ~/Applications/SpacesMemory.app
```

`build.sh` runs the tests, compiles the app into `build/SpacesMemory.app` and copies it to `~/Applications`. To run only the tests: `./build.sh test`.

The first time it runs, macOS asks you to allow **SpacesMemory** in System Settings → Privacy & Security → **Accessibility**. Then:

1. Visit each desktop once, so the app can read its window titles.
2. Check the windows you want to keep in place, or use ⚙ → *Keep every open window where it is now*.
3. Turn on ⚙ → *Open at login* so your layout is restored after a restart.
4. Optionally run ⚙ → *Run self-test…* to check that windows can be moved on your Mac.

The first build makes a local signing certificate, kept in a keychain of its own (`~/Library/Keychains/spaces-memory-signing.keychain-db`), and signs every build with it. macOS then recognizes each rebuild as the same app, so the Accessibility permission is kept. If you built an earlier version, give the permission once more: turn SpacesMemory off and on in the Accessibility list. `./build.sh run` builds, then quits the running copy and opens the new one.

## Permissions

Spaces Memory needs only **Accessibility**. It does not use Screen Recording, Input Monitoring, Automation, Full Disk Access or the network. Accessibility is a single broad permission in macOS; the app uses it to:

- read window titles and positions,
- bring a window to the front,
- be notified when apps open new windows,
- simulate a title-bar drag and ⌃← / ⌃→ to move a window between desktops.

## How it works

- **Desktops are remembered by their ID**, the UUID macOS keeps for each desktop in its Spaces settings, not by their position. Adding, removing or reordering desktops doesn't mix up pins or names. If none of the saved IDs exist any more (for example on another Mac), pins fall back to desktop numbers.
- **Which desktop a window is on** comes from the window server (read-only SkyLight calls), which works for every desktop and needs no permission.
- **Window titles** come from the Accessibility API. macOS only shows a desktop's windows to apps once you have visited that desktop, so the panel lists apps on unvisited desktops as "Also open: …" until you visit.
- **Recognizing windows after a restart:** window IDs change on every restart, so each pin stores the app and the window's title. While the app runs, a pin follows its window as the title changes (for example, as you switch browser tabs). Apps reopen with their last titles, so the pins match again after a restart. A pin for a whole app matches any of its windows.
- **Moving a window to another display:** the app shows the target desktop on one display and the source desktop on the other, then sets the window's position onto the other display (keeping its offset from the corner, shrinking it if needed). The window lands on the desktop that display is showing.
- **Moving a window:** macOS has no public way to move a window to another desktop, and the private one is ignored on current macOS. So Spaces Memory does what you would do by hand: it holds the window's title bar and presses ⌃→ or ⌃← until it reaches the right desktop. You will see the screen switch desktops while it works. Before pressing, it checks that the window itself is under the pointer, so it never picks up a window that is covering it.
- **Log:** every move, skipped move and change to your desktops is written to `~/Library/Logs/SpacesMemory.log`.

Pins and desktop names are saved in `~/.spaces-memory.json`, which you can edit (⚙ → *Edit rules file*):

```json
{
  "enforce" : true,
  "desktopNames" : { "main" : "Focus", "93BB6003-79ED-4630-9AD3-D7DD406BACF8" : "Research" },
  "knownDesktops" : [ "93BB6003-79ED-4630-9AD3-D7DD406BACF8" ],
  "rules" : [
    { "app" : "com.apple.Terminal", "appName" : "Terminal", "desktop" : "main", "space" : 1, "title" : "*" },
    { "app" : "com.microsoft.VSCode", "appName" : "Code", "desktop" : "main", "space" : 1,
      "title" : "SpacesMemory.swift — spaces-memory" }
  ]
}
```

`"title": "*"` pins every window of the app. `desktop` is the desktop's ID (`main` for the first desktop); `space` is its number when last seen.

## Limitations

- Restoring after a restart, and sending new windows to their desktop, only happen on the main display. Pins to desktops on another display are kept but those windows are left where they are.
- Windows can be moved between desktops of the main display, and from any display to any other one, but not between two desktops of a display that isn't the main one.
- Switching another display's desktops assumes ⌃← / ⌃→ act on the display under the pointer, so the pointer moves there while windows are moved.
- Moving uses ⌃← / ⌃→ ("Move left/right a space" in System Settings → Keyboard → Keyboard Shortcuts → Mission Control). Those shortcuts must stay turned on.
- Moving a window grabs its title bar. Apps with unusual title bars may need the grab point adjusted in `Grab.point` in `Sources/Core.swift`. Browsers are grabbed in the empty area to the right of the tabs, so a window with tabs all the way across may not move.
- Full-screen windows and windows set to appear on all desktops are left alone.
- Two windows of the same app with exactly the same title can't be told apart after a restart.

## Uninstall

Quit from ⚙ → *Quit Spaces Memory*, run `security delete-keychain ~/Library/Keychains/spaces-memory-signing.keychain-db`, then delete `~/Applications/SpacesMemory.app`, `~/.spaces-memory.json` and `~/Library/Logs/SpacesMemory.log`, and remove SpacesMemory from the Accessibility list.

## Files

- `Sources/Core.swift`: the logic: which desktop is which, pins, matching windows to pins, planning moves.
- `Sources/SpacesMemory.swift`: the app: reading and moving windows, the menu bar panel.
- `Tests/CoreTests.swift`: tests for the logic, run by every build (no test framework needed).
- `build.sh`: runs the tests, then builds and installs the app.
- `Tools/debug.swift`: asks the running app to write Mission Control's parts to a file, for development (`swift Tools/debug.swift dump-mission-control /tmp/mc.txt` while Mission Control is open).
- `Tools/make-icon.swift`: draws the app icon (`swift Tools/make-icon.swift icon.png` for a 1024×1024 PNG).
- `docs/overview.png`: the image above, drawn from the app's own panel with sample data (`SpacesMemory --render-overview docs/overview.png`).

## License

[CC BY 4.0](LICENSE)
