# Leyline

Leyline is a native macOS tiling window manager. One resident manages window
layout, keyboard shortcuts, borders, move previews and menu controls. An independent
Recovery app remains available when the resident is unresponsive.

- Native Settings for shortcuts, edge drags, minimum learning, colors and corner radius.
- Automatic tiling with directional focus, shared-boundary resize and previewed moves.
- Independent ON/OFF state for each desktop Space, toggled with **Hyper + A**.
- Fixed **1-point** borders with configurable colors, one shared gap between
  neighbours, and just enough room at display edges.
- A menu-bar icon per focused Space: empty when OFF, green when ON, red on errors.
- Full display coverage below the menu bar/notch, including the Dock area.
- Local configuration and layout state. Signed builds can check GitHub for updates.

**Hyper** means Command + Control + Option + Shift. Mapping Caps Lock to Hyper is
optional and handled by your keyboard remapper; Leyline does not remap it itself.

## Install

Requires macOS 14 or later. Open the [latest release](https://github.com/scshafe/leyline-wm/releases/latest)
and check the signing status and checksums. For releases with a notarized disk
image, open the DMG, drag **Leyline** into Applications and open the installed app.
The binary [Homebrew Cask](https://github.com/scshafe/homebrew-tap) uses the same
disk image when available.

```sh
brew install --cask scshafe/tap/leyline-app
```

Open **Permissions and Diagnostics** in the menu bar. Enable Accessibility
and Input Monitoring for the installed app, then choose **Restart Leyline**.
After switching from a locally signed copy, you may need to remove its old
entries in System Settings and add the new app. Updates preserve preferences
and learned minimums.

For a per-user installation with a CLI, download the universal ZIP, extract it
and run `./install.sh --start`. It installs both apps in `~/Applications` and
the CLI in `~/.local/bin`. To build from source with Swift 6 or newer, use
`brew install scshafe/tap/leyline` followed by `ley install --start`. Choose one
installation method to avoid conflicts between copies of the CLI. See
[installation](docs/installation.md) for migration, signing and removal.

## Use

| Default shortcut | Action |
|---|---|
| Hyper + A | Toggle the focused Space, including turning an OFF Space back ON |
| Hyper + H / J / K / L | Focus left / down / up / right |
| Drag a window edge or corner | Resize adjacent tiles together |
| Hyper + R, then H / J / K / L | Resize; Escape exits |
| Hyper + M | Move with exact destination previews; Return commits |

Click the Leyline icon in the menu bar to select a window or control
management. Use **Leyline Recovery.app** in Finder if the resident or menu stops
responding. See [usage](docs/usage.md), [configuration](docs/configuration.md) and
[troubleshooting](docs/troubleshooting.md).

Leyline manages eligible resizable windows in enabled visible ordinary desktop
Spaces. Fullscreen/system Spaces and inactive-Space transfer are unsupported.
Application minimum sizes may move split lines, make a window overlap the one it
was split from, cause crowding or produce an explicit refusal. Keyboard decode
uses physical US key positions. Version 1 does not claim measured physical latency
or compatibility certification for every Mac/application. See [release notes](docs/release-notes.md).

For contributors, start with [development](docs/development.md),
[the architecture](docs/architecture/leylined-core.md) and
[the documentation index](docs/README.md).

Released under the [MIT License](LICENSE).
