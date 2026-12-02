# Luminosus (Eos Edition) - Unofficial Eos Companion App

Luminosus (ETC Eos Edition) is the project title for a "companion app" for consoles of the ETC Eos family.
It can display and edit cue list, fire and react to cues and show fader banks including their labels.
It is possible to trigger music playback on specific cues and there are simple effects and Sound2Light
features that can easily be connected to the consoles functions like channels, submasters or groups.
It can also convert MIDI Note-, Program- and Control-Change-Messages to OSC commands.

It is designed for touch interaction and runs on Windows, Mac, Android and iOS.

## About this ETCLabs Project
Luminosus (ETC Eos Edition) is open-source software designed to interact with Electronic Theatre Controls products. This is not official ETC software.
ETC Support is not familiar with this software and will not be able to assist if issues arise.

We also welcome pull requests for bug fixes and feature additions.

# Download

The current release for Windows, Mac and Android and more information including the manual and changelog is available on the projects website: [www.luminosus.org](https://www.luminosus.org)

# Screenshot

![screenshot](https://www.luminosus.org/img/all_blocks.png)

# Building on macOS (Apple Silicon and Intel)

Luminosus builds natively for Apple Silicon (M1/M2/M3/M4, `arm64`) as well as Intel (`x86_64`) Macs with Qt 5.15:

```bash
brew install qt@5
./src/macos/build_macos.sh
```

The script builds for the architecture of the Qt installation in use (with Homebrew on an Apple Silicon Mac: `arm64`),
bundles the Qt frameworks with `macdeployqt`, signs the app (ad-hoc by default, which Apple Silicon requires to launch it)
and creates `build-macos-<arch>/Luminosus-macOS-<arch>.dmg`.

Options (environment variables):

- `ARCHS="x86_64 arm64"` builds a universal binary (requires a Qt build that contains both architectures).
- `QMAKE=/path/to/qmake` selects a specific Qt installation.
- `CODESIGN_IDENTITY="Developer ID Application: ..."` signs with the hardened runtime and `src/macos/Luminosus.entitlements` for distribution / notarization.

When building from Qt Creator instead, the same settings are applied by `luminosus.pro`; pass `LUMINOSUS_MAC_ARCHS="x86_64 arm64"` as an additional qmake argument for a universal build.

The GitHub Actions workflow in `.github/workflows/macos.yml` builds and uploads DMGs for both architectures.
