# macscr

A small menu-bar screenshot tool for macOS 14 (Sonoma) or later.

- Press **⇧⌘S** (default): every screen freezes and fades to dark; drag to select (rounded corners, system crosshair).
- **Insta Snap** (on by default): the shot is taken the moment you let go of the trackpad.
  Turn it off to adjust the box first (drag inside to move it), then press the
  confirm key (default **↩**) to save/copy.
- **Snap suggestions** (on by default): macscr outlines windows and the photos, videos and cards in them. Click one to capture exactly that area, or drag your own as usual. Holding ⌘ or the record key works here too. For the whole screen, double-click an empty spot. In Mission Control, clicking a window captures that whole window at its real size.
- **Double-click** selects the whole screen (with Insta Snap on, it captures it straight away).
- **Selection modes** (Settings): Rectangle, or Freeform — draw any shape and the ends are joined when you let go (the outside is transparent).
- **Hold ⇧ when you let go of the selection** (or while double-clicking, for the whole screen) to record a video instead. Stop with the capture shortcut or by clicking the timer at the top of the screen. Recordings are .mp4 files without sound, saved in the folder from Settings; you can pick another key there.
- **Press ⌥ while the overlay is open** to select text anywhere on the screen, like Live Text in Photos: all words light up, drag over the ones you want and press ⌘C (or right-click). Press ⌥ again to go back to the box.
- **Hold ⌘ when you let go of the selection** to search the selection instead of copying it: Google Lens (results appear in a chat-style window where you can ask follow-up questions; a tiny built-in browser runs only while the overlay or that window is open) or Siri's Visual Look Up (choose in Settings).
- **Tap empty space**, Esc, right-click, or press the capture shortcut again to close.

## Menu bar icon

- **Launch at Login** – start macscr when you log in
- **Enabled** – turn the capture shortcut on or off
- **Settings…** – open the settings window
- **Check for Updates…** – looks for a newer GitHub release, installs it and restarts; your settings are kept

Opening the app yourself (Finder, Spotlight, Launchpad) also opens Settings, which is
how you get back in if you hide the menu bar icon.

## Settings

- Enabled, Launch at login, Show menu bar icon
- Capture shortcut (click the button, press new keys)
- Insta Snap on/off and the confirm key
- Snap suggestions on/off
- Copy to clipboard (on by default) and Save to folder with a folder picker

## Install

Download `macscr-app.zip` or `macscr.dmg` from the latest
[release](../../releases/latest), move **macscr.app** to Applications, then:

1. The app isn't notarized, so the first time macOS blocks it. Go to
   System Settings → Privacy & Security and click **Open Anyway**
   (or run `xattr -dr com.apple.quarantine /Applications/macscr.app`).
2. Allow **Screen Recording** when asked (System Settings → Privacy & Security →
   Screen & System Audio Recording), then quit and reopen macscr.

## Build yourself

```bash
./build.sh   # outputs build/macscr.app, build/macscr-app.zip, build/macscr.dmg
```

Every push to `main` is also built by GitHub Actions on a macOS runner.

## MacMod's plug-in

macscr is also one of the tools in [MacMod's](https://github.com/Tcord360/MacMods), as **Screenshots**.
Every push to `main` builds the plug-in (`macmod/build_module.sh`) and publishes it to the `macmod`
release; MacMod's update button installs it from there, without updating MacMod's itself.
The plug-in and the app share their settings.
