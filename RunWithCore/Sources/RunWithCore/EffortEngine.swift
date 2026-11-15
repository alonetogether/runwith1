// The effort model. Shared by calibration, the live readout, and later by
// coached audio — if any of those grows its own copy of this logic, the
// architecture has gone wrong even if every screen works.
//
// No imports, no clock, no sensors, no I/O. One entry point. Everything it
// concludes is a pure function of the samples it has been handed, which is what
// makes a recorded run replayable in milliseconds instead of in real time.
//
// The governing rule, which several bugs were caught violating: a derived value
// may not outlive the observation behind it, and an unavailable measurement is
// not a measurement of zero. Hence the optionals. `nil` here means "no claim",
// and the model is required to prefer saying nothing over saying something it
// cannot support.

public struct EffortEngine: Sendable {
    public let config: EffortConfig

    // Committed state
    private var state: EffortState = .warming
    private var pending: EffortState?
    private var pendingSince: RunTime = .zero

    // Current estimates, absent when nothing recent supports them.
    private var cadenceEstimate: Double?
    private var speedEstimate: Double?

    // Staleness clocks, stamped in the *host's* time base — the `t` passed to
    // `update` — not in `ObservedSample.t`.
    //
    // Those are different clocks. A sample's timestamp is when the platform says
    // the measurement was taken, which on a laggy host can be well behind the
    // tick. Mixing the two made delivery lag read as sensor staleness, and
    // replay could never catch it because replay drives both from the same
    // number.
    private var lastCadenceTick: RunTime?
    private var lastSpeedTick: RunTime?

    /// A belt speed typed in by hand does not go stale. It is a standing fact
    /// about the treadmill until the runner changes it, and indoors it is the
    /// only ground truth there is.
    private var speedIsStanding = false

    // Baseline accumulation. Both quantities are collected because which one is
    // authoritative is not known until the window closes, and because the
    // model may have to fall back to the other one mid-run.
    private var baselineCadenceSamples: [Double] = []
    private var baselineSpeedSamples: [Double] = []
    private var baseline: EffortBaseline?

    /// Whether any speed in the baseline window was typed in rather than sensed.
    ///
    /// The three-observation minimum exists to reject a stray GPS fix. A belt
    /// speed is not a stray — it is the runner stating a fact — and on a
    /// treadmill it is entered once and then holds, so requiring three of them
    /// would deny the indoor path a speed baseline entirely.
    private var baselineHasStatedSpeed = false

    private var stoppedMS: Int64 = 0
    private var lastUpdateAt: RunTime?

    /// Every committed change of state, in order. This log is the experiment:
    /// tuning happens by reading it after a replay, not by going outside.
    public private(set) var transitions: [EffortTransition] = []

    /// Minimum speed *observations* in the baseline window before a speed
    /// baseline is established. Three is enough to tell "GPS arrived" from "one
    /// stray fix" without waiting for statistical comfort that a 90-second
    /// window cannot provide anyway.
    ///
    /// Observations, not ticks: a single fix stays un-stale for several ticks,
    /// so counting ticks let one reading set the reference point for a run.
    private static let minSpeedObservationsForBaseline = 3

    public init(config: EffortConfig = .prototypeDefaults) {
        self.config = config
    }

    // MARK: - The one entry point

    /// Advance the model to `t`, optionally with a new observation.
    ///
    /// Pass `sample: nil` for a tick with no new data. That is not a no-op:
    /// time passing is how observations become stale.
    @discardableResult
    public mutating func update(at t: RunTime, sample: ObservedSample? = nil) -> EffortReading {
        let windowStart = lastUpdateAt ?? t

        // Expire first, using the clocks as they stand before this sample moves
        // them.
        expireStaleEstimates(at: t)

        if let sample {
            absorb(sample, at: t)
            accumulateBaseline(from: sample)
        }
        lockBaselineIfDue(at: t)

        let index = selectIndex()
        let candidate = classify(index: index)
        commitIfSustained(candidate: candidate, at: t, index: index)

        // Attribute stopped time from real elapsed time rather than the nominal
        // tick, so an irregular host does not under- or over-count it.
        if state == .stopped, let previous = lastUpdateAt {
            stoppedMS += max(0, t - previous)
        }
        lastUpdateAt = t

        return EffortReading(
            algorithmVersion: EffortReading.algorithmVersion,
            t: t,
            windowStart: windowStart,
            state: state,
            indexKind: index.kind,
            cadenceSPM: cadenceEstimate,
            speedMPS: speedEstimate,
            stepLengthM: Self.stepLength(speedMPS: speedEstimate, cadenceSPM: cadenceEstimate),
            effortIndex: index.value,
            deltaPct: index.delta,
            baseline: baseline,
            stoppedMS: stoppedMS,
            pendingState: pending,
            pendingForMS: pending == nil ? 0 : max(0, t - pendingSince)
        )
    }

    /// speed ÷ steps-per-second.
    ///
    /// Both inputs are required to be present. A live speed divided by a cadence
    /// estimate whose sensor has gone quiet yields metre-scale nonsense — in one
    /// reproduction, a 123-metre stride.
    ///
    /// Public because calibration derives the same quantity per stage and the
    /// two must not drift apart.
    public static func stepLength(speedMPS: Double?, cadenceSPM: Double?) -> Double? {
        guard let speedMPS, let cadenceSPM, speedMPS > 0, cadenceSPM > 0 else { return nil }
        return speedMPS / (cadenceSPM / 60)
    }

    // MARK: - Observations in

    private mutating func expireStaleEstimates(at t: RunTime) {
        if let last = lastCadenceTick, (t - last) > config.cadenceStaleMS {
            cadenceEstimate = nil
        }
        if !speedIsStanding, let last = lastSpeedTick, (t - last) > config.speedStaleMS {
            speedEstimate = nil
        }
    }

    private mutating func absorb(_ sample: ObservedSample, at t: RunTime) {
        if let raw = sample.cadenceSPM, raw >= 0 {
            cadenceEstimate = Self.blend(cadenceEstimate, toward: raw, alpha: config.smoothingAlpha)
            lastCadenceTick = t
        }
        if let raw = sample.speedMPS, raw >= 0 {
            speedEstimate = Self.blend(speedEstimate, toward: raw, alpha: config.smoothingAlpha)
            lastSpeedTick = t
            speedIsStanding = sample.source == .manualTreadmill
        }
    }

    /// Exponential smoothing, with the two discontinuities it must not smooth
    /// across treated as discontinuities.
    ///
    /// An observed zero is unambiguous — the sensor is saying "not moving" — so
    /// it is taken at face value rather than approached asymptotically. Without
    /// that, sixty consecutive observations of `0.0` m/s left the estimate at
    /// about a nanometre per second, which passed a `> 0` guard and produced a
    /// step length of 0.4 nanometres. Resuming from zero likewise seeds fresh:
    /// blending a standing start into a running cadence reported the runner as
    /// still stopped for twelve seconds after they had resumed at full tilt.
    static func blend(_ current: Double?, toward raw: Double, alpha: Double) -> Double {
        guard raw != 0 else { return 0 }
        guard let current, current != 0 else { return raw }
        return current * (1 - alpha) + raw * alpha
    }

    // MARK: - Baseline

    /// Accumulates from observations rather than from ticks.
    ///
    /// Two reasons. The baseline is then a median of what the sensors actually
    /// said, not of a smoothed curve, which keeps it on the observed side of the
    /// line. And it makes the reference point independent of how often the host
    /// chooses to tick — a phone polling at 100ms must not derive a different
    /// baseline from the same run than one polling at 500ms.
    private mutating func accumulateBaseline(from sample: ObservedSample) {
        guard baseline == nil else { return }

        if let observed = sample.cadenceSPM, observed >= config.baselineMinCadenceSPM {
            baselineCadenceSamples.append(observed)
        }

        // Speed is admitted when the runner is moving, or when there is no
        // cadence to judge by at all.
        //
        // That second clause is the whole point. Requiring a cadence meant a
        // device without a step counter — which the platform explicitly allows,
        // `currentCadence` being optional — never built any baseline, so no
        // state ever committed and the run read `stopped` from end to end.
        if let observed = sample.speedMPS, observed > 0 {
            let movingOrUnknown = cadenceEstimate.map { $0 >= config.baselineMinCadenceSPM } ?? true
            if movingOrUnknown {
                baselineSpeedSamples.append(observed)
                if sample.source == .manualTreadmill { baselineHasStatedSpeed = true }
            }
        }
    }

    private mutating func lockBaselineIfDue(at t: RunTime) {
        guard baseline == nil, t.ms >= config.baselineMS else { return }

        let cadenceMedian = Self.median(baselineCadenceSamples).flatMap { $0 > 0 ? $0 : nil }
        let speedIsTrusted = baselineHasStatedSpeed
            || baselineSpeedSamples.count >= Self.minSpeedObservationsForBaseline
        let speedMedian = speedIsTrusted
            ? Self.median(baselineSpeedSamples).flatMap { $0 > 0 ? $0 : nil }
            : nil

        // With no usable observation, keep warming rather than invent a
        // reference point. A zero baseline would make every delta infinite, and
        // a baseline taken from the smoothed estimate would be a derived value
        // masquerading as the median of observations it claims to be.
        guard cadenceMedian != nil || speedMedian != nil else { return }

        baseline = EffortBaseline(
            speed: speedMedian,
            cadence: cadenceMedian,
            speedSampleCount: baselineSpeedSamples.count,
            cadenceSampleCount: baselineCadenceSamples.count,
            lockedAt: t,
            preferredKind: speedMedian != nil ? .speed : .cadence
        )
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    // MARK: - Index selection

    struct Index {
        var kind: EffortIndexKind?
        var value: Double?
        var delta: Double?
    }

    /// Picks the measurement to classify on, preferring speed but falling back
    /// to cadence when speed is unavailable.
    ///
    /// Falling back requires both baselines, which is why both are kept. Without
    /// the fallback the index latched to speed for the whole run: losing GPS
    /// then made a real, observed 47% collapse in cadence invisible, because an
    /// absent index reads as no deviation, and no deviation classifies as
    /// `steady`. That was reachable indoors too — three typed belt speeds
    /// promoted speed to the index, and the typed value then expired.
    private func selectIndex() -> Index {
        guard let baseline else { return Index(kind: nil, value: nil, delta: nil) }

        if let reference = baseline.speed, let value = speedEstimate {
            return Index(kind: .speed, value: value, delta: (value - reference) / reference)
        }
        if let reference = baseline.cadence, let value = cadenceEstimate {
            return Index(kind: .cadence, value: value, delta: (value - reference) / reference)
        }
        return Index(kind: baseline.preferredKind, value: nil, delta: nil)
    }

    // MARK: - Classification

    /// Hysteresis lives here; sustain is applied on top by the caller.
    private func classify(index: Index) -> EffortState {
        // `stopped` is a claim about stepping, so only an observed cadence can
        // support it — a GPS fix drifting while someone stands still is not
        // evidence of movement, and a silent pedometer is not evidence of a stop.
        if let cadence = cadenceEstimate {
            if state == .stopped {
                if cadence < config.stoppedExitSPM { return .stopped }
            } else if cadence < config.stoppedEnterSPM {
                return .stopped
            }
        } else if state == .stopped, index.delta == nil {
            // Nothing is known. Cannot confirm the stop continues, cannot
            // confirm it ended; hold rather than guess either way.
            return .stopped
        }

        guard baseline != nil else { return .warming }

        // The indexed measurement is unavailable: make no claim and hold.
        guard let delta = index.delta, let kind = index.kind else { return state }

        let bands = kind == .speed ? config.speedBands : config.cadenceBands

        if state == .dropping, delta <= bands.dropExit { return .dropping }
        if state == .surging, delta >= bands.surgeExit { return .surging }

        if delta < bands.dropEnter { return .dropping }
        if delta > bands.surgeEnter { return .surging }
        return .steady
    }

    private mutating func commitIfSustained(candidate: EffortState, at t: RunTime, index: Index) {
        guard candidate != state else {
            pending = nil
            pendingSince = .zero
            return
        }

        if candidate != pending {
            pending = candidate
            pendingSince = t
        }

        guard (t - pendingSince) >= config.sustain.requirement(for: candidate) else { return }

        let from = state
        state = candidate
        pending = nil
        pendingSince = .zero

        transitions.append(EffortTransition(
            t: t,
            from: from,
            to: candidate,
            indexKind: index.kind,
            effortIndex: index.value,
            deltaPct: index.delta,
            cadenceSPM: cadenceEstimate
        ))
    }
}
