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
        #expect(!result.committed(.steady))
        #expect(!result.committed(.dropping))
        #expect(!result.committed(.surging))
    }

    @Test("Baseline locks at the configured window and uses the median")
    func baselineLocksWithMedian() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 95)
        let result = TraceReplay.run(builder.trace())

        let reading = try! #require(result.reading(atMS: 92_000))
        let baseline = try! #require(reading.baseline)
        #expect(baseline.kind == .cadence)
        #expect(baseline.lockedAt.ms >= 90_000)
        // Every sample was 170, so median is 170 regardless of smoothing ramp.
        #expect(abs(baseline.value - 170) < 1.0)
    }

    @Test("Standing still during the baseline window does not drag the baseline down")
    func baselineExcludesNonRunning() {
        var builder = TraceBuilder()
        // A long red light at the start of the run.
        builder.hold(cadenceSPM: 0, seconds: 30)
        builder.hold(cadenceSPM: 170, seconds: 65)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(result.reading(atMS: 92_000)?.baseline)
        // Samples below baselineMinCadenceSPM are excluded, so the reference
        // point is the running cadence, not an average of running and standing.
        #expect(abs(baseline.value - 170) < 5.0)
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
        #expect(reading.deltaPct == 0)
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

    @Test("No state is ever entered twice in a row")
    func noRedundantTransitions() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        for _ in 0..<6 {
            builder.hold(cadenceSPM: 130, seconds: 20)
            builder.hold(cadenceSPM: 180, seconds: 20)
        }
        let result = TraceReplay.run(builder.trace())

        for (a, b) in zip(result.transitions, result.transitions.dropFirst()) {
            #expect(a.to != b.to, "same state committed twice running:\n\(result.transitionSummary)")
        }
        // Every transition's `from` must be the previous transition's `to`.
        for (a, b) in zip(result.transitions, result.transitions.dropFirst()) {
            #expect(a.to == b.from, "transition log is not a chain:\n\(result.transitionSummary)")
        }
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

    @Test("A sensor dropout decays to stopped instead of reporting stale motion")
    func stalenessDecays() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 100)
        builder.silence(seconds: 20)   // no observations at all
        let result = TraceReplay.run(builder.trace(), tailMS: 20_000)

        // Holding the last reading forever would claim the runner was still
        // running. The decay curve crosses the stopped threshold at ~3s.
        let later = try! #require(result.reading(atMS: 110_000))
        #expect(later.cadenceSPM < 20, "cadence held at \(later.cadenceSPM) through a dropout")
        #expect(result.committed(.stopped))
    }

    @Test("Speed is dropped rather than guessed when observations go stale")
    func staleSpeedIsNotInvented() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 100)
        builder.silence(seconds: 10)
        let result = TraceReplay.run(builder.trace(), tailMS: 10_000)

        let later = try! #require(result.reading(atMS: 105_000))
        #expect(later.speedMPS == nil, "invented a speed of \(later.speedMPS ?? -1) with no observation")
        #expect(later.stepLengthM == nil)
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
        #expect(baseline.kind == .speed)
        #expect(abs(baseline.value - 3.0) < 0.1)
    }

    @Test("Cadence is used when no speed ever arrived")
    func fallsBackToCadence() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 95)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(result.reading(atMS: 92_000)?.baseline)
        #expect(baseline.kind == .cadence)
    }

    @Test("A single stray speed reading does not promote speed to the index")
    func oneStrayFixIsNotEnough() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, seconds: 40)
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 1)   // one fix
        builder.hold(cadenceSPM: 170, seconds: 54)
        let result = TraceReplay.run(builder.trace())

        let baseline = try! #require(result.reading(atMS: 92_000)?.baseline)
        #expect(baseline.kind == .cadence, "promoted speed on a single fix")
    }

    @Test("The model works on a treadmill, where cadence is all there is")
    func treadmillPathWorks() {
        var builder = TraceBuilder()
        builder.source = .pedometer
        builder.hold(cadenceSPM: 168, seconds: 100)
        builder.hold(cadenceSPM: 130, seconds: 30)
        let result = TraceReplay.run(builder.trace(environment: .treadmill))

        #expect(result.committed(.dropping))
        #expect(result.readings.last?.indexKind == .cadence)
    }

    @Test("Step length is derived only when both inputs exist")
    func stepLengthRequiresBoth() {
        #expect(EffortEngine.stepLength(speedMPS: 3.0, cadenceSPM: 180) == 1.0)
        #expect(EffortEngine.stepLength(speedMPS: nil, cadenceSPM: 180) == nil)
        #expect(EffortEngine.stepLength(speedMPS: 3.0, cadenceSPM: 0) == nil)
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

    /// A host that polls more often must not derive a different reference point
    /// from the same run. If it does, two phones disagree about the same body.
    @Test("The baseline does not depend on how often the host ticks")
    func baselineIsTickRateIndependent() {
        var builder = TraceBuilder()
        builder.hold(cadenceSPM: 170, speedMPS: 3.0, seconds: 95)
        let trace = builder.trace()

        var fast = EffortConfig.prototypeDefaults
        fast.tickMS = 100
        var slow = EffortConfig.prototypeDefaults
        slow.tickMS = 1000

        let a = TraceReplay.run(trace, config: fast).reading(atMS: 92_000)?.baseline
        let b = TraceReplay.run(trace, config: slow).reading(atMS: 92_000)?.baseline

        #expect(a?.value == b?.value)
        #expect(a?.kind == b?.kind)
        #expect(a?.sampleCount == b?.sampleCount)
    }

    @Test("Median is the median")
    func medianMaths() {
        #expect(EffortEngine.median([]) == nil)
        #expect(EffortEngine.median([5]) == 5)
        #expect(EffortEngine.median([3, 1, 2]) == 2)
        #expect(EffortEngine.median([4, 1, 3, 2]) == 2.5)
    }
}
