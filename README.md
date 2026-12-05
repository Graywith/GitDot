# GitDot

[English](README.md) · [简体中文](README.zh-CN.md)

<img src="Resources/AppIcon.svg" alt="GitDot app icon" width="104">

**See what changed.**

GitDot is a lightweight, native macOS utility that displays Git status badges on files and folders directly in Finder. It runs in the menu bar and reads Git status without changing your repositories. It needs no account or network connection and collects no telemetry.

## What it does

- Shows clean, modified, staged, untracked, conflicted, and ignored items in Finder. Folder badges summarize changes inside them.
- Updates badges as the working tree or Git metadata changes.
- Monitors individual repositories or discovers repositories under selected project folders. Supports nested repositories and Git worktrees.
- Lets you pause monitoring, choose which badges to show, and optionally launch at login.

## Screenshots

![Finder showing status badges for untracked, staged, modified, and clean files, and for a folder with changes](Resources/Screenshots/finder-git-status.png)

![GitDot’s checklist showing an active repository, an enabled Finder extension, and received badge requests](Resources/Screenshots/gitdot-checklist.png)

## Requirements

- macOS 15 or later.
- System Git at `/usr/bin/git`. If it is unavailable, install Apple’s Command Line Tools with `xcode-select --install`.
- The GitDot Finder extension must be enabled to display badges.

## Install and use

1. The initial release is source-only. [Build GitDot from source](#build-from-source) to get `GitDot.app`.
2. Move `GitDot.app` to Applications and launch it. In **System Settings → General → Login Items & Extensions → Finder**, enable **GitDot Finder**.
3. Open GitDot from the menu bar. In **Repositories**, add an individual repository or a project folder.
4. Browse a monitored repository in Finder. Use **Checklist** to check the Finder extension and **General** to customize badges.

If badges do not appear, check whether another enabled Finder extension covers the same folders. GitDot can report missing badge requests, but macOS does not expose whether the badge was drawn.

Repository settings and status snapshots stay on your Mac. Diagnostic logs may include local file paths. Review logs before sharing them.

## Build from source

Use Xcode with the macOS SDK and Swift 6 support. Open `GitDot.xcodeproj` to inspect the **GitDot** scheme, which builds the app and embeds its Finder extension. Local builds use ad hoc signing by default and do not require an Apple Developer certificate:

```sh
xcodebuild -project GitDot.xcodeproj -scheme GitDot -configuration Release \
  -destination 'platform=macOS' -derivedDataPath build/Xcode build
```

The app is written to `build/Xcode/Build/Products/Release/GitDot.app`. Open it and enable the Finder extension as described above.

For public binary distribution, build with your own Developer ID Application identity, verify the app and its embedded extension, and [notarize the distribution](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).

## License

See [LICENSE](LICENSE).
