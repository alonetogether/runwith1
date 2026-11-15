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

    /// With no cadence observation for longer than this, cadence becomes
    /// unknown rather than held.
    public var cadenceStaleMS: Int64

    /// The same for speed, and deliberately longer.
    ///
    /// GPS fixes arrive intermittently outdoors, and at 1.5s a normal gap
    /// between fixes made a sustained slowdown invisible — speed went unknown,
    /// which the model reads as "no claim", which classifies as `steady`. Five
    /// seconds covers ordinary intermittency. It is a guess, like every other
    /// constant here.
    ///
    /// A belt speed typed in by hand ignores this entirely: see
    /// `SampleSource.manualTreadmill`.
    public var speedStaleMS: Int64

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
        speedStaleMS: 5000,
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
        speedStaleMS: Int64,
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
        self.speedStaleMS = speedStaleMS
        self.smoothingAlpha = smoothingAlpha
        self.cadenceBands = cadenceBands
        self.speedBands = speedBands
        self.sustain = sustain
    }
}

/// The reference point a run is judged against, once enough of it has happened.
///
/// Both quantities are kept, not just the preferred one. A run that starts
/// outdoors with GPS and loses it, or a treadmill run where the belt speed is
/// typed once and the pedometer streams, needs to fall back to the other
/// measurement mid-run — and comparing a cadence reading against a speed
/// baseline is nonsense, so the other baseline has to exist.
public struct EffortBaseline: Sendable, Codable, Equatable {
    /// Median of speed observations in the window, when enough arrived.
    public var speed: Double?
    /// Median of cadence observations in the window, when any arrived.
    public var cadence: Double?

    public var speedSampleCount: Int
    public var cadenceSampleCount: Int
    public var lockedAt: RunTime

    /// Which measurement the window argued for. The model still prefers
    /// whichever is *currently* available; this records what it would choose
    /// given both.
    public var preferredKind: EffortIndexKind

    public func value(for kind: EffortIndexKind) -> Double? {
        kind == .speed ? speed : cadence
    }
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

    /// Which measurement is driving the model right now, or `nil` when neither
    /// is currently available.
    public var indexKind: EffortIndexKind?

    /// Smoothed cadence in steps per minute, or `nil` when no cadence
    /// observation has arrived recently enough to stand behind.
    ///
    /// Optional rather than decayed-to-zero. Silence from a sensor means the
    /// cadence is unknown, not that the runner stopped — inferring a stop from
    /// a dropout would be the model inventing an observation.
    public var cadenceSPM: Double?

    /// Smoothed speed, when a recent observation supports one.
    public var speedMPS: Double?

    /// speed ÷ steps-per-second. The measure that actually separated jogging
    /// from sprinting in synthetic calibration, where cadence alone did not.
    ///
    /// Present only when *both* inputs are currently observed. Dividing a live
    /// speed by a stale cadence produces a number with no physical meaning.
    public var stepLengthM: Double?

    /// The value being classified, per `indexKind`. `nil` when no measurement
    /// is available to classify.
    public var effortIndex: Double?

    /// Deviation of `effortIndex` from baseline, as a fraction.
    ///
    /// `nil` means "no claim" — before a baseline exists, or while the indexed
    /// measurement is unavailable. Distinct from `0`, which is the positive
    /// claim that the runner is exactly on their baseline.
    public var deltaPct: Double?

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
///
/// The evidence fields are optional for the same reason the reading's are: a
/// transition into `stopped` on a dead speed sensor must not record "effort
/// index 3.0 m/s, deviation 0%" as its justification.
public struct EffortTransition: Sendable, Codable, Equatable {
    public var t: RunTime
    public var from: EffortState
    public var to: EffortState
    public var indexKind: EffortIndexKind?
    public var effortIndex: Double?
    public var deltaPct: Double?
    public var cadenceSPM: Double?
}
