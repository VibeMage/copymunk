<div align="center">

<img src="Copyo/Assets.xcassets/AppIcon.appiconset/icon_256x256@2x.png" width="128" height="128" alt="Copymunk app icon">

<h1>Copymunk</h1>

<p><b>Everything you copied, one key away.</b><br>
A free, open-source clipboard manager for Mac, iPhone and iPad.</p>

<p>
<a href="https://apps.apple.com/app/id6813955206"><img src="https://img.shields.io/badge/App_Store-Download-0D96F6?logo=apple&logoColor=white" alt="Download on the App Store"></a>
<a href="https://github.com/VibeMage/copymunk/releases/latest"><img src="https://img.shields.io/github/v/release/VibeMage/copymunk?label=DMG" alt="Latest release"></a>
<img src="https://img.shields.io/badge/macOS-14%2B-000000" alt="macOS 14+">
<img src="https://img.shields.io/badge/iOS_%2F_iPadOS-18%2B-000000" alt="iOS and iPadOS 18+">
<a href="LICENSE"><img src="https://img.shields.io/github/license/VibeMage/copymunk" alt="License: GPL-3.0"></a>
</p>

<p>
<a href="https://apps.apple.com/app/id6813955206">App Store</a> ·
<a href="https://github.com/VibeMage/copymunk/releases/latest/download/Copymunk.dmg">Download the DMG</a> ·
<a href="https://copymunk.com">copymunk.com</a>
</p>

English | [简体中文](README.zh-CN.md)

</div>

<br>

<p align="center"><img src="docs/assets/mac-panel-en.webp" alt="The Copymunk panel on the Mac: a search field, filters and a row of clipboard cards" width="900"></p>

Press `⇧⌘V` and your clipboard history floats up above the Dock as a row of cards. Type to search, hit `↩` to copy a card and return to the app you came from, then press `⌘V` to paste. On iPhone and iPad, the same history comes along through your own iCloud.

## Why Copymunk

- **Free and open source.** No ads, no subscription, no in-app purchases. Every line is here under the GPLv3.
- **Private by default.** On the Mac, history stays on your Mac and sync is off until you turn it on. On iPhone and iPad, iCloud Sync is on by default, and you can turn it off in Settings. Either way, your history only goes through your own iCloud or a folder you choose. No third-party SDKs, analytics or crash reporting.
- **No Accessibility permission.** The global shortcut uses the system hotkey API, so Copymunk never asks to control your Mac.
- **Keyboard first.** Navigate, search, preview, pin and delete without touching the mouse.
- **On your iPhone and iPad too.** One free App Store listing covers all three devices.
- **18 languages**, including right-to-left Arabic.

## Screenshots

<table>
  <tr>
    <td><img src="docs/assets/readme/02-search-en.webp" width="440" alt="Type to filter by content, source app or file name"></td>
    <td><img src="docs/assets/readme/03-preview-en.webp" width="440" alt="Press Space to preview text, links and images"></td>
  </tr>
  <tr>
    <td><img src="docs/assets/readme/04-pinboard-en.webp" width="440" alt="Press ⌘P to pin a clip to a Pinboard"></td>
    <td><img src="docs/assets/readme/05-shortcuts-en.webp" width="440" alt="Every panel shortcut, and a global shortcut you can remap"></td>
  </tr>
</table>

<table>
  <tr>
    <td><img src="docs/assets/readme/phone-01-history-en.webp" width="270" alt="Your Mac's clipboard history on iPhone, synced through iCloud"></td>
    <td><img src="docs/assets/readme/phone-04-share-en.webp" width="270" alt="Save to Copymunk from any app's share sheet"></td>
    <td><img src="docs/assets/readme/phone-05-quicksave-en.webp" width="270" alt="Quick Save from the Action Button, Control Center or Back Tap"></td>
  </tr>
</table>

## Installation

- **Mac, iPhone and iPad**: the [App Store](https://apps.apple.com/app/id6813955206), free, one listing for all three. The Mac needs macOS 14 or later, iPhone and iPad need iOS / iPadOS 18 or later
- **Mac direct download**: [download the DMG](https://github.com/VibeMage/copymunk/releases/latest/download/Copymunk.dmg) (every version is on [Releases](https://github.com/VibeMage/copymunk/releases)), open it and drag Copymunk
into Applications. Official releases are signed with a Developer ID and notarized by Apple, so a double-click is all it takes —
you only get the standard "app downloaded from the Internet" confirmation dialog the first time.
To update, drag a newer DMG's app over the old one; your history in `~/Library/Application Support/Copyo/` is left untouched.

## Features

### Mac

- **Clipboard history**: records what you copy in the background — plain text, rich text, links, colors (`#RRGGBB`), images, files
- **Floating panel**: press `⇧⌘V` and a glass panel floats up above the Dock, showing your history as a horizontal flow of cards, each tinted with its source app’s color
- **Search as you type**: once the panel is open, just start typing to filter; searches content, file names and the source app
- **Keyboard first**: `← →` to navigate, `⇥` to switch filters, `↩` to copy and return to the previous app, `⇧↩` to copy as plain text, `⌘1–9` to copy the Nth card, `Space` to preview, `⌘P` to pin, `⌘⌫` to delete, `Esc` to close
- **Filters and Pinboards**: filter by All / Text / Link / Image / Color / File; pin the clips you use often into groups of your own; history-limit cleanup never touches them
- **Source app badge**: each card shows a kind badge, the source app's icon and “source · time”; color clips are tinted with the color itself
- **Drag and drop**: drag a card straight out into any app
- **Privacy**: content that password managers and the like mark as Concealed/Transient is skipped automatically; you can also choose apps for Copymunk to ignore in Settings
- **Sync (optional, pick one of three)**: Off / Folder / iCloud. The folder option works between Macs: it writes your 500 most recent clips and your Pinboards out as snapshots into iCloud Drive
  or any directory all of your Macs can read and write (a company NAS, another cloud-sync folder, and so on), and **does not propagate deletions** — an entry you delete on one Mac
  stays on your other Macs. The iCloud option syncs through your own iCloud private database, where additions, edits and deletions all take effect, so **a deletion disappears from every device at once**.
  Either way the data only ever passes through storage you own. Sync is off by default, so Copymunk can stay completely offline in a corporate environment
- **Custom shortcut**: `⇧⌘V` by default; record your own in Settings (it needs at least one of `⌘`, `⌥` or `⌃`)
- **History limit**: 100/300/500/1000/unlimited; past the limit, the oldest unpinned entries are cleaned up automatically. With iCloud sync on, whatever one device cleans up also disappears from your other devices, so check the limit on each of them (500 by default)
- **Launch at login**, hiding the menu bar icon, pausing capture, plain-text mode and other settings
- **18 languages**: English, Simplified and Traditional Chinese, French, German, Spanish, Italian, Portuguese (Brazil), Dutch, Polish, Russian, Turkish, Japanese, Korean, Thai, Vietnamese, Indonesian and Arabic (laid out right to left), following the system language, built on a String Catalog

### iPhone and iPad

iOS doesn't let apps read the clipboard in the background, so on iPhone and iPad Copymunk saves at moments you choose:

- **Synced with your Mac**: iCloud Sync is on by default; choose iCloud in the Mac's sync settings and what you copy there shows up on your phone
- **Saves when you open it**: every time you open or return to Copymunk it reads the clipboard and saves anything new; iOS may ask whether to allow the paste first (you can turn this off and use the system Paste button instead)
- **Share sheet**: select text, a link or an image in any app and share it to Copymunk, optionally straight into a Pinboard
- **Quick Save**: tap the Control Center control; on iPhone you can also use the Lock Screen control, the Action Button (iPhone 15 Pro and later) or Back Tap
- **Widgets and Shortcuts**: a Recent Clips widget for the Home Screen, and "Save Clipboard" in Shortcuts and Siri
- **Cards**: tap to copy, swipe right to pin, swipe left to delete, touch and hold for more
- **iPad**: sidebar and card grid, drag cards into other apps, and hardware keyboard shortcuts

## Keyboard shortcuts

| Action | Shortcut |
| --- | --- |
| Open / close the panel | `⇧⌘V` (global, customizable in Settings) |
| Move between cards | `←` `→` |
| Copy the selection and return to the previous app | `↩` or double-click the card |
| Select a card | Click the card |
| Copy as plain text | `⇧↩` |
| Copy the Nth card | `⌘1`–`⌘9` |
| Cycle filters | `⇥` / `⇧⇥` |
| Preview the selection | `Space` (when the search field is empty; while typing it inserts a space) or `⌘Y` |
| Pin to a Pinboard / unpin | `⌘P` |
| Search | just start typing (`⌘F` jumps back to the search field and selects it) |
| Delete the selection | `⌘⌫` |
| Close the preview / clear the search / close the panel | `Esc` |

## Building from source

Requires Xcode 26 or later; the app itself runs on macOS 14 and later. There are no third-party dependencies to fetch.

```bash
git clone https://github.com/VibeMage/copymunk.git && cd copymunk
xcodebuild -project Copyo.xcodeproj -scheme Copyo -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
open build/Build/Products/Release/Copymunk.app   # or copy it to /Applications
```

This skips code signing, so you don't need a developer account; iCloud sync isn't available in an unsigned build.
To run it from Xcode instead (⌘R), open `Copyo.xcodeproj` and set up your own signing first, as described below.

The iOS / iPadOS app lives in the same project (scheme `Copyo iOS`, iOS 18+, sharing `CopyoCore` and the iCloud data with the Mac app). To build it for the simulator:

```bash
xcodebuild -project Copyo.xcodeproj -scheme "Copyo iOS" -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

The project uses Xcode's automatic signing, with the maintainer's Team filled in. To sign with your own Team, switch it
under Signing & Capabilities in Xcode and replace the bundle IDs too: all six targets use `dev.vibemage.Copyo` or an ID that starts with it,
and those belong to the maintainer's team. With the bundle IDs replaced, you can also pass the Team in at build time:

```bash
xcodebuild -project Copyo.xcodeproj -scheme Copyo -configuration Release \
  -derivedDataPath build -allowProvisioningUpdates DEVELOPMENT_TEAM=<your-team-id> build
```

The `.entitlements` files also name an iCloud container and an App Group that belong to the maintainer's team, so signing with your own Team means changing those as well:

- **iCloud sync**: create your own container, use it in the entitlements and in `CopyoStore.cloudKitContainerIdentifier`, and turn on push for your App ID.
  To build without sync, remove the iCloud and push entitlements instead
- **iPhone and iPad**: the app keeps its history in the App Group and can't open it without one. Use your own group in the entitlements and in `CopyoStore.appGroupIdentifier`

These steps come from reading the project; a full build under another Team hasn't been tested.

Release packaging, local installs and the icon pipeline are covered in [docs/maintaining.md](docs/maintaining.md).

## Architecture

The project's targets: `Copyo/` is the Mac app, `CopyoIOS/` the iPhone / iPad app, `CopyoShareExtension/` the share extension,
`CopyoWidgets/` the widgets and Control Center control, `CopyoShared/` code the iOS targets share (the Mac app uses part of it too), and `CopyoCore/` the Swift
Package both platforms share (storage and the SwiftData models, ClipItem and Pinboard). Two more targets aren't part of the released apps:
`CopyoKeyboard/`, a keyboard extension that hasn't been released yet, and `CopyoIOSUITests/`, the iOS UI tests. The Mac app is laid out like this:

```
Copyo/
├── App/        app entry point, menu-bar residency (NSStatusItem)
├── Services/   clipboard polling, writing back to the clipboard and returning focus to the previous app, global hotkey, iCloud sync, icon color extraction, thumbnail cache
├── Panel/      the floating panel (NSPanel + SwiftUI): card flow, search, filters, the preview child window and the “Copied” toast
└── Settings/   Settings window (General / Sync / Shortcuts / History / About)
```

Implementation notes:

- macOS has no notification API for clipboard changes, so `ClipboardMonitor` polls `NSPasteboard.changeCount` every 0.3s (what every clipboard tool does)
- Text wins over images when capturing: apps like Excel and Numbers put an image rendering on the clipboard alongside the text you copied, so the entry has to be recorded as text
- The global hotkey uses Carbon `RegisterEventHotKey`, with zero third-party dependencies; the app does not use the Accessibility permission
- Storage is SwiftData (SQLite); images go through `externalStorage` plus SHA-256 deduplication and a thumbnail cache
- Sync has two mutually exclusive channels: the folder option merges snapshots (iCloud Drive or any shared directory works,
  no paid developer account needed, but deletions are not propagated); the iCloud option has SwiftData mirror straight into the CloudKit
  private database, syncing additions, edits and deletions in full. Both use the same `Copyo.store`, and only one is ever active at a time

## Contributing

Issues and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md); each pull request asks you to tick a box agreeing to the [CLA](CLA.md).

If Copymunk saves you some time, a ⭐ on GitHub helps other people find it.

## License

[GPL-3.0](LICENSE)
