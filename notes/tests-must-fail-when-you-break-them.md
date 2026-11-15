**Two tests in the first green suite were decoration — one passed with the gate it was named after deleted, the other was a tautology. Mutation testing found both in minutes; reading them had not.**

The suite was 33 tests, all passing, and the engine had six real bugs including a
123-metre step length and an entire class of hardware that read `stopped` from
end to end. Green is not evidence. What a test is worth is exactly what breaks
when you break its subject.

### The two that were worthless

**"Standing still during the baseline window does not drag the baseline down."**
Setting `baselineMinCadenceSPM: -1` — removing the exclusion gate the test is
named after — left all 33 tests passing. The trace was 30 zero samples then 65 at
170 spm, so the median is 170 whether or not the zeros are admitted. The test was
satisfied by `median` alone.

Fixed by making most of the window a stop, so admitting the zeros drives the
median to 0 and no baseline locks at all. Now the `#require` fails when the gate
goes.

**"No state is ever entered twice in a row."** `commitIfSustained` guards
`candidate != state` and sets `from = state` immediately before `state =
candidate`. Both of the test's assertions are invariants of the code's shape;
neither can fail for any input or any tuning. Deleted rather than fixed — a
property guaranteed by construction does not need a test, and having one implies
coverage that is not there.

Replaced with a banded-oscillation test that actually fails when entry and exit
thresholds are collapsed into one.

### How to check

```bash
cd RunWithCore
# break one thing, run the suite, see which tests notice
swift test
```

`rm -rf .build` first when restoring sources from a copy. SwiftPM's caching
looked at restored files and reused the previous binary, which produced one run of
contradictory results before it was noticed.

Worth doing for every test that guards a property rather than an arithmetic
result. Five of six mutations tried were caught; the sixth was instructive in its
own right (see `two-clocks-sample-time-and-tick-time.md`) — the defect it
re-introduced had become invisible to behaviour-level assertions after an
unrelated refactor, and needed a test written specifically for the mechanism.

### The sustain window is not the number in the config

While measuring boundaries rather than assuming them: `sustain.dropping` is
8000ms, but a dip of **7 seconds** commits `dropping` at every tick rate tried.
The smoothed estimate lags the observation, so a dip keeps its candidate alive for
a second or two after the dip itself has ended. The effective window is longer
than the configured one.

Not a bug — the estimate really is still low — but anyone retuning `sustain`
needs to know the configured number is not the number that governs. There is now
a parameterised test pinning the 5s/7s boundary, so a change in the effective
window shows up as a failure instead of as a mystery.
