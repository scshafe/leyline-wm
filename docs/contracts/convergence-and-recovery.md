# Convergence and recovery expectations

The [core contract](core-window-manager-spec.md) states when Leyline must not act.
This contract states when it must act again. A refusal that protects the layout is
correct only if tiling resumes once its cause clears.

These are requirements, **not a description of the current implementation**. The
[gaps](#known-gaps) section lists where the code falls short. A change that touches
readiness, retry, refusal handling or lifecycle is judged against this document.

## Priority order

When two rules conflict, the higher one wins.

1. Never trap the keyboard and never lose a saved layout.
2. Recover without the operator.
3. Tile correctly.
4. Be fast.
5. Explain itself.

Refusing to act on doubtful observation serves rule 3. It may delay rule 2. It may
not defeat it: no refusal is final unless [Stopping](#e3-stopping) names its cause.

## Expectations

### E1 Resume

After login, wake, unlock, a display change or a Space change, Leyline reaches a
verified layout within 5 seconds of the desktop becoming readable, with no operator
action. Readable means Accessibility is trusted, the session is unlocked,
management is ON and the displays, Spaces and windows that are present can be read.
While the desktop is not readable Leyline keeps observing and keeps retrying. No
retry count ends the attempt.

### E2 Isolation

Something that cannot be read, or will not accept its frame, is set aside at the
smallest scope that contains it. Everything outside that scope is tiled normally.

| Cannot be read or placed | Set aside | Still tiled |
|---|---|---|
| One window | That window, left where it is | Every other window |
| One application | Its windows | Every other application |
| One Space | That Space | The other displays |
| One display's geometry | That display | The other displays |

The whole desktop is unavailable only when Accessibility is untrusted, the session
is locked, no display can be read or saved state cannot be written.

Setting something aside needs evidence that names it. A window is set aside for
refusing its frame only on one of two kinds of evidence, in three layout passes in
a row spread over at least the E1 bound:

- the read Leyline makes of every window after its last write found that window
  away from its target. A pass that ran out of time before that read blames
  nobody: a frame seen earlier may predate the write.
- the application returned an error for that window's frame. A write that only
  got no answer in time says the application was slow, not that the window
  refused.

A window earns its first strike only in a pass where another window did land, or
where it was the only one written; an error the application returned needs
neither. A desktop on which nothing lands is not evidence against any window and
sets nothing aside. A pass that fails while a mouse button is held counts against
nothing, because a window the operator is dragging is off its target by the
operator's hand.

A set-aside window keeps its place on screen and loses its tile. It is tried
again, from a count of zero, when the operator restarts Leyline, and the record
ends when the window closes or its application quits.

A named unreadable window may be temporarily excluded when its owner is
known and the rest of the desktop can be corroborated. Three failed reads over
at least five seconds establish a persistent unreadable entry. A successful
full read admits the window again. A focus read alone cannot admit it. If the
window had a saved tile, the Space retains its original checkpoint alongside
the temporary layout. The next complete view must validate identities,
geometry and membership before restoring that checkpoint. Leaving the visible
set alone is never proof of destruction.

### E3 Stopping

*Recovery needed* appears only for a cause the operator must act on:

- an Accessibility or Input Monitoring permission is missing;
- the settings file is invalid;
- saved state cannot be read or written.

It names that cause and the action that clears it. An operator Stop is *Stopped*,
not *Recovery needed*. Every other condition is a wait: the status is *Starting*,
observation continues and E1 applies.

While the preference is ON, a resident in *Recovery needed* watches for the
blocking condition to clear and resumes when it does. It cannot observe or
control other applications without permission. Stop cancels automatic recovery.

### E4 Record

Each of the following writes a record to disk that survives a restart:

- entering *Recovery needed*;
- a wait longer than the E1 bound;
- a layout pass that ended without a verified layout.

The record holds the status before and after, the chain of reasons down to the one
condition that was false, the display and Space topology at that moment and the
retry count. Diagnostics name the false condition itself, never a summary flag.

Each readiness question (is the desktop readable, is this window tileable) has one
definition. The planner, the effector, the lifecycle and the diagnostics all use it.

## Unfinished layout belongs to the Space

A layout that still needs doing is remembered against its Space, not against the
request that found it. The Space is marked unsettled when:

- an event changes its membership or geometry;
- a layout pass for it is refused, fails, is cancelled or is superseded;
- a frame write is not verified.

Only a verified pass clears the mark, or proof that the observed frames already
match. Each pass plans from the current world. An earlier plan is never replayed,
so nothing is queued: one mark per Space is the whole record of pending work. A
request running out of attempts does not clear the mark.

## Timers

This section refines the no-polling rule in
[responsiveness](event-driven-responsiveness.md#scheduling-invariants). A desktop
that is settled and matches its layout runs no layout timers. Three timers are
allowed, and an event or an unsettled mark arms each one.

| Timer | Armed by | Behavior |
|---|---|---|
| Settle re-read | A display, Space or wake event | Re-read until two consecutive reads agree |
| Unsettled retry | An unsettled Space, or a resident that is waiting | Waits start at 100 ms or less, grow to a cap and continue until settled. The cap is 5 seconds while a start is waiting or the desktop cannot be read, and 60 seconds while a running resident on a readable desktop only owes a layout pass. A genuine event resets the wait. One read runs at a time |
| Lost-event check | Window, application or Space activity | Compare the window server's window list with layout membership, using no Accessibility calls. A difference marks the Space unsettled |

No retry runs without either a new observation or an elapsed wait. The existing
trust poll, effect evidence deadlines and input watchdogs are unchanged.

## Manual recovery

One operator action recovers from any state, including *Recovery needed* and
*Starting*: the menu's Restart, its shortcut or `ley ctl restart`. It discards every
cached observation (display geometry, Space baseline, window handles), reads the
desktop again and applies the layout. It meets the lifecycle budget in
[responsiveness](event-driven-responsiveness.md#numerical-requirements).

Restarting in process and bouncing the process observe the same desktop and reach
the same result. A process bounce is needed only when the process itself is wedged;
see [independent recovery](resident-recovery-spec.md).

Automatic recovery is the same fresh read and layout pass, run by the unsettled
retry. It differs from the operator's action in one way: it does not stop input, so
a retry never interrupts a shortcut, and it holds while an interaction or a layout
pass is in progress. There is no second recovery mechanism.

## Accepted limitations

macOS gives no dependable signal for some conditions. Leyline does not add
per-application or per-case machinery for them. It sets the affected thing aside
(E2) and leaves the rest to the unsettled retry and to manual recovery.

- A window that refuses its frame stays untiled. Leyline does not move it again
  to test whether it will now accept its frame, because each
  probe moves the other windows to make room and back; an application that only
  hung for longer than the E1 bound while a layout was owed is therefore left
  untiled until the operator restarts Leyline.
- An application that is not answering has its windows untiled until it answers.
- A minimum size is learned only by attempting a frame.
- During login or wake the layout may be wrong until the desktop is readable.
- An event that is lost and not caught by the lost-event check is corrected by the
  next event or by manual recovery.

A fix that names an application, adds a reason to a retry list or widens a tolerance
first shows why the general path above cannot cover the case.

## Known gaps

### Limits in 1.1.0

- The five-second resume target is an acceptance requirement. Each attempt
  costs time in addition to the wait. A slow read, an interaction in progress,
  or waiting for the three-pass frame refusal rule can delay startup and input.
- A failure with no trustworthy owner, a desktop with no independently verified
  tileable window after isolation, or an ambiguous Space mapping keeps the
  desktop waiting. The resident never substitutes an empty layout.
- One silent application and a system-wide stall can look identical. A timed-out
  write without a corroborating landing cannot establish the first strike for a
  group of windows. With a lone target it can. A pass missing final readbacks
  cannot prove a mismatch. The resident retries inconclusive failures.
- Reuse of a healthy focus registration avoids unnecessary cancellation. A
  genuine identity change or degraded registration still fences concurrent work.
- The performance trace is in memory. The separate recovery log keeps at most
  128 records locally. A full writer queue, a crash before the write, or loss
  of access to storage can prevent a record from reaching disk.
- Automated lifecycle tests use simulated desktop and input adapters. They
  cannot certify the timing of physical wake, display reconnection or key events.
