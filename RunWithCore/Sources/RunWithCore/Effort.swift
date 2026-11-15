// The effort vocabulary, its tuning constants, and the shape of what the model
// produces. No imports: this file must stay compilable on any platform Swift
// targets, including one that has no Foundation.

/// The single word the running screen shows, and the condition vocabulary that
/// authored content will later fire against.
///
/// These names are close to a public interface. Once anything outside this repo
/// is authored against `dropping` or `surging`, renaming one is a versioned API
/// change rather than a refactor.
public enum EffortState: String, Sendable, Codable, CaseIterable {
    /// Before a baseline exists there is nothing to deviate from, so no judgment
    /// is offered.
    case warming
    case steady
    case dropping
    case surging
    /// Not stepping. Explicitly *not* an interruption — see `EffortReading`.
    case stopped
}

/// Which measurement the model is actually classifying on for this run.
///
/// Synthetic calibration put cadence's jog-to-sprint spread at about 24% against
/// speed's 154%. Cadence is therefore a weak discriminator and is used only when
/// nothing better arrived — indoors with no belt speed typed in, or on hardware
/// where `CMPedometer.currentPace` is absent.
public enum EffortIndexKind: String, Sendable, Codable {
    case speed
    case cadence
}

/// Entry and exit thresholds for one measurement kind, as fractions of baseline.
///
/// Entry and exit differ on purpose. A single threshold makes normal stride
/// variance flip the state every few seconds, and everything downstream then
/// fires at random.
public struct EffortBands: Sendable, Codable, Equatable {
    /// Fall below this fraction of baseline to become a `dropping` candidate.
    public var dropEnter: Double
    /// Must recover above this to stop being `dropping`.
    public var dropExit: Double
    public var surgeEnter: Double
    public var surgeExit: Double

    public init(dropEnter: Double, dropExit: Double, surgeEnter: Double, surgeExit: Double) {
        self.dropEnter = dropEnter
        self.dropExit = dropExit
        self.surgeEnter = surgeEnter
        self.surgeExit = surgeExit
    }
}

/// How long a candidate state must hold before it commits, per state, in ms.
///
/// Asymmetric deliberately: calling someone out for slowing down when they
/// briefly slowed is worse than noticing a surge late, so `dropping` is the
/// slowest to commit.
public struct EffortSustain: Sendable, Codable, Equatable {
    public var dropping: Int64
    public var surging: Int64
    public var steady: Int64
    public var stopped: Int64
    public var warming: Int64

    public init(dropping: Int64, surging: Int64, steady: Int64, stopped: Int64, warming: Int64) {
        self.dropping = dropping
        self.surging = surging
        self.steady = steady
        self.stopped = stopped
        self.warming = warming
    }

    public func requirement(for state: EffortState) -> Int64 {
        switch state {
        case .dropping: return dropping
        case .surging: return surging
        case .steady: return steady
        case .stopped: return stopped
        case .warming: return warming
        }
    }
}

public struct EffortConfig: Sendable, Codable, Equatable {
    /// How often the host is expected to call `update`. The model does not
    /// depend on the interval being honoured; it only uses it to attribute
    /// stopped time.
    public var tickMS: Int64

    /// How long the opening baseline window lasts.
    public var baselineMS: Int64

    /// Samples below this cadence are not real running and are kept out of the
    /// baseline, so standing at a crossing during the first 90 seconds does not
    /// drag the whole run's reference point down.
    public var baselineMinCadenceSPM: Double

    public var stoppedEnterSPM: Double
    public var stoppedExitSPM: Double

    /// With no sample for longer than this, cadence is treated as decaying
    /// rather than held. See `EffortEngine.effectiveCadence`.
    public var cadenceStaleMS: Int64

    /// Weight given to a new reading when smoothing. 0.3 matches the prototype.
    public var smoothingAlpha: Double

    public var cadenceBands: EffortBands
    public var speedBands: EffortBands
    public var sustain: EffortSustain

    /// The prototype's values, which came from synthetic traces and are a
    /// starting point rather than a result.
    ///
    /// `speedBands` is the weakest number here. The ±6%/±3% band was tuned
    /// against cadence, and speed deviates several times more than cadence for
    /// the same change in effort, so the same band on speed is far more
    /// sensitive. It is left equal to the cadence band only so that the two code
    /// paths differ in one place when real data arrives to separate them.
    public static let prototypeDefaults = EffortConfig(
        tickMS: 500,
        baselineMS: 90_000,
        baselineMinCadenceSPM: 20,
        stoppedEnterSPM: 20,
        stoppedExitSPM: 30,
        cadenceStaleMS: 1500,
        smoothingAlpha: 0.3,
        cadenceBands: EffortBands(dropEnter: -0.06, dropExit: -0.03, surgeEnter: 0.06, surgeExit: 0.03),
        speedBands: EffortBands(dropEnter: -0.06, dropExit: -0.03, surgeEnter: 0.06, surgeExit: 0.03),
        sustain: EffortSustain(dropping: 8000, surging: 5000, steady: 5000, stopped: 4000, warming: 0)
    )

    public init(
        tickMS: Int64,
        baselineMS: Int64,
        baselineMinCadenceSPM: Double,
        stoppedEnterSPM: Double,
        stoppedExitSPM: Double,
        cadenceStaleMS: Int64,
        smoothingAlpha: Double,
        cadenceBands: EffortBands,
        speedBands: EffortBands,
        sustain: EffortSustain
    ) {
        self.tickMS = tickMS
        self.baselineMS = baselineMS
        self.baselineMinCadenceSPM = baselineMinCadenceSPM
        self.stoppedEnterSPM = stoppedEnterSPM
        self.stoppedExitSPM = stoppedExitSPM
        self.cadenceStaleMS = cadenceStaleMS
        self.smoothingAlpha = smoothingAlpha
        self.cadenceBands = cadenceBands
        self.speedBands = speedBands
        self.sustain = sustain
    }
}

/// The reference point a run is judged against, once enough of it has happened.
public struct EffortBaseline: Sendable, Codable, Equatable {
    public var kind: EffortIndexKind
    /// Median of the index over the baseline window. Median, not mean, so one
    /// traffic light does not move it.
    public var value: Double
    public var sampleCount: Int
    public var lockedAt: RunTime
}

/// Everything the model concluded at one moment. All of it derived — none of it
/// is a measurement, and it must never be presented as one.
public struct EffortReading: Sendable, Codable, Equatable {
    /// Bumped whenever the algorithm changes, so stored readings can be told
    /// apart from recomputed ones.
    public static let algorithmVersion = "effort.v1"

    public var algorithmVersion: String
    public var t: RunTime

    /// The window of observations this conclusion was drawn from.
    public var windowStart: RunTime

    public var state: EffortState
    public var indexKind: EffortIndexKind

    /// Smoothed cadence in steps per minute. Derived from observations, decayed
    /// when observations stopped arriving.
    public var cadenceSPM: Double

    /// Smoothed speed, when any was ever observed.
    public var speedMPS: Double?

    /// speed ÷ steps-per-second. The measure that actually separated jogging
    /// from sprinting in synthetic calibration, where cadence alone did not.
    public var stepLengthM: Double?

    /// The value being classified — speed or cadence, per `indexKind`.
    public var effortIndex: Double

    /// Deviation of `effortIndex` from baseline, as a fraction. Zero until a
    /// baseline exists.
    public var deltaPct: Double

    public var baseline: EffortBaseline?

    /// Total time spent in `stopped`. Recorded, never acted on: a stopped
    /// runner is not an interruption, and nothing in the product may prompt,
    /// pause, or ask whether they are still there.
    public var stoppedMS: Int64

    /// A candidate state that has not yet held long enough to commit. Exposed
    /// for the dev panel, which is how thresholds get tuned.
    public var pendingState: EffortState?
    public var pendingForMS: Int64
}

/// A committed change of state, and the evidence it was committed on.
public struct EffortTransition: Sendable, Codable, Equatable {
    public var t: RunTime
    public var from: EffortState
    public var to: EffortState
    public var indexKind: EffortIndexKind
    public var effortIndex: Double
    public var deltaPct: Double
    public var cadenceSPM: Double
}
