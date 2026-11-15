**The effort baseline is a median of observations, not of ticks — otherwise two phones polling at different rates derive different baselines from the same run.**

The web prototype accumulated its baseline once per 500ms tick, which was fine
there because the tick rate was fixed and the cadence estimate was continuous.
Carried into the native core it became a bug waiting to happen: the host decides
how often to call `update`, and a host polling at 100ms would collect five times
as many baseline samples as one polling at 500ms. Same run, same body, different
reference point, therefore different coaching.

Accumulating per observation fixes it and is more honest anyway — the baseline is
then a median of what the sensors actually reported, rather than of a smoothed
curve the model invented. That keeps it on the observed side of the
observed/derived line.

There is a covering test (`baselineIsTickRateIndependent`) that replays one trace
at 100ms and 1000ms and requires identical baselines. Keep it; the property is
easy to break by accident.

### The gate that comes with it

Baseline samples are only collected while the runner is actually moving, so a red
light in the first ninety seconds doesn't drag the reference point down. The gate
has to be the engine's *current cadence estimate*, not the sample's own cadence
field — a speed observation usually carries no cadence of its own, so gating on
the field silently discarded every GPS reading a phone produces. That was a real
bug, caught by the fixture replay.

### Counting observations vs counting ticks, again

Choosing speed over cadence as the effort index requires a minimum number of
speed readings in the baseline window. That minimum must count **observations**.
A single GPS fix stays un-stale for several ticks, so counting ticks let one
stray fix promote speed to the index for the whole run.
