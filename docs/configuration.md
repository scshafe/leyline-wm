# Configuration

User data lives under `~/.config/leyline`. Package updates preserve it. Installation
creates `config/borders.json` (default palette) and `config/leylined-settings.json`
(management ON, no per-Space choices) only when they are absent; keymaps and other
resources stay in the installed package.

| Path relative to the user-data root | Purpose |
|---|---|
| `config/preferences.json` | Shortcut and native drag preferences, created on first Apply |
| `config/borders.json` | Border corner radius and role colors |
| `config/leylined-settings.json` | Global desired ON/OFF and per-Space choices |
| `state/leylined/journal.jsonl` | Authoritative layout checkpoints and effect evidence |
| `runtime/` | Local socket and resident logs |

## Settings

Open **Settings…** from the menu bar. **Apply** saves one tab and updates
the resident while it runs. **Revert** reloads that tab from disk. **Defaults**
stages the original choices for review. If the file has changed elsewhere,
revert before saving. Closing the window discards unapplied changes.

**Shortcuts & Behavior** maps physical US letter keys to the shipped actions.
Choose a shared modifier combination and one letter per action. Restart always
uses Control and Option. The unmodified keys in Move and Resize stay the same.
Disabling edge tiling stops Leyline from following native drags. Turning off
learning alone keeps tiling and stops drag pressure from setting a new minimum.
A smaller real window can still disprove an old minimum. macOS constraints
still apply and verified placement results can update the saved minimums.

The defaults in `config/preferences.json` are

```json
{"keys":["h","j","k","l","a","m","r","s","d","c","r"],"modifier":0,"tile":true,"learn":true}
```

Letters follow the order left, down, up, right, toggle Space, move, resize,
swap, drop, rotate and restart. Modifier values 0 through 3 select ⌃⌥⇧⌘, ⌃⌥⇧,
⌃⌥⌘ and ⌃⇧⌘. Invalid input keeps the last valid configuration or the defaults
at startup. Correct the file and choose Revert. Global and per-Space management
choices remain separate.

## Appearance in 1.5

The three independent measurements in **Settings → Appearance** use whole
logical points. All three default to 1. **Island preset** stages 2/12/12.
Review the two-window preview and choose **Apply** to use it.

| Setting | Key | Range | Effect |
|---|---|---|---|
| Border thickness | `border_thickness` | 0–12 | Width of the ring. Zero hides rings. |
| Window spacing | `window_gap` | 0–64 | Total gap between adjacent window frames. |
| Screen edges | `screen_edge_gap` | 0–64 | Margin inside each usable display edge. |

A 2-point ring in a 12-point gap leaves 10 points of desktop between the
focused window and its neighbor. A thicker ring draws the excess inside the
window if it runs out of room. Changing thickness leaves tile positions alone.
Changing either gap recalculates the layout. App minimum sizes can constrain
the available space.

The margin starts below the menu bar or notch. A visible Dock may overlay
windows. Leyline does not reserve a Dock strip or
change Dock preferences. Turning management OFF removes its borders.

You can also edit
`~/.config/leyline/config/borders.json`:

```json
{
  "border_thickness": 1,
  "window_gap": 1,
  "screen_edge_gap": 1,
  "border_radius": 12,
  "colors": {
    "focus": "0xff39ff14",
    "resizing": "0xffff8c00",
    "moved": "0xff2962ff",
    "move_to": "0xffff5fa2",
    "drop_edge": "0xffffd400"
  }
}
```

`border_radius` (0–512) controls corner rounding. Colors use `0xAARRGGBB`.
A missing or malformed color uses its default. At startup, invalid geometry,
an unreadable file, a non-object or a file over 64 KiB blocks readiness.
Invalid edits after startup retain the last valid appearance and spacing.
Correct the file and choose Revert to reload. Leyline ignores legacy `width`
and `global_gutter_width` settings.

## Management preferences

Prefer the menu and Hyper + A to edit ON/OFF state. The settings file uses schema
`leyline/resident-settings/v1`, with `desired_running` and `spaces_enabled`.
Space keys are observed macOS
UUID identities; never substitute display numbers or a guessed Space index.

Malformed or unreadable settings block readiness. They do not silently enable
management. OFF Space layouts remain stored and reconcile against fresh windows
when re-enabled. Do not delete the journal while the resident is running.

## Keymap and development paths

Package resources include `keymap/global.json`, `keymap/modes.json` and `keymap/decode-us.json`. They define the supported native routes. The installed
package is not a general command registry or keyboard remapper; use the documented
shortcuts and optional external Caps Lock mapping.

Developer and isolated-test roots can be selected with `LEYLINE_HOME` (resource
root), `LEYLINE_ROOT` (user-data root), `LEYLINE_CONFIG_DIR` (configuration directory)
and `LEYLINE_RUNTIME_DIR` (socket/log directory); `LEYLINE_CORE_SOCKET` points the
CLI client at another socket. Use absolute paths. See
[development](development.md) before changing process roots or signing identities.
