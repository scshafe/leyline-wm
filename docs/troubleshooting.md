# Troubleshooting

Open **Permissions and Diagnostics…** in the Leyline menu for the current
status, suggested fixes and a check of both macOS permissions. The copied
report omits local application labels and window titles. For more detail run

```sh
ley doctor
ley resident health
```

A registered launchd job or live PID alone does not prove current observation,
Accessibility trust or an active input tap.

| Symptom | Check |
|---|---|
| Shortcuts do nothing | Global management, focused Space ON/OFF, Accessibility/Input Monitoring grants, and actual Hyper modifiers |
| Hyper + M or R does nothing, but H/J/K/L work | No managed window is focused. Press Hyper + H, J, K or L once to focus one, then enter the mode |
| Shortcuts do nothing after an update, with a red icon naming Input Monitoring | macOS still ties the grant to the previous build and delivers no key events. Remove Leyline from Input Monitoring, add `~/Applications/Leyline.app` again, then restart Leyline. Do the same for Accessibility if the icon names it |
| The menu stays on *Starting* | The desktop cannot yet be verified. Check the status row and `health.resident.unsettled_retry` in `ley resident`. Leyline retries automatically, with waits from 100 ms to 5 seconds. Restart requests a fresh read. |
| The menu shows *Recovery needed* | Restore the indicated permission, valid settings or readable and writable saved state. With management ON, Leyline checks again automatically. If macOS still withholds permission after an update, remove the old entry and grant access to the installed app again. |
| The icon is red while Leyline is *Running* | A layout pass still needs verification. Check `world.layout_unsettled.spaces`. The retry waits up to one minute between layout passes. Inactive Spaces resume when visible and enabled. |
| The menu shows *Not tiled: …* | That window would not take the frame Leyline gave it in three layout passes over at least 5 seconds while other windows did, so Leyline tiled the others without it. Activate its application after 30 seconds to retry with fresh window information, or choose **Restart Leyline** to retry immediately. Its row in `world.windows` carries `set_aside` with the reason. *(not readable)* after an application's name means Accessibility never listed that window, or reading its attributes kept failing, so Leyline finished reading the desktop without it. The line stays while that window is open, including on another Space; `world.observation.unreadable_windows` lists these, and Leyline admits one by itself at the next full read in which it can be read |
| Caps Lock + key does nothing | Caps Lock must be mapped to Hyper externally; test Command+Control+Option+Shift + key |
| Space toggle unavailable | The resident needs complete trustworthy identity for the focused ordinary desktop Space |
| A resize or move refuses | Application minima, stale observation, missing source/destination or an infeasible common cut |
| A window is hidden by crowding | Select it from the **Windows** submenu |
| A bottom/side Dock overlaps windows | Expected: the tiling canvas includes Dock space; choose your own Dock visibility preference |
| Saved state needs recovery | Inspect the diagnostic error; use a resident hard reset only when rebuilding state is intended |
| The menu icon is red | Open the menu: its status row names the problem, such as *Input Monitoring permission needed*, *Accessibility permission needed*, *Check Leyline settings*, *Window information unavailable*, *Display information unavailable* or *Desktop locked*. `ley resident health` reports `health.resident.controls.icon_state` and `unavailable_reason` |

## Recovery controls

**Stop Leyline** releases management while retaining the menu. **Restart Leyline**
restarts its capabilities against a fresh baseline: displays, Spaces and windows
are all read again, from any state. A Start or Restart issued
while the world is still incomplete keeps waiting in *Starting* and finishes when
the world completes; `ley ctl start` then reports `failed` with the reason and
`startup_pending: true` instead of a verified start. If the process or menu is
wedged, use Finder's **Leyline Recovery.app**. Bounce restarts the registered job;
Disable deregisters it for the login session; Re-enable restores it.

A soft reset preserves the authoritative journal. A hard reset quarantines it and
rebuilds after fresh observation. Preview maintenance through the CLI first:

```sh
ley ctl reset --dry-run
ley ctl reset --hard --dry-run
```

Apply only the reset you intend. The resident owns reset ordering; never clear its
journal by hand while it is active. Recovery failure reports the actual launchctl
or readiness problem rather than claiming a successful restart.

## Diagnostics and reports

`ley resident snapshot` and `ley resident trace` inspect current state and bounded
local diagnostics. They can include window/app metadata, local paths, Space/display
identifiers and timing. Review and redact output before sharing it. Report macOS
version, architecture, affected applications, reproducible steps and the relevant
error code; do not post your complete user-data directory or signing credentials.

The latest 128 recovery records live in `~/.config/leyline/state/leylined/recovery/`.
Each JSON record includes the time, status transition, failure reasons, retry count
and display and Space context. Records cover entering *Recovery needed*, waits
over five seconds and unverified layout passes. Sort by `epoch_ms`, since the
files rotate. `world.observation.isolation_failures` lists unavailable owners and
displays. A named failure may leave only that part of the desktop untiled.

The trace returns at most 128 events per page; pass the last `sequence` you received
as `from_sequence` (exclusive) to read the next page. Plan and outcome records carry
`world_complete`, `world_incomplete_cause`, `world_failure_code`,
`observation_failure_code` and `persistence_available`. `world_complete` is the
readiness the planner itself uses, and `world_incomplete_cause` names the condition
that made it false, such as `display_usable_frame_unknown:display=…`. An
`unsettled_retry` record marks each time Leyline read the desktop again by itself:
its `cause`, the `attempt` number and, when it waited for a layout pass or an
interaction to finish first, the reason in `held`. A `window_set_aside` record
marks a window Leyline stopped tiling, with its application, title and the reason;
`health.resident.effects.window_fault_strikes` counts the passes that blamed a
window before that, and `world.observation.unreadable_pending` counts the reads
that failed on a window not yet left out.

A failing automated test needs its exact source version, command and output.
Model fixtures, synthetic events and compositor samples do not prove a physical
keyboard path or scanout timing. See [privacy](privacy.md) and
[responsiveness requirements](contracts/event-driven-responsiveness.md).
