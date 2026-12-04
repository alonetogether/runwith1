import Foundation

// A recorded run, and the means to replay it through the model.
//
// This is the instrument the rest of the work depends on. Tuning effort
// thresholds by going outside and running is an iteration loop measured in days;
// replaying a recorded session through a changed model takes milliseconds and is
// identical every time. Build the instrument first, then the thing it measures.
//
// A trace holds observations only. Derived values are deliberately absent —
// they are reproducible from the observations, and storing them would create two
// sources of truth that quietly disagree after the first algorithm change.

public enum TraceEnvironment: String, Sendable, Codable {
    /// Belt speed is ground truth; GPS is meaningless.
    case treadmill
    case outdoor
    /// Generated, not run. Useful and honest to label as such.
    case synthetic
}

public struct RunTrace: Sendable, Codable {
    /// Still v1 after the altitude fields were added to `ObservedSample`.
    /// Adding optional fields is compatible in both directions — old traces
    /// decode with the new fields absent, and older readers ignore keys they do
    /// not know. The version changes when an existing field changes meaning.
    public static let currentSchema = "runwith.trace.v1"

    public var schema: String
    /// Wall-clock time the recording started, ISO 8601. The only absolute time
    /// in the format, and metadata only — the model never sees it.
    public var recordedAt: String
    public var device: String?
    public var environment: TraceEnvironment
    public var notes: String?
    public var samples: [ObservedSample]

    public init(
        schema: String = RunTrace.currentSchema,
        recordedAt: String,
        device: String? = nil,
        environment: TraceEnvironment,
        notes: String? = nil,
        samples: [ObservedSample]
    ) {
        self.schema = schema
        self.recordedAt = recordedAt
        self.device = device
        self.environment = environment
        self.notes = notes
        self.samples = samples
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case recordedAt = "recorded_at"
        case device
        case environment
        case notes
        case samples
    }

    public var duration: RunTime { samples.last?.t ?? .zero }
}

/// Feeds a trace through an engine the way a phone would have.
///
/// Ticks are interleaved with samples rather than samples being quantised onto
/// tick boundaries, because the gaps between observations are the thing that
/// produces `stopped`, and rounding them away would make replay disagree with
/// the live run it is standing in for.
public struct TraceReplay: Sendable {

    public struct Result: Sendable {
        public var readings: [EffortReading]
        public var transitions: [EffortTransition]

        public var finalState: EffortState? { readings.last?.state }

        /// The committed state sequence, which is what a tuning session reads.
        public var stateSequence: [EffortState] {
            var out: [EffortState] = []
            for t in transitions where out.last != t.to { out.append(t.to) }
            return out
        }
    }

    public static func run(
        _ trace: RunTrace,
        config: EffortConfig = .prototypeDefaults,
        tailMS: Int64 = 0
    ) -> Result {
        var engine = EffortEngine(config: config)
        var readings: [EffortReading] = []

        let end = (trace.samples.last?.t.ms ?? 0) + tailMS

        // Merge the two event streams by time. A sample and a tick landing on
        // the same millisecond are delivered as one update, sample included.
        var ticks: [Int64] = []
        var tick: Int64 = 0
        while tick <= end {
            ticks.append(tick)
            tick += config.tickMS
        }

        var sampleIndex = 0
        var tickIndex = 0

        while sampleIndex < trace.samples.count || tickIndex < ticks.count {
            let nextSample = sampleIndex < trace.samples.count ? trace.samples[sampleIndex].t.ms : Int64.max
            let nextTick = tickIndex < ticks.count ? ticks[tickIndex] : Int64.max
            let t = min(nextSample, nextTick)

            var sample: ObservedSample?
            if nextSample == t {
                sample = trace.samples[sampleIndex]
                sampleIndex += 1
            }
            if nextTick == t { tickIndex += 1 }

            readings.append(engine.update(at: RunTime(ms: t), sample: sample))
        }

        return Result(readings: readings, transitions: engine.transitions)
    }
}

// MARK: - JSON

public extension RunTrace {
    static func decode(from data: Data) throws -> RunTrace {
        try JSONDecoder().decode(RunTrace.self, from: data)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
