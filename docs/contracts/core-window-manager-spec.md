# Core window-manager contract

Leyline 1.2.0 manages eligible tiled windows, borders, move previews and controls
in one native `leylined` resident. On-demand CLI clients and the independent
Finder Recovery app do not own layout authority.

## Authority and identity

One ordered Controller → Planner → Effector path authors window state. The pure
model imports no platform UI frameworks. Input, application/window notifications,
Space/display changes and configuration events supply observations; presentation
consumes immutable committed snapshots.

A window target is bound to PID, window number, lifetime generation, observation
epoch and Space/display context. Titles and application labels cannot establish
identity. Every request retains its admission receipt, request ID, generation and
target context. Stale completions cannot mutate newer authority or revive a mode.

A layout needs complete evidence for its managed scope. A partial read can
never authorize an empty layout. The observer may isolate a named application,
window, display or Space only when it can independently verify the remaining
scope. An excluded display must be absent from geometry, Space contexts, window
rows and focus together. Missing or ambiguous identity outside that boundary
keeps the desktop waiting. Only identifiable, enabled visible ordinary desktop
Spaces receive layout effects. Inactive, OFF, isolated and native full-screen
partitions keep their saved state without background authoring.

This contract states when Leyline must not act. When it must act again, and what
may stop it, is set by [convergence and recovery](convergence-and-recovery.md).
Where the behavior described here falls short of those expectations, that document
lists the gap.

## Automatic layout

Every eligible window belongs exactly once to its Space partition, including
nested members and obscured overload members. Ineligible windows are ignored.
New windows are inserted into the largest available recursive cell, splitting its
longer dimension. Equal choices are deterministic. Ordinary insertion preserves
unrelated ownership and boundaries.

Known application minimum sizes compose upward through nested owners. A common
cut must satisfy the source and every surviving participant along the split axis.
When no cut in the cell fits both floors, automatic adoption still splits it at the
middle and leaves the floors to the re-cut or overlap below; a floor wider than the
cell's other side is handled the same way. Only a newcomer whose floor along the
split axis exceeds the display joins an overload leaf, which retains all members at
a shared footprint; the Windows menu makes each member selectable.

When a known minimum later exceeds a window's tile, lines move the least distance
that lets every known minimum fit, inner splits before the lines bounding their
parcel; the partition's structure and bindings stay. When no cut fits every known
minimum, the lines that can still move do and the rest stay. The window grows across
the cut that splits its own band (the cut no longer than the tile's side), keeping
the edges it does not share, so it overlaps only the windows that cut separates;
when that region cannot hold it, it grows from the display edges it touches over its
neighbours. Only a minimum larger than the display falls back to an overload leaf. Manual move or resize operations
never increase how far a window extends outside its tile; with no feasible cut they
refuse without changing the layout.

Close/minimize/removal reclaims only the affected owner using the fixed even
policy, subject to geometry, minima, pinned boundaries and conservation. Preserve
valid managed focus; otherwise prefer the eligible absorber, then the most recently
confirmed eligible survivor. See [reclaim](reclaim-policy.md).

## Geometry and borders

The border width is fixed at 1 point. This reserves 1 point at the display perimeter
and one shared point between adjacent windows. The active outside stroke fits that
shared buffer. Nested owners apply no additional spacing. OFF Spaces have no
management borders. Target origins and opposite edges are rounded together.

The tiling canvas covers the display below the menu bar/notch and includes the
Dock area; a visible Dock may overlay it. Border decoration derives current window
identity, frame, role and Space activation from the same committed revision.
Ignored, minimized, destroyed, stale and OFF windows receive no management border.

## Interactive operations

Directional focus ranks eligible presented windows across the stitched visible
display surface, direct before wrap, with deterministic ties. Success requires
confirmed target focus. Without managed focus the first press focuses the
[navigation anchor](../focus-domain.md) instead of ranking. See
[spatial navigation](spatial-nav-algorithm-spec.md).

Resize moves a complete collinear shared boundary by 40 points per admitted nudge.
At a canvas wall it uses the opposite interior face with the same signed direction.
At most one effect and one accumulated desired-state intent are outstanding. Key-up
preserves already admitted displacement; Escape retains completed steps.
A nudge that known minimum sizes stop is a `noop` (`divider_at_constraint`): it authors
no model state, journal record or effect, and the mode is retained. The published world
names the windows holding the boundary in `resize_blocked` for 450 ms, and presentation
shades them from that revision alone. A nudge whose size an application refuses keeps its
honest `failed` (`minimum_constraint`) result, names the refusing window the same way, and
does not end the held resize: the mode survives the learned-minimum replan of its own
partition while membership, Space and display geometry are unchanged.

Move captures a managed source and a useful legal destination context. Cursor,
swap, single-edge insertion, contiguous-span insertion, commit and cancel share
one immutable candidate. The preview and commit use exactly its rounded target
frames, participant identities and base provenance. A changed base removes the
preview; at most one safe rederivation can publish a replacement requiring fresh
confirmation. See [move mode](move-mode-spec.md).

Hyper + A toggles only the captured focused Space and remains available there
while OFF, under complete trusted observation. A held chord toggles once. A queued
press cannot retarget a newly focused Space. Global OFF releases management input,
active observation, effects and overlays while keeping the resident menu available.

## Commit, effects and results

A journaled transition establishes the authoritative intended model. External AX
writes are bounded attempts, not proof of a landed frame or focus. Effect readback
must match the original lifetime/context and requested compound goal. Multi-window
writes are not physically simultaneous merely because their logical plan is atomic.
Partial effects retain their actual outcome and committed checkpoint. An
event-driven layout pass that lost a commit race, was fenced between planning and
issue, or committed its layout and then failed to land it, is planned again against
the newer world, at most three times;
a minimum or fixed-aspect shortfall keeps its own single replan. The startup layout
pass follows the same bound: contention that cancels it (an app activating or
quitting, a Space switch) plans again on a fresh baseline even when that contention
changed the visible windows, and readiness is verified against the world the
fresh plan saw.

Public results are `accepted`, `noop`, `refused` or `failed`. Refusal makes no
mutation. Failure identifies genuine unlanded effects rather than pretending to
roll back the world. Request replay is idempotent. Corrupt durable state blocks
authority; hard reset quarantines it through the resident maintenance owner.

A native resize observes left-button events without consuming them. Match a
real change in size with a fixed opposite edge, identity and visible Space.
The planner moves only the grabbed faces and omits the held window from live
effects. On release, fit it to the saved arrangement. After a shrink greater
than four points, at least 18 points of additional inward travel against an
unchanged edge for 80 ms can teach that axis. Smaller native frames can
invalidate an old minimum independently of other windows.

Automatic recovery requires actual per-axis shrink progress followed by a
separate identical confirmation to raise a minimum. An explicit keyboard
request can also establish a constraint through a repeated refused write. Cached no-op values, early mismatch and
observation failures cannot teach a floor. A known-floor self-heal requires actual
successful writes and later exact-identity observations. At most one bounded
constraint replan follows the original failure.

A recorded floor is also disproved by observation, downward only. An application
cannot hold a window below its own minimum, so when every tileable window of an
application stands more than the learning hysteresis below its recorded floor on
an axis, and at least one of them is already a member of the visible arrangement,
a layout pass or a resize action lowers that axis to the largest of those sizes
and commits it with its plan. A newcomer's opening size, a window without a
positive frame, a floor past the usable display cap and a held move teach
nothing. Observation never raises a floor; a size the application later refuses
raises it again through the proof above.

A window that refuses its tile's shape through a refused identical rewrite,
staying above the target on one axis and below it on the other (a fixed aspect
ratio such as the iOS Simulator's device window), fails `fixed_aspect_constraint`
and adds its application to the durable `fixed_aspect_apps` set. Those
applications' windows stay untiled. A shortfall in only one direction is never
this evidence.

## Evidence boundaries

Keep input receipt, complete observation, pure plan, journaled commit, issued
setter, verified readback, renderer submission and physically visible change
separate. A frame setter that returns `-25204` (the AX messaging timeout) is
issued only if a readback within 300 ms shows the written size or origin moved;
a readback that also times out keeps the wait going until then. Otherwise it
fails as before. Each timed-out setter records an `ax_write_timed_out` trace event
with its outcome, wait and readback counts. Readback does not certify a visible frame; test fixtures do not certify
physical input or live recovery timing. See [model/layout correspondence](../model-layout-correspondence.md)
and [responsiveness requirements](event-driven-responsiveness.md).

Recovery remains independent of the resident socket and preserves local durable
state. Unsupported behavior includes inactive-Space transfer, non-resizable/system
windows, programmatic OS Space transfer, discretionary floating, manual stacking,
and a general desktop/widget/picker shell.
