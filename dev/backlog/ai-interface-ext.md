# Extending the AI interface

We will include a new daily file in the logs that we expose to AI
agents: `settings.<UTC_DAY>.jsonl`. The values we will store should be
sufficient for consumers to reproduce the physiological calculations
from GlucOS: how much glucose a unit of insulin accounts for, how much
of the insulin on board is basal, and the added-glucose estimate. They
are:

  * Target glucose, both the profile target and the effective target

  * dosing multiplier

  * insulin sensitivity

  * basal rate

The insulin sensitivity and basal rate are the physiological values
_not_ the adjusted values that use the dosing multiplier. For the
target glucose we publish both. The effective target _does_ include
the adjusted value since this isn't being used to model physiology,
it's an algorithm setting. The profile target is there beside it so a
consumer can see where the target goes back to when the adjustment
ends, and can measure outcomes against the user's own goal.

These values are not sufficient to reproduce a dose. A dose also
depends on the PID gains, the low-pass filter setting, the max basal
rate, the shutoff glucose, the micro-bolus settings and the
integrator's accumulated error, and we are not publishing those in
this first cut.

## settings.<UTC_DAY>.jsonl

The file lives in `AiInterface/GlucOS/` next to the insulin and
glucose files and follows the daily record rules in
@dev/ai-interface.md: GlucOS is the only writer, rows are appended,
the <UTC_DAY> in the name is the append day, and GlucOS retains 90
days.

GlucOS appends one row for each loop tick that runs the dosing
calculation. The row holds the values that tick dosed with:

  - {at, cgmReadingAt, targetGlucoseInMgDl,
    effectiveTargetGlucoseInMgDl, dosingMultiplier,
    insulinSensitivityInMgDlPerUnit, basalRateInUnitsPerHour}

  - `at` is the time of the loop tick. `cgmReadingAt` is the timestamp
    of the CGM reading the tick ran on, which is the same value as
    `measuredAt` in `glucose.<UTC_DAY>.jsonl` and as
    `lastCgmTickHandledAt`, so the row joins to both. Both are Unix
    timestamps like the rest of the interface.

  - `targetGlucoseInMgDl` is the profile target: the settings target,
    which is what the tick would have dosed toward with no override.
    The unqualified names on the row are all profile values.

  - `effectiveTargetGlucoseInMgDl` is the target the tick dosed
    toward. While an override moves the target this is the override's
    target, and otherwise it equals `targetGlucoseInMgDl`. It is
    always present, like the multiplier, so a consumer needs no
    branch.

  - `dosingMultiplier` is the multiplier of the override in effect on
    the tick, after the override guardrails have clamped it. It is
    always present, and it is `1.0` when no override scales dosing.

  - `insulinSensitivityInMgDlPerUnit` and `basalRateInUnitsPerHour`
    are `learnedInsulinSensitivity(at:)` and `learnedBasalRate(at:)`
    from the settings, evaluated at the tick.

### How the dosing multiplier applies

The PID sizes its dose with:

```
basalRateInUnitsPerHour * dosingMultiplier
insulinSensitivityInMgDlPerUnit / dosingMultiplier
```

The multiplier applies to that dose sizing and to nothing else. The
integrator input, the biological invariant and the added-glucose
estimate all use the insulin sensitivity and basal rate as published.

### The two targets

We publish the resulting target and not an offset from the profile
target. An offset would mirror the dosing multiplier, but a consumer
that wants what GlucOS is steering toward would have to remember to
add it, and one that forgot would steer toward the wrong number. With
the resulting target a consumer reads one value.

The second field is "effective" and not "current" because the
interface already uses "current" for records still in motion, as in
`current_insulin_dosing.json`, and these rows are history.

### Basal rate and insulin sensitivity

We publish the value at the tick and not the schedule. The schedule's
four hour blocks are in the phone's local time, and a consumer reading
Unix timestamps cannot work out which block a tick fell in.

The basal rate here is the one the dosing algorithm uses. It can
differ from the scheduled rate behind the basal records in
`finalized_insulin_dosing.<UTC_DAY>.jsonl`, which is
`pumpBasalRateUnitsPerHour` today.

### Ticks with no row

A tick that skips writes no row. Open loop, a stale glucose reading,
stale pump data and a missing pump manager all skip before the dosing
calculation runs. Gaps are therefore expected, and GlucOS in open loop
publishes no rows at all.

A tick whose pump command fails after the calculation still writes its
row, because the calculation ran and the PID state moved on.

### What we leave out

The row does not name the override in effect. A consumer can see that
the target is adjusted and by how much, from the two targets, and that
dosing is scaled, from the multiplier. They cannot see which setting
did it or when it ends. That is enough to reproduce the calculations,
and it keeps the override policy names out of the interface.

## Implementation notes

The loop record store keeps the scaled basal rate and insulin
sensitivity for an override tick and not the multiplier itself, so the
export takes the multiplier from the pipeline. `PipelineOutputs` has a
new `overrideDosingMultiplier` for this, and the loop record store has
no column for it.

The loop writes the row itself, after it stores the tick and before it
advances `lastCgmTickHandledAt`, so a reader that waits for the marker
finds the row already there. The row does not wait on the loop record
store the way the marker does: it says what the tick calculated with,
which is true whether or not the tick was stored.

There is no dedup ledger and no retry. A tick happens once, so nothing
offers a row a second time, and a row whose append fails is a gap like
a skipped tick. For the same reason "Reset published data" does not
republish settings rows the way it republishes insulin and glucose.
They start again at the next loop.

The settings export runs no retention of its own. The insulin and
glucose exports already run it once a day, and they now prune the
settings files too.
