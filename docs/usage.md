# Usage and shortcuts

Leyline automatically tiles eligible, resizable windows in enabled visible desktop
Spaces. New Spaces default to ON. Click the Leyline icon in the macOS menu bar to
see readiness, select a managed window or stop management. The tiled-window icon is
empty when management is OFF, green when ON and red when an error needs attention.
The icon follows the focused Space automatically, including while the menu is
open. Failed readiness shows red; an intentional global stop or OFF Space shows
empty windows.

macOS full-screen windows live in separate system Spaces, outside Leyline's
desktop tiling. Exit full screen to manage that window. While one display shows a
full-screen Space, the other displays keep tiling, and that display's desktop
layout returns unchanged when you leave full screen. If observation remains
unavailable after the transition, choose **Restart Leyline** from the menu.

**Hyper** means Command + Control + Option + Shift. If you map Caps Lock to Hyper
with your preferred keyboard remapper, the shortcuts below become Caps Lock + key.
Leyline does not remap Caps Lock itself. Keyboard decoding follows physical US key
positions; see [configuration](configuration.md) for the checked-in keymap.

Choose **Settings…** in the Leyline menu to customize the modified shortcuts or turn off edge tiling. Select **Apply** to save the current tab.

| Default shortcut | Action |
|---|---|
| Hyper + A | Toggle management for the focused Space |
| Hyper + H / J / K / L | Focus left / down / up / right |
| Hyper + R | Enter resize mode; press again to exit |
| Hyper + M | Enter move mode; press again to exit |
| Control + Option + R | Restart management through the resident |

Hyper + A works on an identified OFF Space to turn it back ON. Turning a Space OFF
removes its management borders and leaves its window frames in place. Its ordinary
window shortcuts pass through; other enabled Spaces remain managed. A global
**Stop Leyline** releases all management shortcuts while retaining the menu.

When no managed window is focused, for example after closing a dialog, switching
Spaces or waking the Mac, the first Hyper + H / J / K / L press focuses a window
instead of moving: the managed window you focused most recently, else the one
under the pointer, else the one nearest the centre of the main display. The next
press moves from there. Hyper + R and Hyper + M still need a focused managed
window, and the shortcuts keep passing through while the focused window is on an
OFF or full-screen Space.

## Resize

### Mouse and trackpad

In normal mode, drag the edge between two tiles using the native macOS
resize cursor. Neighboring tiles follow the shared divider. Drag a corner
where two dividers meet to adjust both. On release the window fits back
into the available tile. Display edges stay fixed. A title-bar drag moves
the window normally and does not rearrange tiles.

To teach a minimum, start with a larger window and shrink it until it stops.
Continue moving inward another 18 points or more while the edge stays still
for at least 80 ms, then release. Width and height are learned separately
for that application across Spaces. Stopping at a preferred size saves the
split without teaching a minimum. Dragging smaller than a stale minimum
clears it, even when another window of the same app is larger.

### Keyboard

Enter with Hyper + R, release the modifiers, then press H / J / K / L to move a
shared boundary by 40 points. Adjacent windows resize together. At a display wall,
Leyline adjusts the opposite interior boundary. Known application minimum sizes
limit movement: when a step cannot move, the window whose minimum holds the
boundary is shaded red for a moment and resize mode stays active. The same
happens when an application refuses a smaller size: the boundary settles where
the window stopped and you can keep resizing.
Escape exits; completed resize steps remain applied. F20 (for example, sent by a keyboard
remapper) exits move or resize mode immediately.

## Move

Enter with Hyper + M. The focused managed window remains the source even if
ordinary focus changes. Windows stay still while you choose the destination;
solid rings show the source and cursor, and dashed outlines show the planned result.
The tinted destination and arrow badge show where the source will be inserted:
LEFT, RIGHT, ABOVE or BELOW the selected target or span. C rotates that cue; U/I
updates its extent with the selected scope.
If an edge cannot fit, a red **WON'T FIT** badge appears and move mode stays
active. Rotate with C or widen with U. Return/D cannot commit that unavailable
edge; Escape unstages it.

| Key in move mode | Action |
|---|---|
| H / J / K / L | Move the cursor; with an edge staged, walk its finite run |
| S or Return, without a staged edge | Swap with the cursor window |
| D | Stage an insertion edge; press again to confirm |
| C | Rotate the staged edge |
| U | Widen edge → contiguous run → owning parent |
| I | Restore the preceding narrower selection |
| Return, with an edge staged | Commit the displayed insertion |
| Escape | Unstage an edge; press again to exit |
| Hyper + M or F20 | Exit immediately |

A successful swap or insertion exits move mode. A changed source, Space, display
or stale preview can cancel the interaction; a replacement preview requires fresh
confirmation. Cross-display moves require both desktop Spaces to be concurrently
visible and enabled. Leyline cannot move windows into inactive Spaces.

### Example: two terminals above a browser

Start with two terminals stacked on the left and a browser filling the right:

1. Focus the browser, enter move mode and release the modifiers. Press H, J to
   select the lower terminal, then D, C, U, U. Check that the preview puts the
   browser across the bottom, then press Return.
2. Focus the lower terminal above the browser and enter move mode again. Press
   K to select the upper terminal, then D, C, C. Check that the preview places
   the source to its right, then press Return.

The terminals now share the top row and the browser spans the bottom. This
sequence assumes the stated starting layout; use the cursor and preview to
choose the corresponding windows when your layout differs.

### Example: two windows over one, to one beside two

With two windows across the top and one spanning the bottom, focus the top-left
window, enter move mode and press J, D, U, U. Check that the preview puts the
source on the LEFT at full height, then press Return. The other two windows stack
on the right. To go back, focus the lower-right window and press H, D, U, U; the
preview puts it BELOW, across the full width. The second U widens to the whole
display.

## Menus and recovery

The menu's status row shows readiness or the reason management is unavailable. The
next row turns management off or on for the focused Space, like Hyper + A. The
**Windows** submenu includes every managed window on the captured Space,
including a window obscured by crowding. Selecting one reveals and focuses it.
Open **Settings → Appearance** to adjust borders, window spacing and screen edges.
Choose **Island preset** and **Apply** for a two-point ring and twelve-point gaps.

If keyboard handling stalls, Leyline releases its shortcuts and any active mode so
keys reach applications again. A notice ("Leyline released keyboard shortcuts…")
appears for 3 seconds; press the shortcut again once the system recovers.

**Start**, **Stop** and **Restart Leyline** control management without removing its
launchd job. **Hard reset** quarantines the layout journal and rebuilds from fresh
observation. Use [troubleshooting](troubleshooting.md) before resetting.

If the resident or menu is unresponsive, open **Leyline Recovery.app** in Finder.
**Bounce** restarts the resident job, **Disable** removes it from the current login
session, and **Re-enable** restores it. Recovery preserves configuration and
journals and works without Accessibility or Input Monitoring.
