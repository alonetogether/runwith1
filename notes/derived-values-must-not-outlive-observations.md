**Three separate bugs in the effort engine were all the same mistake: a derived value continuing to exist after the observation behind it stopped.**

All three were caught by tests, not by reading the code, and all three would have
produced confident wrong numbers rather than obvious breakage. Worth knowing the
shape, because the next sensor added to the model will offer the same trap.

### 1. Staleness measured against the wrong clock

Speed's freshness was checked against the time of the last sample *of any kind*.
A phone reports cadence and speed as **separate samples** — `CMPedometer` and
`CLLocation` are separate sensors with separate validity — so a steady stream of
cadence-only samples kept a GPS reading from minutes ago looking current. The
model reported a speed, and a step length, for a sensor that had gone silent.

Each observed quantity needs its own staleness clock. Not one per sample.

### 2. Smoothing across a gap

Exponential smoothing retained its accumulator through a pause in observations,
so the first reading after the gap was blended with the last one before it. The
symptom in a replayed trace: a runner who stopped during a sprint and resumed at
a jog committed `stopped → surging`, because the recovered speed averaged with
the pre-stop sprint speed for several seconds.

The value on each side of a gap is real. The average of them is not. End the
smoothing run when observations stop; seed fresh when they return.

### 3. An absent value treated as zero

With speed as the effort index, a missing speed produced `effortIndex = 0` and
therefore a delta of −100%. A GPS dropout mid-run would have read as total
collapse and fired a coaching clip at someone running perfectly well.

Unknown is not zero. When the indexed quantity is unavailable the model now makes
no claim about deviation — delta is 0, and `stopped` / `warming` carry whatever
meaning is actually available.

### Known limitation left in place

When speed is the index and speed goes stale mid-run, the model degrades to "no
deviation claim" rather than falling back to the cadence baseline. Dual baselines
would be needed to switch index mid-run, and that machinery is not justified by
anything measured yet. The current behaviour is safe — it under-reacts rather than
false-alarms — but it means a long GPS dropout outdoors yields a flat `steady`.
Revisit if real runs show it mattering.
