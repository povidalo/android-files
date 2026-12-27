# Android Files

[Русский](README.ru.md)

Android Files is a native macOS file browser for Android devices and emulators connected through ADB. It is built with SwiftUI and AppKit and supports macOS 14 or later on Apple Silicon and Intel.

## Screenshots

### Icons

![Android Files showing demo folders and photos in Icons view](docs/screenshots/icons.png)

### List

![Android Files showing an expanded folder and file metadata in List view](docs/screenshots/list.png)

### Columns

![Android Files showing folder navigation and a photo preview in Columns view](docs/screenshots/columns.png)

## ADB connection

The app locates installed Android SDK Platform Tools in `PATH` and common SDK locations. It uses the running local ADB server on port 5037 when available and starts one with your existing ADB keys and settings when needed.

## Features

- Browse devices by model name in Icons, List, or Columns view. Search the current folder and sort by name, date, size, or kind.
- Copy files and folders between Finder and Android Files with drag-and-drop or `⌘C` and `⌘V`. For clipboard copies to Finder, wait for **Preparing Finder clipboard** to finish before pasting.
- Drag items inside Android Files to move them on the device. Pause over a folder to open it during the drag. Shift-click selects a range in any view.
- Choose Replace, Keep Both, or Skip when a transfer encounters a name conflict. Merge is available for folders. A choice can apply to all matching conflicts in a batch.
- See transfer progress, speed, and time remaining. Photo and video previews load in the background using temporary copies on the Mac.
- Use `⌘1`, `⌘2`, and `⌘3` to change views. Press `Return` to rename, `⌘Return` to open, `⇧⌘N` to create a folder, or `⌘⌫` to delete after confirmation.

## Build and run

Install Xcode or the Xcode Command Line Tools and Android SDK Platform Tools. For a physical device, enable USB debugging and authorize the Mac when Android prompts.

```sh
Scripts/build.sh
open '.build/Android Files.app'
```

The build script creates an ad-hoc-signed universal app bundle at `.build/Android Files.app`. Move the bundle to `/Applications` to install it.

## Emulator smoke test

Run the test with an authorized Android emulator running.

```sh
mkdir -p .build
swiftc -module-cache-path .build/modules Sources/ADB.swift Sources/Transfers.swift Scripts/SmokeTest.swift -o .build/smoke
.build/smoke
```

The test creates and removes its own fixture folder. It checks transfers in both directions, on-device moves, conflict handling, and recovery after a failed replacement.
