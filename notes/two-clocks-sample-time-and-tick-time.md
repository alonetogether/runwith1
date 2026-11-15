**`ObservedSample.t` and the `t` passed to `EffortEngine.update` are different clocks, and replay cannot tell them apart — which is why a bug that mixed them survived a green suite.**

A sample's timestamp is when the *platform says the measurement was taken*.
`update(at:)`'s is when the host is asking the model to advance. On a laggy host
those differ by the delivery latency.

The staleness clocks were being stamped with `sample.t` and measured against the
tick's `t`. Any host whose lag exceeded `cadenceStaleMS` therefore read its own
latency as a dead sensor: a steady 170 spm became 37.5 spm and committed
`dropping`. No error anywhere, just wrong numbers.

**Staleness is stamped in the host's time base.** The question it answers is "how
long since we last learned anything", which is a question about the host, not
about the sensor's internal timeline. `ObservedSample.t` stays as the observed
fact it is, and is what gets persisted.

### Why the whole test suite was blind to it

`TraceReplay` calls `update(at: sample.t, sample: sample)`. The two clocks are
*the same number* in replay, always. Every behaviour-level test in the suite runs
through replay, so none of them could ever distinguish the two.

Tests for this live in the `Host contract` suite and drive the engine directly,
with `sample.t` deliberately offset from the tick. Anything about the host↔model
boundary needs that treatment; replay is the wrong instrument for it, however
good it is for everything else.

### A second-order trap

After the cadence decay was removed, re-introducing this bug stopped producing
wrong *states*. Expire-then-reseed meant the estimate was simply re-seeded from
the raw reading every tick — so on constant input the output looked perfect,
while smoothing had been silently switched off for the entire run.

The test that catches it asserts the estimate **lags a step change**, and is
parameterised over lag, because with zero lag the two clocks coincide and the
defect hides completely. A test for a two-clock bug has to vary the thing that
separates the clocks or it proves nothing.
