# Gmail shell for macOS

A small native Mac app that hosts the Gmail web app and keeps its memory use in check.

Gmail's web app grows without bound when left open. This app can't fix that inside Gmail, so it contains it instead: it watches the memory of Gmail's web process and replaces the process with a fresh one, at the same URL, when it gets too large. Because it is the real Gmail web app, search and everything else work as they do in a browser.

This is an unofficial personal project. It is not affiliated with or endorsed by Google; Gmail is a trademark of Google LLC.

## What it does

- **Recycles on a soft limit (800 MB):** once the app has been in the background for 2 minutes.
- **Recycles on a hard limit (1200 MB):** even while the app is in front.
- **Never interrupts typing:** no recycle while a compose or reply editor is open, a text field has unsent input, a pop-out window is open, or a download is running.
- **Unloads in the background:** after a chosen delay (Off, 10 minutes to 24 hours) Gmail is unloaded completely and reloaded when you return. The app itself then uses about 30 MB.
- **Behaves like a Mac app:** sign-in persists, links to other sites open in the default browser, attachments download to `~/Downloads`, the Dock icon shows the unread count, and page zoom is remembered.

The Gmail menu shows the current memory use and has "Free Memory Now" (⇧⌘R) and the "Unload in Background" submenu.

## Install

Download `Gmail.app.zip` from the [latest release](https://github.com/Upinel/Gmail/releases/latest), unzip it, and move `Gmail.app` to `/Applications`. It is a universal app for Apple silicon and Intel Macs on macOS 13 or later.

The app is not notarized by Apple, so macOS blocks it on first launch. Open it once, then go to System Settings → Privacy & Security and choose "Open Anyway". Or build it yourself as below.

## Build

Requires macOS 13 or later and Xcode (or the Xcode command line tools).

```bash
./build.sh
open build/Gmail.app
```

The build is ad-hoc signed for local use. Copy `build/Gmail.app` to `/Applications` to keep it.

## Settings

The unload delay is set from the menu. The rest are defaults keys:

```bash
defaults write local.gmail-shell softLimitMB 800
defaults write local.gmail-shell hardLimitMB 1200
defaults write local.gmail-shell idleSeconds 120
defaults write local.gmail-shell checkIntervalSeconds 30
```

Restart the app after changing them.

## Limitations

- No desktop notifications for new mail: the embedded web view does not support the web notification API.
- The unread badge does not update while Gmail is unloaded.
- Gmail itself uses roughly 400–900 MB right after loading; the app cannot lower that, only stop it growing.
- It reads the web process ID through a private WebKit property, so it is not suitable for the Mac App Store.

## Layout

- `Sources/main.swift`: the whole app.
- `Tools/make-icon.swift`: draws the icon; `Resources/AppIcon.icns` is its output.
- `build.sh`: compiles and assembles `build/Gmail.app`.
