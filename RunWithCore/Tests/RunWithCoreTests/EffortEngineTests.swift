import Foundation
import Testing
@testable import RunWithCore

// What these tests are actually for.
//
// The effort thresholds in this project came from synthetic traces and are
// expected to be wrong. So these tests mostly do not assert on tuned numbers —
// they assert on the *properties* that have to survive retuning: that the model
// never flaps, that it never judges before it has a reference point, that it
// never invents a measurement it did not receive, and that a stopped runner is
// recorded without being interrupted. Those hold whatever the constants become.
//
// A test here is expected to fail when the behaviour it names is removed. Two
// earlier tests did not — one passed with the gate it was named after deleted,
// the other was a tautology guaranteed by the shape of the code — and both are
// gone. If a test cannot be broken by breaking its subject, it is decoration.

@Suite("Baseline")
struct BaselineTests {

    @Test("No judgment is offered before a baseline exists")
    func warmingUntilBaseline() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 60)
        let result = TraceReplay.run(builder.trace())

        // 60 seconds is inside the 90-second window, so there is nothing to
        // deviate from and the only honest answer is "warming".
        #expect(result.finalState == .warming)
        #expect(result.transitions.isEmpty)
        #expect(result.readings.last?.deltaPct == nil, "claimed a deviation with no baseline")
    }

    @Test("Baseline locks at the configured window and uses the median")
    func baselineLocksWithMedian() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 95)
        let result = TraceReplay.run(builder.trace())

        let reading = try! #require(result.reading(atMS: 92_000))
        let baseline = try! #require(reading.baseline)
        #expect(baseline.preferredKind == .cadence)
        #expect(baseline.lockedAt.ms >= 90_000)
        #expect(baseline.cadence == 170)
        #expect(baseline.speed == nil)
    }

    /// Non-vacuous by construction: most of the window is spent standing, so if
    /// the zero samples were admitted the median would be 0, no baseline would
    /// lock at all, and the `#require` below would fail.
    @Test("Standing still during the baseline window does not drag the baseline down")
    func baselineExcludesNonRunning() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 0, seconds: 70)    // a long wait at a crossing
        builder.hold(cadenceSPM: 170, seconds: 25)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(
            result.reading(atMS: 92_000)?.baseline,
            "no baseline locked — zero samples were admitted to the median"
        )
        #expect(baseline.cadence == 170)
        // The window closes at 90s, so only the running samples up to that
        // point are in it — not all 25 seconds of running that follow.
        #expect(baseline.cadenceSampleCount == 21)
    }

    @Test("A baseline window that caught nothing usable does not invent a reference point")
    func noBaselineFromNothing() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 0, seconds: 120)
        let result = TraceReplay.run(builder.trace())

        let reading = try! #require(result.readings.last)
        #expect(reading.baseline == nil)
        // A zero baseline would make every delta infinite. Better to stay
        // stopped and say nothing.
        #expect(reading.deltaPct == nil)
    }

    /// A host that polls more often must not derive a different reference point
    /// from the same run. If it does, two phones disagree about the same body.
    @Test("The baseline and the committed arc do not depend on how often the host ticks",
          arguments: [100, 250, 500, 1000, 2000] as [Int64])
    func tickRateIndependence(tickMS: Int64) {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        builder.hold(cadenceSPM: 140, speedMPS: 2.1, seconds: 30)
        builder.hold(cadenceSPM: 190, speedMPS: 4.0, seconds: 30)
        let trace = builder.trace()

        var reference = EffortConfig.prototypeDefaults
        reference.tickMS = 500
        var candidate = EffortConfig.prototypeDefaults
        candidate.tickMS = tickMS

        let a = TraceReplay.run(trace, config: reference)
        let b = TraceReplay.run(trace, config: candidate)

        #expect(a.readings.last?.baseline == b.readings.last?.baseline)
        #expect(a.stateSequence == b.stateSequence,
                "tick \(tickMS)ms changed the arc:\n\(b.transitionSummary)")
    }
}

@Suite("Hysteresis and sustain")
struct StabilityTests {

    /// The property the whole design exists to protect. A brief dip must be
    /// absorbed, because a state that flickers makes everything downstream fire
    /// at random — and a later audio layer built on a flapping model would look
    /// like the product concept failing.
    @Test("A short dip is absorbed, not committed")
    func shortDipAbsorbed() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)   // baseline locks, steady commits
        builder.hold(cadenceSPM: 130, seconds: 3)     // deep but brief
        builder.hold(cadenceSPM: 170, seconds: 40)    // recovered
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.steady))
        #expect(!result.committed(.dropping), "3s dip committed a transition:\n\(result.transitionSummary)")
        #expect(result.finalState == .steady)
    }

    @Test("A sustained drop does commit")
    func sustainedDropCommits() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 130, seconds: 30)    // well past the 8s requirement
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.dropping), "sustained drop never committed:\n\(result.transitionSummary)")
        #expect(result.finalState == .dropping)
    }

    /// Measures where the dip/commit boundary actually falls, which is not where
    /// `sustain.dropping` alone would put it.
    ///
    /// The smoothed estimate lags the observation, so a dip keeps its candidate
    /// alive for a second or two after the dip itself has ended. The effective
    /// sustain is therefore longer than the configured 8s. That is not a bug —
    /// the estimate really is still low — but it was previously unmeasured, and
    /// anyone retuning `sustain` needs to know the configured number is not the
    /// number that governs.
    @Test("The effective sustain window is longer than the configured one",
          arguments: [(seconds: 4.0, commits: false), (seconds: 5.0, commits: false),
                      (seconds: 7.0, commits: true), (seconds: 9.0, commits: true)])
    func sustainBoundary(dip: (seconds: Double, commits: Bool)) {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 130, seconds: dip.seconds)
        builder.hold(cadenceSPM: 170, seconds: 40)
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.dropping) == dip.commits,
                "\(dip.seconds)s dip:\n\(result.transitionSummary)")
    }

    @Test("Leaving a state requires more recovery than entering it did")
    func exitBandIsNarrower() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 130, seconds: 30)    // commit dropping
        // Recover to -4%: past the -6% entry band, but not past the -3% exit
        // band. Should still read as dropping.
        builder.hold(cadenceSPM: 163, seconds: 30)
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.dropping))
        #expect(result.finalState == .dropping, "left dropping too early:\n\(result.transitionSummary)")
    }

    @Test("Full recovery does leave the state")
    func recoveryLeavesDropping() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 130, seconds: 30)
        builder.hold(cadenceSPM: 172, seconds: 30)
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.dropping))
        #expect(result.finalState == .steady, "never recovered:\n\(result.transitionSummary)")
    }

    @Test("A sustained surge commits")
    func surgeCommits() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 195, seconds: 30)
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.surging), "surge never committed:\n\(result.transitionSummary)")
    }

    /// A square wave inside the hysteresis band must produce nothing at all.
    /// This is the test that fails if the entry and exit thresholds are ever
    /// collapsed into one.
    @Test("Oscillation inside the band commits nothing after settling")
    func bandedOscillationIsQuiet() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        for _ in 0..<10 {
            builder.hold(cadenceSPM: 177, seconds: 6)   // +4%, inside the 6% entry band
            builder.hold(cadenceSPM: 163, seconds: 6)   // -4%
        }
        let result = TraceReplay.run(builder.trace())

        let afterSettling = result.transitions.filter { $0.t.ms > 100_000 }
        #expect(afterSettling.isEmpty, "flapped inside the band:\n\(result.transitionSummary)")
    }
}

@Suite("Stopped")
struct StoppedTests {

    @Test("Stopping is recorded and never ends the run")
    func stoppedIsRecorded() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 0, seconds: 30)
        builder.hold(cadenceSPM: 170, seconds: 60)
        let result = TraceReplay.run(builder.trace())

        #expect(result.committed(.stopped))
        let last = try! #require(result.readings.last)
        #expect(last.stoppedMS > 0, "stopped time was not accumulated")
        // The run continues. Nothing in the model may conclude otherwise.
        #expect(last.state != .stopped)
    }

    @Test("Leaving stopped needs a cadence above the exit threshold, not just above entry")
    func stoppedHysteresis() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 0, seconds: 20)      // commit stopped
        // 25 spm is above the entry threshold of 20 but below the exit of 30 —
        // shuffling, not running. Should stay stopped rather than flicker.
        builder.hold(cadenceSPM: 25, seconds: 30)
        let result = TraceReplay.run(builder.trace())

        #expect(result.finalState == .stopped, "left stopped on a shuffle:\n\(result.transitionSummary)")
    }

    /// An observed zero is unambiguous and is taken at face value rather than
    /// approached asymptotically. Before this, the smoothed estimate blended the
    /// standing cadence into the resumed one, and the runner was still being
    /// reported as stopped twelve seconds after resuming at full cadence.
    @Test("Resuming from a reported stop is prompt")
    func resumeIsPrompt() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.hold(cadenceSPM: 0, seconds: 60)
        builder.hold(cadenceSPM: 170, seconds: 60)
        let result = TraceReplay.run(builder.trace())

        let resumedAt: Int64 = 160_000
        let leftStopped = try! #require(
            result.transitions.last { $0.from == .stopped }?.t.ms,
            "never left stopped:\n\(result.transitionSummary)"
        )
        // Only the sustain window should stand between resuming and being seen
        // to resume — not the sustain window plus a smoothing ramp.
        #expect(leftStopped - resumedAt <= 6_000,
                "took \(leftStopped - resumedAt)ms to notice:\n\(result.transitionSummary)")
    }

    @Test("A reported zero is taken at face value, not approached asymptotically")
    func zeroIsZero() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        builder.hold(cadenceSPM: 0, speedMPS: 0.0, seconds: 60)
        let result = TraceReplay.run(builder.trace())

        let last = try! #require(result.readings.last)
        #expect(last.cadenceSPM == 0)
        #expect(last.speedMPS == 0)
        // Asymptotic smoothing left this at ~1e-9 m/s, which passed a `> 0`
        // guard and yielded a step length of 0.4 nanometres.
        #expect(last.stepLengthM == nil, "fabricated a step length of \(last.stepLengthM ?? -1)m")
    }

    /// Behaviour change from the web prototype, which inferred a stop from
    /// silence because browsers gave it nothing better. `CMPedometer` reports a
    /// cadence of zero when the runner stops; silence means the sensor stopped,
    /// or the app was backgrounded, and claiming a stop from that is the model
    /// inventing an observation.
    @Test("A sensor dropout makes cadence unknown and claims nothing")
    func dropoutClaimsNothing() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.silence(seconds: 60)
        let result = TraceReplay.run(builder.trace(), tailMS: 60_000)

        let later = try! #require(result.reading(atMS: 150_000))
        #expect(later.cadenceSPM == nil, "held a cadence of \(later.cadenceSPM ?? -1) through a dropout")
        #expect(!result.committed(.stopped), "inferred a stop from silence:\n\(result.transitionSummary)")
        #expect(later.stepLengthM == nil)
    }

    @Test("Speed is dropped rather than guessed when observations go stale")
    func staleSpeedIsNotInvented() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        builder.silence(seconds: 30)
        let result = TraceReplay.run(builder.trace(), tailMS: 30_000)

        let later = try! #require(result.reading(atMS: 125_000))
        #expect(later.speedMPS == nil, "invented a speed of \(later.speedMPS ?? -1) with no observation")
        #expect(later.stepLengthM == nil)
    }

    /// A live GPS speed divided by the estimate of a pedometer that has gone
    /// quiet produced strides of 9m, 33m, and 123m.
    @Test("A dead cadence sensor with live GPS does not fabricate a step length")
    func noStepLengthFromHalfTheInputs() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        // GPS keeps reporting; the step counter does not.
        for _ in 0..<40 { builder.one(speedMPS: 3.0, source: .location) }
        let result = TraceReplay.run(builder.trace())

        for reading in result.readings where reading.t.ms > 103_000 {
            #expect(reading.cadenceSPM == nil)
            #expect(reading.stepLengthM == nil,
                    "step length \(reading.stepLengthM ?? -1)m at \(reading.t.ms)ms")
        }
    }
}

@Suite("Which measurement drives the model")
struct IndexSelectionTests {

    @Test("Speed is used when it was observed")
    func prefersSpeed() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 95)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(result.reading(atMS: 92_000)?.baseline)
        #expect(baseline.preferredKind == .speed)
        #expect(abs((baseline.speed ?? 0) - 3.0) < 0.1)
        #expect(result.reading(atMS: 92_000)?.indexKind == .speed)
    }

    @Test("Cadence is used when no speed ever arrived")
    func fallsBackToCadence() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 95)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(result.reading(atMS: 92_000)?.baseline)
        #expect(baseline.preferredKind == .cadence)
        #expect(baseline.speed == nil)
    }

    @Test("A single stray GPS fix does not set the speed baseline")
    func oneStrayFixIsNotEnough() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 40)
        builder.one(cadenceSPM: 170, speedMPS: 3.0, source: .location)
        builder.hold(cadenceSPM: 170, seconds: 54)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(result.reading(atMS: 92_000)?.baseline)
        #expect(baseline.speed == nil, "one fix set a speed baseline")
        #expect(baseline.preferredKind == .cadence)
    }

    /// The core requirement for a device where `CMPedometer.currentCadence` is
    /// absent. Previously this ran as `stopped` from end to end: no baseline
    /// locked, because accumulation required a cadence, and `stopped` was
    /// tested on cadence alone.
    @Test("A device with no step counter still works")
    func speedOnlyDeviceWorks() {
        var builder = TraceBuilder()
        builder.source = .location
        builder.hold(speedMPS: 3.0, seconds: 100)
        builder.hold(speedMPS: 2.1, seconds: 40)   // a real, sustained slowdown
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(
            result.readings.last?.baseline,
            "no baseline locked on a speed-only device:\n\(result.transitionSummary)"
        )
        #expect(baseline.preferredKind == .speed)
        #expect(baseline.cadence == nil)
        #expect(!result.committed(.stopped), "claimed a stop with no step data")
        #expect(result.committed(.dropping), "missed the slowdown:\n\(result.transitionSummary)")
    }

    /// The treadmill path, exercised through the inputs it actually uses: a belt
    /// speed typed once, and pedometer cadence streaming. Both the earlier
    /// bugs here — the belt speed expiring after 1.5s, and the index latching to
    /// a speed that was no longer available — lived in this path, and the suite
    /// did not touch it.
    @Test("A belt speed typed in once does not expire")
    func statedSpeedDoesNotGoStale() {
        var builder = TraceBuilder()
        builder.source = .pedometer
        builder.one(speedMPS: 2.8, source: .manualTreadmill, thenAdvanceMS: 0)
        builder.hold(cadenceSPM: 168, seconds: 150)
        let result = TraceReplay.run(builder.trace())

        let late = try! #require(result.reading(atMS: 140_000))
        #expect(late.speedMPS == 2.8, "belt speed expired: \(String(describing: late.speedMPS))")
        #expect(late.stepLengthM != nil, "lost step length indoors")

        let baseline = try! #require(late.baseline)
        #expect(baseline.speed == 2.8, "one stated belt speed did not establish a baseline")
    }

    /// With the index latched to speed, losing GPS made an observed 47% collapse
    /// in cadence read as `steady` with a deviation of 0.0 — a perfectly good
    /// observation sitting unused.
    @Test("Losing speed falls back to cadence rather than going quiet")
    func fallsBackWhenSpeedIsLost() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        // GPS gone; the step counter still reports, and reports a collapse.
        builder.source = .pedometer
        builder.hold(cadenceSPM: 90, seconds: 80)
        let result = TraceReplay.run(builder.trace())

        let last = try! #require(result.readings.last)
        #expect(last.indexKind == .cadence, "did not fall back to cadence")
        #expect(abs((last.cadenceSPM ?? 0) - 90) < 0.01)
        #expect(result.committed(.dropping), "ignored an observed collapse:\n\(result.transitionSummary)")
    }

    @Test("Step length needs both inputs")
    func stepLengthRequiresBoth() {
        #expect(EffortEngine.stepLength(speedMPS: 3.0, cadenceSPM: 180) == 1.0)
        #expect(EffortEngine.stepLength(speedMPS: nil, cadenceSPM: 180) == nil)
        #expect(EffortEngine.stepLength(speedMPS: 3.0, cadenceSPM: nil) == nil)
        #expect(EffortEngine.stepLength(speedMPS: 3.0, cadenceSPM: 0) == nil)
    }
}

@Suite("Host contract")
struct HostContractTests {

    /// Staleness is measured in the host's time base, not the sample's.
    ///
    /// `ObservedSample.t` is when the platform says the measurement was taken,
    /// which on a laggy host sits well behind the tick. Stamping the staleness
    /// clock with it meant any host whose delivery lag exceeded 1.5s read its
    /// own latency as a dead sensor: a steady 170 spm became 37.5 spm and
    /// committed `dropping`. Replay cannot catch this, because replay drives
    /// both clocks from the same number — so this test drives the engine
    /// directly.
    @Test("Delivery lag is not mistaken for sensor staleness",
          arguments: [0, 500, 1200, 1600, 3000] as [Int64])
    func deliveryLagIsNotStaleness(lagMS: Int64) {
        var engine = EffortEngine()
        var reading: EffortReading?

        for second in 0...150 {
            let tick = RunTime(ms: Int64(second) * 1000)
            let measuredAt = RunTime(ms: max(0, tick.ms - lagMS))
            reading = engine.update(
                at: tick,
                sample: ObservedSample(t: measuredAt, source: .pedometer, cadenceSPM: 170)
            )
        }

        let last = try! #require(reading)
        #expect(last.cadenceSPM == 170, "lag \(lagMS)ms gave cadence \(String(describing: last.cadenceSPM))")
        #expect(last.state == .steady, "lag \(lagMS)ms gave state \(last.state.rawValue)")
    }

    /// Smoothing has to actually be in effect, which is less obvious than it
    /// sounds: if the staleness clock is stamped with `ObservedSample.t` while
    /// being measured against the tick, a lagging host expires its own estimate
    /// every tick and then re-seeds it from the raw reading. The result looks
    /// fine on constant input and silently disables smoothing on everything
    /// else. Asserting the estimate *lags* a step change catches that.
    /// Parameterised over delivery lag because that is the only condition under
    /// which the mixed-clock bug is visible: with no lag the two time bases
    /// coincide and the defect hides completely.
    @Test("The estimate lags a step change rather than snapping to it",
          arguments: [0, 3000] as [Int64])
    func smoothingIsActuallyApplied(lagMS: Int64) {
        var engine = EffortEngine()

        func feed(second: Int, cadence: Double) -> EffortReading {
            let tick = RunTime(ms: Int64(second) * 1000)
            let measuredAt = RunTime(ms: max(0, tick.ms - lagMS))
            return engine.update(
                at: tick,
                sample: ObservedSample(t: measuredAt, source: .pedometer, cadenceSPM: cadence)
            )
        }

        for second in 0...100 { _ = feed(second: second, cadence: 170) }
        let stepped = feed(second: 101, cadence: 140)

        let cadence = try! #require(stepped.cadenceSPM)
        #expect(cadence > 140 && cadence < 170,
                "lag \(lagMS)ms: snapped straight to \(cadence) — smoothing was not applied")
    }

    @Test("A tick with no sample is not a no-op")
    func bareTicksAdvanceStaleness() {
        var engine = EffortEngine()
        for second in 0...100 {
            engine.update(
                at: RunTime(ms: Int64(second) * 1000),
                sample: ObservedSample(t: RunTime(ms: Int64(second) * 1000), source: .pedometer, cadenceSPM: 170)
            )
        }
        // Now only ticks.
        var last: EffortReading?
        for second in 101...120 {
            last = engine.update(at: RunTime(ms: Int64(second) * 1000))
        }

        #expect(last?.cadenceSPM == nil, "ticks did not expire the estimate")
    }
}

@Suite("Replay determinism")
struct DeterminismTests {

    @Test("The same trace always produces the same result")
    func replayIsDeterministic() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        builder.hold(cadenceSPM: 140, speedMPS: 2.3, seconds: 30)
        builder.hold(cadenceSPM: 190, speedMPS: 4.1, seconds: 30)
        let trace = builder.trace()

        let a = TraceReplay.run(trace)
        let b = TraceReplay.run(trace)

        #expect(a.transitions == b.transitions)
        #expect(a.readings == b.readings)
    }

    @Test("Every reading declares the algorithm that produced it")
    func readingsCarryVersion() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        let result = TraceReplay.run(builder.trace())

        #expect(!result.readings.isEmpty)
        for reading in result.readings {
            #expect(reading.algorithmVersion == EffortReading.algorithmVersion)
        }
    }

    @Test("A transition's evidence is never fabricated")
    func transitionEvidenceIsHonest() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        builder.hold(cadenceSPM: 0, speedMPS: 0.0, seconds: 40)
        let result = TraceReplay.run(builder.trace())

        // A transition into stopped once recorded "effort index 3.0 m/s,
        // deviation 0%" as its justification, which was neither true nor
        // possible.
        for transition in result.transitions {
            if transition.effortIndex != nil {
                #expect(transition.indexKind != nil)
                #expect(transition.deltaPct != nil)
            }
            if transition.to == .stopped {
                #expect((transition.cadenceSPM ?? .infinity) < 30,
                        "committed stopped on cadence \(String(describing: transition.cadenceSPM))")
            }
        }
    }

    @Test("Median is the median")
    func medianMaths() {
        #expect(EffortEngine.median([]) == nil)
        #expect(EffortEngine.median([5]) == 5)
        #expect(EffortEngine.median([3, 1, 2]) == 2)
        #expect(EffortEngine.median([4, 1, 3, 2]) == 2.5)
    }

    @Test("Smoothing treats observed zero and resumption from zero as discontinuities")
    func blendDiscontinuities() {
        #expect(EffortEngine.blend(170, toward: 0, alpha: 0.3) == 0)
        #expect(EffortEngine.blend(0, toward: 170, alpha: 0.3) == 170)
        #expect(EffortEngine.blend(nil, toward: 170, alpha: 0.3) == 170)
        #expect(EffortEngine.blend(170, toward: 140, alpha: 0.3) == 161)
    }
}
