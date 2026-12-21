# Clipula

A tiny replay-buffer clipper for macOS. It keeps the last few minutes of your game recording in the background, and when something worth keeping happens you press a hotkey to save it as an MP4.

## Install

Requires macOS 15 or later. Works on Apple silicon and Intel Macs.

1. Download `Clipula.zip` from the [latest release](https://github.com/drakeula/Clipula/releases/latest).
2. Unzip it and drag `Clipula.app` into your Applications folder.
3. Open Clipula. macOS will block it the first time, because the app isn't signed with an Apple developer certificate. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**.
4. When macOS asks for Screen Recording permission, turn it on, then reopen Clipula.

### Build from source

You'll need Swift 6 (Xcode or the Command Line Tools: `xcode-select --install`).

```sh
git clone https://github.com/drakeula/Clipula.git
cd Clipula
./build.sh
```

`build.sh` builds a release version, runs Clipula's self-test, and installs `Clipula.app` to `/Applications`.

The app is ad-hoc signed, so macOS treats each new build as a new app. After you rebuild or update, you'll need to grant Screen Recording permission again, and the current buffer is cleared.

## Features

- **Save the last few minutes with a hotkey.** Choose clip lengths from 1 to 30 minutes and set any hotkey you like for each one in Settings.
- **Record the whole screen or one app.** In app mode it follows the game's window, so clips keep recording when you tab out or the game switches from its launcher to the game window.
- **Game audio and microphone**, mixed into one track when the clip is saved. You can record audio from the chosen app only, or from every app except the ones you exclude.
- **Four quality presets**, from High (1080p60, about 10 Mbps) to Tiny (720p30, about 2 Mbps), in HEVC or H.264.
- **Built-in trimmer** that cuts clips without re-encoding them.
- **Recent clips** in the menu bar, with a notification each time a clip is saved.
- Dark mode, launch at login, and your choice of menu bar, Dock or both.

## How it stays so light

Clipula is about 1,600 lines of Swift with no third-party dependencies. The installed app is 1.4 MB. Nearly all of the heavy work goes to parts of macOS that are built for it:

- **ScreenCaptureKit** captures the frames. That's the same framework macOS uses for its own screen recording, and it hands Clipula frames that are already sized and in the right color format.
- **The Mac's hardware video encoder** compresses them, through AVFoundation, so encoding mostly happens on the media engine instead of the CPU.
- **The buffer lives on disk, not in RAM.** The encoder writes 2-second segments to `~/Library/Caches/Clipula`, and the oldest are deleted as new ones arrive. Memory use stays flat whatever buffer length you choose, and a 15-minute buffer at the default quality takes up roughly 700 MB of disk.
- **Saving a clip doesn't re-encode it.** Clipula joins the segments it already has and copies the video as-is into a normal MP4. Only the audio is mixed. Saving is quick and costs no quality.
- **There is nothing else running.** No helper processes, no background services, no network code at all.

On an M5 Pro MacBook Pro, recording a game at the Small preset (1080p30) uses about 8–10% of one CPU core and about 100 MB of RAM.

## Usage

1. Open Clipula. It starts recording right away (you can turn that off in Settings).
2. Play.
3. Press `⌃⌥1` to save the last 5 minutes, `⌃⌥2` for 10, or `⌃⌥3` for 15.
4. Click the menu bar icon to see recent clips, trim them, or open the clips folder.

Function keys work as hotkeys too, but on most MacBooks they control brightness and volume by default, which is why the defaults use `⌃⌥` and a number.
