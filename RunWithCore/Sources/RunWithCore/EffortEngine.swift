// The effort model. Shared by calibration, the live readout, and later by
// coached audio — if any of those grows its own copy of this logic, the
// architecture has gone wrong even if every screen works.
//
// No imports, no clock, no sensors, no I/O. One entry point. Everything it
// concludes is a pure function of the samples it has been handed, which is what
// makes a recorded run replayable in milliseconds instead of in real time.

public struct EffortEngine: Sendable {
    public let config: EffortConfig

    // Committed state
    private var state: EffortState = .warming
    private var pending: EffortState?
    private var pendingSince: RunTime = .zero

    // Smoothed observations.
    //
    // Cadence and speed carry separate staleness clocks on purpose. A sample
    // stream can contain cadence and no speed for minutes at a time — indoors,
    // or whenever GPS has no valid fix — and measuring speed's age against the
    // last sample of *any* kind would keep a long-dead reading looking fresh.
    private var smoothedCadence: Double = 0
    private var smoothedSpeed: Double?
    private var lastCadenceAt: RunTime?
    private var lastSpeedAt: RunTime?

    // Baseline accumulation. Both quantities are collected because which one is
    // authoritative is not known until the window closes — speed may start
    // arriving thirty seconds into a run, or never.
    private var baselineCadenceSamples: [Double] = []
    private var baselineSpeedSamples: [Double] = []
    private var baseline: EffortBaseline?

    private var stoppedMS: Int64 = 0
    private var lastUpdateAt: RunTime?
    private var sawSpeed = false
    private var resumeCadenceFresh = false

    /// Every committed change of state, in order. This log is the experiment:
    /// tuning happens by reading it after a replay, not by going outside.
    public private(set) var transitions: [EffortTransition] = []

    /// Minimum speed *observations* inside the baseline window before speed is
    /// trusted as the index. Three is enough to tell "GPS arrived" from "one
    /// stray fix" without waiting for statistical comfort that a 90-second
    /// window cannot provide anyway.
    ///
    /// Observations, not ticks: a single fix stays un-stale for several ticks,
    /// so counting ticks would let one reading promote speed to the index.
    private static let minSpeedSamplesForSpeedIndex = 3

    public init(config: EffortConfig = .prototypeDefaults) {
        self.config = config
    }

    // MARK: - The one entry point

    /// Advance the model to `t`, optionally with a new observation.
    ///
    /// Pass `sample: nil` for a tick with no new data — that is not a no-op,
    /// because time passing with no steps is exactly how `stopped` is reached.
    @discardableResult
    public mutating func update(at t: RunTime, sample: ObservedSample? = nil) -> EffortReading {
        let windowStart = lastUpdateAt ?? t

        // Before the new sample moves the staleness clocks.
        closeStaleSmoothing(at: t)

        if let sample {
            absorb(sample)
        }

        let cadence = effectiveCadence(at: t)
        let speed = effectiveSpeed

        if let sample {
            accumulateBaseline(from: sample, whileCadenceIs: cadence)
        }
        lockBaselineIfDue(at: t, cadence: cadence)

        let kind = baseline?.kind ?? provisionalIndexKind

        // When the indexed quantity is simply unknown, the model makes no claim
        // about deviation. Treating an absent speed as zero would read as a
        // 100% collapse and fire a coaching clip at someone whose GPS dropped
        // out while they were running perfectly well.
        let indexValue: Double? = kind == .speed ? speed : (cadence > 0 ? cadence : nil)
        let index = indexValue ?? 0
        let delta = indexValue.map(deltaFromBaseline(index:)) ?? 0

        let candidate = classify(cadence: cadence, delta: delta, kind: kind)
        commitIfSustained(candidate: candidate, at: t, index: index, delta: delta, cadence: cadence, kind: kind)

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
            indexKind: kind,
            cadenceSPM: cadence,
            speedMPS: speed,
            stepLengthM: Self.stepLength(speedMPS: speed, cadenceSPM: cadence),
            effortIndex: index,
            deltaPct: delta,
            baseline: baseline,
            stoppedMS: stoppedMS,
            pendingState: pending,
            pendingForMS: pending == nil ? 0 : max(0, t - pendingSince)
        )
    }

    /// speed ÷ steps-per-second.
    ///
    /// Public because calibration derives the same quantity per stage and the
    /// two must not drift apart.
    public static func stepLength(speedMPS: Double?, cadenceSPM: Double) -> Double? {
        guard let speedMPS, speedMPS > 0, cadenceSPM > 0 else { return nil }
        return speedMPS / (cadenceSPM / 60)
    }

    // MARK: - Observations in

    /// Ends a smoothing run once observations have stopped arriving.
    ///
    /// Smoothing across a gap blends the first reading after a pause with the
    /// last one before it, so a runner who stopped at a sprint and resumed at a
    /// jog would be reported as surging for several seconds after resuming.
    /// The value on either side of a gap is real; the average of them is not.
    private mutating func closeStaleSmoothing(at t: RunTime) {
        if let last = lastSpeedAt, (t - last) > config.cadenceStaleMS {
            smoothedSpeed = nil
        }
        if let last = lastCadenceAt, (t - last) > config.cadenceStaleMS {
            // Cadence keeps its decay curve for reporting — that is what drives
            // `stopped` — but the next observation seeds fresh rather than
            // blending with whatever came before the silence.
            resumeCadenceFresh = true
        }
    }

    private mutating func absorb(_ sample: ObservedSample) {
        if let raw = sample.cadenceSPM {
            smoothedCadence = (smoothedCadence == 0 || resumeCadenceFresh)
                ? raw
                : smoothedCadence * (1 - config.smoothingAlpha) + raw * config.smoothingAlpha
            resumeCadenceFresh = false
            lastCadenceAt = sample.t
        }
        if let raw = sample.speedMPS, raw >= 0 {
            sawSpeed = true
            smoothedSpeed = smoothedSpeed.map {
                $0 * (1 - config.smoothingAlpha) + raw * config.smoothingAlpha
            } ?? raw
            lastSpeedAt = sample.t
        }
    }

    /// Cadence, decayed when observations have stopped arriving.
    ///
    /// A held-forever last reading would report a runner as still running after
    /// the sensor went quiet. The 60000/gap curve crosses the stopped threshold
    /// of 20 spm at exactly three seconds of silence, which is the same
    /// behaviour the web prototype got for free from its peak-interval maths.
    private func effectiveCadence(at t: RunTime) -> Double {
        guard smoothedCadence > 0, let last = lastCadenceAt else { return smoothedCadence }
        let gap = t - last
        guard gap > config.cadenceStaleMS else { return smoothedCadence }
        return min(smoothedCadence, 60_000 / Double(max(1, gap)))
    }

    /// Speed is dropped entirely once observations are stale, rather than
    /// decayed. There is no defensible curve for "how fast were they probably
    /// going", and a guess here would be indistinguishable from a measurement
    /// downstream.
    /// Stale speed is already cleared by `closeStaleSmoothing`, so this is just
    /// the current estimate. Speed is dropped rather than decayed on purpose:
    /// there is no defensible curve for "how fast were they probably going",
    /// and a guess here would be indistinguishable from a measurement
    /// downstream.
    private var effectiveSpeed: Double? {
        smoothedSpeed
    }

    private var provisionalIndexKind: EffortIndexKind {
        sawSpeed ? .speed : .cadence
    }

    // MARK: - Baseline

    /// Accumulates from observations rather than from ticks.
    ///
    /// Two reasons. The baseline is then a median of what the sensors actually
    /// said, not of a smoothed curve, which keeps it on the observed side of the
    /// line. And it makes the reference point independent of how often the host
    /// chooses to tick — a phone polling at 100ms must not derive a different
    /// baseline from the same run than one polling at 500ms.
    /// `whileCadenceIs` is the engine's current cadence estimate, not the
    /// sample's own field.
    ///
    /// A pedometer sample and a location sample are separate samples, because
    /// they are separate sensors with separate validity — so a speed
    /// observation usually carries no cadence of its own. Gating on the
    /// sample's own cadence field would therefore discard every speed reading
    /// a phone produces. The question the gate is really asking is "was this
    /// person running when this was observed", and the running estimate is what
    /// answers it.
    private mutating func accumulateBaseline(from sample: ObservedSample, whileCadenceIs cadence: Double) {
        guard baseline == nil else { return }
        guard cadence >= config.baselineMinCadenceSPM else { return }

        if let observed = sample.cadenceSPM, observed >= config.baselineMinCadenceSPM {
            baselineCadenceSamples.append(observed)
        }
        if let speed = sample.speedMPS, speed > 0 {
            baselineSpeedSamples.append(speed)
        }
    }

    private mutating func lockBaselineIfDue(at t: RunTime, cadence: Double) {
        guard baseline == nil, t.ms >= config.baselineMS else { return }

        let useSpeed = baselineSpeedSamples.count >= Self.minSpeedSamplesForSpeedIndex
        let samples = useSpeed ? baselineSpeedSamples : baselineCadenceSamples
        let fallback = useSpeed ? (smoothedSpeed ?? 0) : cadence
        let value = Self.median(samples) ?? fallback

        // A baseline of zero would make every delta infinite. If the opening
        // window caught nothing usable, keep warming rather than invent a
        // reference point.
        guard value > 0 else { return }

        baseline = EffortBaseline(
            kind: useSpeed ? .speed : .cadence,
            value: value,
            sampleCount: samples.count,
            lockedAt: t
        )
    }

    private func deltaFromBaseline(index: Double) -> Double {
        guard let baseline, baseline.value > 0 else { return 0 }
        return (index - baseline.value) / baseline.value
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    // MARK: - Classification

    /// Hysteresis lives here; sustain is applied on top by the caller.
    ///
    /// `stopped` is tested before anything else and always on cadence, whatever
    /// the index is: stopping is a fact about stepping, not about pace, and a
    /// GPS fix drifting while someone stands still should not read as movement.
    private func classify(cadence: Double, delta: Double, kind: EffortIndexKind) -> EffortState {
        if state == .stopped {
            if cadence < config.stoppedExitSPM { return .stopped }
        } else if cadence < config.stoppedEnterSPM {
            return .stopped
        }

        guard baseline != nil else { return .warming }

        let bands = kind == .speed ? config.speedBands : config.cadenceBands

        if state == .dropping, delta <= bands.dropExit { return .dropping }
        if state == .surging, delta >= bands.surgeExit { return .surging }

        if delta < bands.dropEnter { return .dropping }
        if delta > bands.surgeEnter { return .surging }
        return .steady
    }

    private mutating func commitIfSustained(
        candidate: EffortState,
        at t: RunTime,
        index: Double,
        delta: Double,
        cadence: Double,
        kind: EffortIndexKind
    ) {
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
            indexKind: kind,
            effortIndex: index,
            deltaPct: delta,
            cadenceSPM: cadence
        ))
    }
}
