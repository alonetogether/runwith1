import Foundation
import Testing
@testable import RunWithCore

// These schemas are treated as public formats. An Android client and other
// people's tooling will read them, and real logs in `runwith.calibration.v1`
// may arrive from the web prototype that already ships it — so compatibility is
// tested against literal JSON of the shape those producers actually emit,
// rather than against a round trip through this code, which would pass even if
// every field name were wrong.

private func fixture(_ name: String) throws -> Data {
    let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    return try Data(contentsOf: dir.appendingPathComponent("Fixtures/\(name)"))
}

@Suite("Recorded trace replay")
struct TraceFixtureTests {

    @Test("A trace recorded to disk decodes")
    func fixtureDecodes() throws {
        let trace = try RunTrace.decode(from: try fixture("outdoor-intervals.trace.json"))

        #expect(trace.schema == RunTrace.currentSchema)
        #expect(trace.samples.count == 495)
        #expect(trace.duration.ms == 259_000)
        // Two sensors, each with its own validity, kept as separate samples.
        #expect(trace.samples.contains { $0.source == .pedometer })
        #expect(trace.samples.contains { $0.source == .location })
    }

    @Test("Replaying a recorded trace produces the arc the run describes")
    func fixtureReplaysToExpectedArc() throws {
        let trace = try RunTrace.decode(from: try fixture("outdoor-intervals.trace.json"))
        let result = TraceReplay.run(trace)

        // The trace describes: easy (baseline) → slow → recover → surge → stop
        // → resume. The committed sequence must be exactly that, in order —
        // membership alone would pass on a model that fired these states at
        // random moments.
        #expect(
            result.stateSequence == [.steady, .dropping, .steady, .surging, .stopped, .steady],
            "wrong arc:\n\(result.transitionSummary)"
        )

        // The stop did not end the run.
        #expect(result.finalState != .stopped, "run ended stopped:\n\(result.transitionSummary)")
        #expect((result.readings.last?.stoppedMS ?? 0) > 10_000)

        // Speed was observed throughout, so speed drives the model, not cadence.
        #expect(result.readings.last?.indexKind == .speed)
    }

    @Test("Replay is cheap enough to tune against")
    func replayIsFast() throws {
        let trace = try RunTrace.decode(from: try fixture("outdoor-intervals.trace.json"))
        let start = Date()
        for _ in 0..<50 { _ = TraceReplay.run(trace) }
        let elapsed = Date().timeIntervalSince(start)

        // 50 replays of a 4+ minute run. If this ever stops being trivially
        // fast, threshold tuning stops being an inner loop.
        #expect(elapsed < 5.0, "50 replays took \(elapsed)s")
    }

    @Test("A trace survives a round trip")
    func traceRoundTrips() throws {
        let original = try RunTrace.decode(from: try fixture("outdoor-intervals.trace.json"))
        let reencoded = try RunTrace.decode(from: try original.encoded())

        #expect(reencoded.samples == original.samples)
        #expect(reencoded.schema == original.schema)
        #expect(reencoded.recordedAt == original.recordedAt)
        #expect(reencoded.environment == original.environment)
    }
}

@Suite("Calibration schema v1")
struct CalibrationSchemaTests {

    /// Shaped exactly as `calibrate.html` writes it, including `zone: null` on
    /// unmeasured stages and the absence of `step_length_m` on them.
    private static let webLog = """
    {
      "schema": "runwith.calibration.v1",
      "env": "treadmill",
      "started_at": "2026-11-14T18:02:11.000Z",
      "completed_at": "2026-11-14T18:14:48.000Z",
      "device": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X)",
      "motion_available": true,
      "profile": {
        "jog_spm": 162,
        "sprint_spm": 201,
        "jog_speed_mps": 2.5,
        "sprint_speed_mps": 6.35,
        "cadence_range_pct": 24.1,
        "speed_range_pct": 154
      },
      "segments": [
        { "id": "stand", "name": "Stand still", "zone": null, "planned_sec": 45,
          "skipped": false, "cadence_spm": null, "cadence_samples": 0,
          "speed_mps": null, "speed_source": null, "rpe": null },
        { "id": "walk", "name": "Walk", "zone": "walk", "planned_sec": 120,
          "skipped": false, "cadence_spm": 112, "cadence_samples": 156,
          "speed_mps": 1.4, "speed_source": "treadmill_entry", "step_length_m": 0.75, "rpe": 2 },
        { "id": "jog", "name": "Leisurely jog", "zone": "jog", "planned_sec": 180,
          "skipped": false, "cadence_spm": 162, "cadence_samples": 234,
          "speed_mps": 2.5, "speed_source": "treadmill_entry", "step_length_m": 0.926, "rpe": 4 },
        { "id": "steady", "name": "Steady effort", "zone": "steady", "planned_sec": 180,
          "skipped": false, "cadence_spm": 174, "cadence_samples": 234,
          "speed_mps": 3.6, "speed_source": "treadmill_entry", "step_length_m": 1.241, "rpe": 6 },
        { "id": "hard", "name": "Hard", "zone": "hard", "planned_sec": 120,
          "skipped": true, "cadence_spm": null, "cadence_samples": 0,
          "speed_mps": null, "speed_source": null, "rpe": null },
        { "id": "sprint", "name": "All-out sprint", "zone": "sprint", "planned_sec": 30,
          "skipped": false, "cadence_spm": 201, "cadence_samples": 39,
          "speed_mps": 6.35, "speed_source": "treadmill_entry", "step_length_m": 1.896, "rpe": 10 },
        { "id": "cool", "name": "Cool down", "zone": null, "planned_sec": 120,
          "skipped": false, "cadence_spm": null, "cadence_samples": 0,
          "speed_mps": null, "speed_source": null, "rpe": null }
      ]
    }
    """

    @Test("A log written by the web prototype decodes")
    func decodesWebLog() throws {
        let log = try CalibrationLog.decode(from: Data(Self.webLog.utf8))

        #expect(log.schema == CalibrationLog.currentSchema)
        #expect(log.env == .treadmill)
        #expect(log.motionAvailable)
        #expect(log.segments.count == 7)

        // Unmeasured stages carry a null zone and must not become a zone.
        #expect(log.segments.first?.zone == nil)
        #expect(log.segments.first?.cadenceSPM == nil)

        // A skipped stage is distinguishable from a stage that measured nothing.
        let hard = try #require(log.segments.first { $0.id == "hard" })
        #expect(hard.skipped)
        #expect(hard.zone == .hard)

        let sprint = try #require(log.segments.first { $0.id == "sprint" })
        #expect(sprint.speedSource == .treadmillEntry)
        #expect(sprint.rpe == 10)
    }

    @Test("A log survives a round trip through the native types")
    func webLogRoundTrips() throws {
        let log = try CalibrationLog.decode(from: Data(Self.webLog.utf8))
        let again = try CalibrationLog.decode(from: try log.encoded())

        #expect(again.segments == log.segments)
        #expect(again.profile == log.profile)
        #expect(again.startedAt == log.startedAt)
    }

    @Test("Native derivation reproduces the web prototype's numbers")
    func derivationMatchesWeb() throws {
        let log = try CalibrationLog.decode(from: Data(Self.webLog.utf8))
        let (segments, profile) = CalibrationDerivation.derive(segments: log.segments)

        // Same formula, same rounding, so the two never disagree about one run.
        #expect(profile.cadenceRangePct == log.profile.cadenceRangePct)
        #expect(profile.speedRangePct == log.profile.speedRangePct)
        #expect(profile.jogSPM == log.profile.jogSPM)
        #expect(profile.sprintSpeedMPS == log.profile.sprintSpeedMPS)

        let sprint = try #require(segments.first { $0.id == "sprint" })
        #expect(sprint.stepLengthM == 1.896)
    }

    /// The finding that shaped the model: cadence barely separates jogging from
    /// sprinting, step length separates them cleanly. If this inverts on real
    /// data, the effort model's choice of index has to be revisited.
    @Test("The cadence-versus-step-length finding is visible in the profile")
    func cadenceIsTheWeakerSignal() throws {
        let log = try CalibrationLog.decode(from: Data(Self.webLog.utf8))
        let profile = log.profile

        let cadenceSpread = try #require(profile.cadenceRangePct)
        let speedSpread = try #require(profile.speedRangePct)
        #expect(cadenceSpread < 30)
        #expect(speedSpread > 100)

        let jogStep = try #require(profile.jogStepLengthM)
        let sprintStep = try #require(profile.sprintStepLengthM)
        #expect(sprintStep > jogStep * 1.8, "step length did not separate the zones")

        #expect(profile.cadenceIsWeakDiscriminator == false, "24% is narrow but above the warn threshold")
    }

    @Test("A cadence-only profile is flagged as not trustworthy for discrimination")
    func narrowSpreadIsFlagged() {
        let profile = CalibrationProfile(
            jogSPM: 170, sprintSPM: 180,
            jogSpeedMPS: nil, sprintSpeedMPS: nil,
            cadenceRangePct: 5.9, speedRangePct: nil
        )
        #expect(profile.cadenceIsWeakDiscriminator)
        #expect(profile.jogStepLengthM == nil)
    }

    @Test("The native protocol matches the web protocol stage for stage")
    func protocolMatchesWeb() {
        let stages = CalibrationProtocol.stages
        #expect(stages.map(\.id) == ["stand", "walk", "jog", "steady", "hard", "sprint", "cool"])
        #expect(stages.map(\.seconds) == [45, 120, 180, 180, 120, 30, 120])
        #expect(CalibrationProtocol.totalSeconds == 795)
        #expect(stages.filter(\.isMeasured).count == 5)
        // The ramp into each stage is discarded before sampling.
        #expect(abs(CalibrationProtocol.settleOffset(forStageSeconds: 180) - 63.0) < 0.001)
    }
}
