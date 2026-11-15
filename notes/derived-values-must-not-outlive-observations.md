**Six separate bugs in the effort engine were all the same mistake: a derived value continuing to exist, or being fabricated, after the observation behind it stopped.**

None were found by reading the code. Two came out of writing tests, four out of a
fresh-context review of code that already had a green suite. All six produced
confident wrong numbers rather than visible breakage, which is the whole problem
with this class of defect. The next sensor added to the model will offer the same
trap, so the shape is worth knowing.

The fix that resolves most of them structurally: **`nil` means "no claim"**.
`EffortReading.cadenceSPM`, `speedMPS`, `effortIndex` and `deltaPct` are all
optional, and the model is required to prefer saying nothing over saying
something it cannot support.

### 1. Staleness measured against the wrong clock

Speed's freshness was checked against the time of the last sample *of any kind*.
A phone reports cadence and speed as **separate samples** — separate sensors with
separate validity — so a steady stream of cadence-only samples kept a GPS reading
from minutes ago looking current. Each observed quantity needs its own staleness
clock. Not one per sample.

### 2. Smoothing across a gap

Exponential smoothing retained its accumulator through a pause in observations,
so the first reading after the gap was blended with the last one before it. A
runner who stopped during a sprint and resumed at a jog committed
`stopped → surging`. The value on each side of a gap is real; the average of them
is not.

### 3. An absent value treated as zero

With speed as the index, a missing speed produced `effortIndex = 0` and therefore
a delta of −100%. A GPS dropout would have read as total collapse and fired a
coaching clip at someone running perfectly well. Unknown is not zero.

### 4. A decayed estimate divided into a live one

`stepLength` took `speed ÷ (cadence/60)` where speed was a live GPS observation
and cadence was a *decayed* estimate of a pedometer that had gone silent. The
guard was only `cadence > 0`. Reproduced strides of 9m, 33m and **123m**, each
reported in the same reading as a plausible-looking 3.0 m/s speed.

Both inputs are now required to be currently observed.

### 5. The decay curve itself

Cadence decayed as `60000/gap` once observations went stale, ported from the web
prototype where peak-interval maths gave it for free. Three things wrong with it:
it inferred a **stop from silence**, when silence means the sensor died or the app
was backgrounded; it hardcoded the `stoppedEnterSPM == 20` threshold into the
constant `60000`, so retuning that config value silently moved the crossing; and
it had a cliff — at a gap of 1501ms a 170 spm runner read **40 spm**, so ticks
either side of a sample alternated between true and collapsed values, resetting
the sustain window forever. At 3-second sampling the engine never left `warming`
despite holding a locked baseline, a state the doc comment calls impossible.

The decay is gone. `CMPedometer` reports a cadence of *zero* when the runner
stops, so a stop is an observation, not an inference. Silence now makes cadence
`nil`. The brief's "do not port the prototype's step detection" applied here and
the port happened anyway.

### 6. Asymptotic smoothing never reaching an observed zero

Sixty consecutive observations of exactly `0.0` m/s left the estimate at about a
**nanometre per second**, which passed the `> 0` guard and produced a step length
of 0.4 nanometres. Relatedly, blending a standing cadence into a resumed one left
the runner reported as stopped for **twelve seconds** after resuming at full
cadence.

An observed zero is unambiguous and is now taken at face value, and resuming from
zero seeds fresh. Both discontinuities, both handled in `EffortEngine.blend`.

### The limitation that is no longer a limitation

An earlier version of this note recorded "when speed goes stale mid-run the model
degrades to no-claim rather than falling back to cadence" as an accepted
limitation. That was wrong to accept. The fallback case is reachable from the
**primary treadmill path**, not just from an outdoor GPS dropout: a typed-in belt
speed was being aged on the same 1.5s clock as a GPS fix, so it expired seconds
after being entered, the index had already latched to speed, and an observed 47%
collapse in cadence then read as `steady` with a deviation of `0.0`.

`EffortBaseline` now keeps **both** medians, and the index is chosen per reading
from whatever is currently available rather than latched at lock time. A stated
belt speed also never goes stale — it is the runner asserting a fact about the
treadmill, and indoors it is the only ground truth there is.
