# Release notes

## 1.5.0

- **Settings → Appearance** lets you set the border thickness, space between
  windows and screen edge spacing independently. Preview changes before applying
  them. All three default to one point, preserving the 1.4 layout.
- Choose **Island** for a two-point border with twelve points between windows
  and around the screen. Changing only the border leaves window frames in place.
- Set thickness to zero to hide borders. Where a border would extend into a
  neighboring tile or beyond the usable screen, the excess draws inside the tile.

## 1.4.0

- Customize shortcut letters, modifiers, native dragging, pressure learning,
  border colors and corner radius in **Settings…**. Existing defaults carry over.
- Dragging samples motion up to 60 times a second. Leyline reserves space for
  button-up, coalesces pending movement and discards pressure after a reversal.
- Open **Permissions and Diagnostics…** for tiling guidance. Resetting saved
  layouts now asks for confirmation. Closed menus skip window selection checks.
- After wake, display or Space changes, Leyline checks the settled desktop.
  Activation can retry a window that refused placement after a 30-second cooldown.
- The resident records recent successful keyboard and pointer actions in
  `receipt_to_completion_ms`. These timings end at controller completion and
  exclude the time for pixels to appear. Trace storage now uses a circular buffer.
- Leyline and Recovery have distinct app icons.

## 1.3.0

- Open Permissions and Diagnostics from the menu bar to check both grants,
  reveal the installed copy, restart Leyline or copy a summary without titles.
- Dragging against a stationary edge skips redundant layout passes. Releasing
  the mouse still measures pressure and updates learned minimum sizes.
- The Developer ID build includes Recovery and Sparkle. It verifies the signed
  feed and update archive. Source builds continue to use manual updates.

## 1.2.1

- Removed the menu bar status tooltip that could linger over other windows.
  The status remains visible in the menu and available to VoiceOver.
- Focus changes now reuse the status icon when its state stays the same.

## 1.2.0

- Drag a tiled window by an edge or corner to adjust shared dividers.
  Neighbors follow the native resize. The resulting split is saved.
- Shrink a window and continue dragging inward against a stationary edge to
  teach its minimum width or height. An ordinary drag can clear a stale
  minimum even if another window of the same app is larger.
- Recovery no longer learns a larger minimum from repeated unchanged
  frames. On upgrade, Leyline removes old minimums within four points of
  a connected display's full or usable size on the corresponding axis.
  Other dimensions and settings are preserved.

See [Resize](usage.md#resize) for calibration and keyboard controls.
The universal archive is ad-hoc signed and unnotarized.

## 1.1.0

### Recovery after login, wake and desktop changes

- Leyline reads display geometry again on wake and restart. When a start cannot
  verify a layout, it keeps observing and retries. Display and Space changes
  get a second read to check that the desktop has settled.
- When Leyline can identify an unavailable application, window or display, it
  works on the rest of the desktop and preserves the affected layout. The menu
  names windows left untiled. Restart retries windows that refused their frames.
- Hidden Spaces retain pending work until they are visible and enabled again.
  Hiding or showing an application updates membership. A window-server check
  after activity can catch a missed notification.
- Granting missing permissions or restoring a valid, writable journal can
  resume management automatically. Stop remains in effect until you start again.
- Local recovery records survive a restart. See [diagnostics](troubleshooting.md#diagnostics-and-reports)
  for their location and contents.
- Fixed a startup race that could leave the keyboard tap off, a stale minimum
  size that could collapse a split for one layout pass, and an empty minimum
  size that could make an unchanged restored layout look changed.

Recovery still waits when no safe layout can be established. Full verification
of physical keyboard input, wake timing and live Intel use remains outstanding.
The universal download is ad-hoc signed and unnotarized. macOS may require
renewing Accessibility and Input Monitoring after updating.

## 1.0.10

Changes since 1.0.9:

- Fixed: switching to another app while Leyline was starting could stop it at
  "Recovery needed" with shortcuts off. Leyline already planned again when an
  app activated or quit during startup, but not when that also opened or closed
  a window. It now plans again on the current windows, at most three times.
- Added: each window resize or move that an application takes longer than 100 ms
  to answer is now recorded in `ley resident trace` (`ax_write_timed_out`), with
  whether the application answered.

## 1.0.9

Changes since 1.0.8:

- Fixed: Messages could still stop Leyline at "Recovery needed" during startup.
  While Messages was busy applying a new size, Leyline's check of the window
  timed out as well and ended the wait early. Leyline now keeps checking for the
  full 300 ms.

## 1.0.8

Changes since 1.0.7:

- Fixed: a full-screen window on one display stopped tiling on every display, and
  Leyline could stay at "Starting" until the window left full screen. A display
  showing a full-screen Space now sits out on its own: the other displays keep
  tiling, and that display's desktop layout returns unchanged when you leave
  full screen.
- Fixed: an application that took longer than 100 ms to answer a resize, such as
  Messages, could stop Leyline at "Recovery needed" even though the window took
  the new size. Leyline now reads the window back, and a size or position that
  landed counts as applied.
- Fixed: an application refusing a resize step ended resize mode. The mode now
  stays active, and the refusing window is shaded briefly.
- Fixed: a recorded minimum size that was too large could hold a boundary for
  good. A layout pass or resize step now lowers a minimum when the application's
  own tiled window already stands below it.
- Added: when a resize step cannot move, the window whose minimum size holds the
  boundary is shaded red with a MIN WIDTH or MIN HEIGHT badge.

## 1.0.7

Changes since 1.0.6:

- Fixed: Leyline could stay at "Starting" after login and never tile. A panel
  that an application attaches to one of its windows, such as a browser's
  toolbar panel, is not exposed to Accessibility, and Leyline waits until every
  visible window is identified. A panel attached to an identified window of the
  same application is now recognised through that window and left alone.
- Fixed: choosing **Start Leyline** or **Restart Leyline** while Leyline was still
  starting could stop it at "Recovery needed" until the next restart, with a
  status that did not name the cause. Start and Restart now wait the way startup
  does and finish when the windows can be read. `ley ctl start` reports `failed`
  with `startup_pending: true` while that wait continues.

## 1.0.6

Changes since 1.0.5:

- Fixed: after an update, shortcuts could do nothing while the icon stayed green.
  macOS creates the keyboard tap without Input Monitoring but delivers no key
  events to it. Leyline now detects that and shows a red icon naming Input
  Monitoring. See [troubleshooting](troubleshooting.md) for the re-grant steps.
- Fixed: windows could stay at their old sizes after a layout change until some
  later window event. A layout pass that lost a race with another change, or that
  saved its layout and then failed to move the windows, is now planned again, at
  most three times.
- Fixed: pressing Hyper + M or Hyper + R while windows were still moving into
  place could enter the mode and immediately leave it.
- Fixed: closing a window sometimes left no window focused, because the record of
  the last focused window had been dropped when it was saved at the same moment as
  another change. The record is now saved again.
- Fixed: holding Hyper + M or Hyper + R switched the mode on and off repeatedly,
  and a key held while its mode ended could type into the application. A held
  key now acts once, except for focus, resize and cursor steps, which repeat.
- Fixed: a number too large to be an integer, or deeply nested JSON, in a settings
  file or a socket request could crash Leyline. Both are now refused.
- Fixed: `brew install` failed for macOS account names that are ordinary words,
  such as `user` or `test`.
- `ley test` refuses a test binary older than the sources and `ley test all` runs
  every stage. The release packager refuses uncommitted changes.

## 1.0.5

Changes since 1.0.4:

- New: Hyper + H / J / K / L work when no managed window is focused, for example
  after closing a dialog, switching Spaces or waking the Mac. Until now the keys
  passed through to the frontmost app and only a click brought a window back. The
  first press now focuses a managed window: the one focused most recently, else
  the one under the pointer, else the one nearest the centre of the main display.
  The next press moves from there.
- Hyper + R and Hyper + M still need a focused managed window, and the shortcuts
  still pass through while the focused window is on an OFF or full-screen Space.
- Limits: the automated checks cover the claim rules and the choice of window.
  The pointer rule has not been checked against a physical key press.

## 1.0.4

Changes since 1.0.3:

- Fixed: closing a window could leave the remaining windows at their old sizes,
  and a newly opened window could stay untiled. The layout was saved, but the
  moves that applied it were cancelled when another window change arrived at the
  same moment, and Leyline treated the saved layout as already applied. It now
  checks the actual window frames and applies the layout again.
- Fixed: after switching Spaces, the previous Space's focus border could flash
  over the new Space for a moment. Each border now stays on its window's Space.
- Fixed: after the Mac woke from sleep, a border could be drawn only part way
  around its window until the next mode change. A border that is shown again is
  now redrawn in full.
- `ley resident trace` records whether the window list was complete and why not,
  so a refused layout names the missing information.

## 1.0.3

Changes since 1.0.2:

- Fixed: Leyline could stop at "Recovery needed" during startup when an app quit
  while startup was moving windows into place. Quitting an app reports the next
  app's activation and the quit a few milliseconds apart; the quit cancelled the
  startup moves, and startup treated that as a failure. It now plans again, as it
  already did for a Space switch, while the windows and Spaces are unchanged.

## 1.0.2

Changes since 1.0.1:

- Fixed: a new window whose minimum size did not fit beside the window it was
  placed with was stacked on top of that window. It now splits the tile, and the
  split lines move to make room, or it overlaps the window it was split from.
  Only a window whose minimum is larger than the display still stacks.
- Fixed: a newly launched window could stay untiled until another app was
  activated. A short-lived launch window that Accessibility never lists no longer
  leaves the world incomplete after it closes, and an app that does not yet answer
  Accessibility right after launch is retried at 100, 500 and 2000 ms instead of once.

## 1.0.1

Changes since 1.0.0:

- Borders are fixed at 1 point; the border-width setting and its menu override are
  removed. An existing `width` or `global_gutter_width` key is ignored.
- The menu-bar icon reflects the focused Space: empty when OFF, green when ON and
  red when an error needs attention.
- Move previews show the insertion side and destination; an edge that cannot fit
  shows **WON'T FIT** and keeps move mode active.
- Directional focus keeps working after recovery renews window identities.
- Fixed: Hyper + A never fired because the US decode table lacked the A key.
- Fixed: new installs seeded border colors in a shape the renderer ignored, and
  the Windows menu did not show application names.
- A window whose minimum size exceeds its tile gets room by moving split lines,
  inner splits before the main split. When no cut fits every known minimum, the
  lines that can still move do and the window overlaps the window it was split
  from, keeping its unshared edges, or, when that cannot hold it, its neighbours,
  instead of collapsing the display into one stack. Only a minimum larger than the
  display still stacks. Leyline learns the minimum of a window that refuses any shrink.
- Fixed: directional focus skipped a window that overlapped the focused one.
- Fixed: an app with enhanced accessibility enabled could ignore window moves.
- Fixed: resizing one half of a split line could swap the windows below it.
- Fixed: Leyline stopped at startup ("Recovery needed") when an app refused to
  shrink to its tile; that confirmed shortfall now counts as a completed start.
- Fixed: after an app quit or launched, Hyper + M and Hyper + R could refuse
  until another window opened. A layout pass that loses a commit race is now
  replanned, and a refused command schedules the owed repair.
- Fixed: an app launching or quitting could undo window moves by re-tiling the
  Space in window-ID order. A window of the same app that still covers its tile
  keeps it when Leyline renews window identities.
- Fixed: a window already at its minimum size could fail to have that minimum
  learned when its other side was one point short, turning the menu-bar icon red.
- Fixed: moving a window to another Space in Mission Control left its old Space
  untiled until you switched away and back. Leyline now re-tiles that Space when
  the window server reports the move.
- Fixed: Leyline could stop at startup ("Recovery needed") when an app settled
  one point from its tile, such as a 960-point minimum width asked for 959.
- Move mode's U now widens up to the whole display, so one move turns two windows
  over one into one window beside two, and back.
- Fixed: after some moves, closing a window or the next layout pass could fail
  and turn the menu-bar icon red, because a split line was stored as overlapping
  pieces. Existing layouts with such lines recover.
- Fixed: a running app that macOS lists without a process (Xcode's Device Hub
  can stay that way for hours) stopped all tiling with "world observation
  incomplete" on every Space.
- Windows with a fixed aspect ratio, such as the iOS Simulator's device window,
  stay untiled. Leyline learns the application the first time a window refuses
  its tile's shape, instead of stopping at startup ("Recovery needed").
- Removed CLI commands: `ley perf` (the resident publishes no distributions),
  `ley validate`, the top-level `ley trace` (use `ley resident trace`) and
  `ley ctl recovery` (use Leyline Recovery.app).

## 1.0.0

Version 1.0.0 is the official initial feature baseline.

- One native resident owns management, keyboard input, observation, journaled
  effects, borders, previews, settings and menu controls.
- Automatic largest-cell tiling, fixed even reclaim and application minimum-size
  handling preserve managed members, including constrained crowding.
- Directional focus spans visible displays; resize moves shared boundaries;
  move mode previews exact swap and edge/span insertion targets.
- Hyper + A toggles the focused desktop Space and can re-enable an OFF Space.
  ON/OFF preferences persist per identified Space.
- Borders default to 1 point. Their width controls full display-edge allowance
  and one shared gap. Tiles fill below menu/notch space through the bottom edge.
- The Windows menu reveals every managed member, including obscured windows.
- Independent Finder recovery can restart, disable or re-enable the resident.
- Universal app packages include `arm64` and `x86_64` slices for Leyline and Recovery.
- App installation and the Homebrew source recipe preserve local settings.
- Public source starts with one fresh baseline commit and tag `v1.0.0`, using
  generic contributor metadata and excluding private development history.
- The public project and Homebrew tap use the publisher's chosen GitHub account.
  Public ownership is disclosed; private paths, user state and credentials are excluded.
- The project and packaged resources use the [MIT License](../LICENSE).

### Supported scope and limitations

macOS 14 or later is required. Universal binary slices, automated native suites
and package installation are checked on Apple Silicon and Intel macOS runners.
Live Intel desktop integration remains untested. Keyboard decode uses physical
US key positions. Hyper is Command+Control+Option+Shift; optional Caps Lock mapping
is external.

Management applies to eligible resizable windows in enabled, concurrently visible
ordinary desktop Spaces. Fullscreen/system Spaces, inactive-Space transfers and
programmatic OS Space changes are unsupported. Space identity/observation failure
releases management instead of guessing membership. Application AX behavior and
minimum sizes can constrain or refuse a requested layout. A visible Dock may
overlay tiled windows.

Automated suites establish their model, protocol and recovery boundaries. Version
1.0.0 does not claim physical-keyboard latency, scanout, cross-login Space identity
or induced-wedge recovery certification across every hardware/application scene.
Engineering budgets are documented in [responsiveness](contracts/event-driven-responsiveness.md).
The prepared universal app archive is **ad-hoc signed and unnotarized**. It is not
a Developer ID release. Install through the [Homebrew tap](https://github.com/scshafe/homebrew-tap)
or download the archive and matching checksums from the
[release](https://github.com/scshafe/leyline-wm/releases/tag/v1.0.0).
