import Foundation

// The graded exertion protocol, and the profile it produces.
//
// The schema here is `runwith.calibration.v1`, already shipped by calibrate.html.
// Real logs in that format may arrive from the web prototype, so the field names
// and the derivation below match it exactly rather than being tidied. Where the
// web version is awkward, it stays awkward.

public enum CalibrationZone: String, Sendable, Codable, CaseIterable {
    case walk, jog, steady, hard, sprint
}

/// One stage of the test. `zone == nil` means the stage is not measured — it
/// exists to establish a noise floor or to cool down.
public struct CalibrationStage: Sendable, Equatable {
    public let id: String
    public let name: String
    public let seconds: Int
    public let cue: String
    public let zone: CalibrationZone?

    public var isMeasured: Bool { zone != nil }
}

public enum CalibrationProtocol {
    /// Fraction of each stage discarded before sampling begins, so the measured
    /// number is the pace that was settled into rather than the ramp into it.
    public static let settleFraction = 0.35

    /// Identical in order, duration and wording to the web prototype, so that a
    /// treadmill session run on either produces comparable numbers.
    public static let stages: [CalibrationStage] = [
        CalibrationStage(
            id: "stand", name: "Stand still", seconds: 45,
            cue: "Just stand. This is the noise floor — it tells us what \"not running\" looks like on your phone.",
            zone: nil),
        CalibrationStage(
            id: "walk", name: "Walk", seconds: 120,
            cue: "Comfortable walking pace. You could hold a conversation without noticing.",
            zone: .walk),
        CalibrationStage(
            id: "jog", name: "Leisurely jog", seconds: 180,
            cue: "Easy jog. You could talk in full sentences. This is the pace you would pick without thinking.",
            zone: .jog),
        CalibrationStage(
            id: "steady", name: "Steady effort", seconds: 180,
            cue: "Comfortably hard. Talking is possible but you would rather not. Around 70–80%.",
            zone: .steady),
        CalibrationStage(
            id: "hard", name: "Hard", seconds: 120,
            cue: "About 85–90%. Only a few words at a time. Not a sprint — but you are working.",
            zone: .hard),
        CalibrationStage(
            id: "sprint", name: "All-out sprint", seconds: 30,
            cue: "Everything you have. Thirty seconds. Go.",
            zone: .sprint),
        CalibrationStage(
            id: "cool", name: "Cool down", seconds: 120,
            cue: "Walk it off. Breathe.",
            zone: nil),
    ]

    public static var totalSeconds: Int { stages.reduce(0) { $0 + $1.seconds } }

    /// When sampling should begin within a stage of the given length.
    public static func settleOffset(forStageSeconds seconds: Int) -> Double {
        Double(seconds) * settleFraction
    }
}

public enum CalibrationEnvironment: String, Sendable, Codable {
    case treadmill, outdoor
}

/// Where a stage's speed number came from. Retained because a belt speed typed
/// in by hand and a GPS average are not the same kind of fact, and a later
/// reader must be able to tell them apart.
public enum SpeedSource: String, Sendable, Codable {
    case treadmillEntry = "treadmill_entry"
    case gps
}

public struct CalibrationSegment: Sendable, Codable, Equatable {
    public var id: String
    public var name: String
    public var zone: CalibrationZone?
    public var plannedSec: Int
    public var skipped: Bool
    public var cadenceSPM: Double?
    public var cadenceSamples: Int
    public var speedMPS: Double?
    public var speedSource: SpeedSource?
    public var stepLengthM: Double?
    /// Rating of perceived exertion, 1–10, as the runner reported it. An
    /// observation about a person rather than from a sensor, but an observation.
    public var rpe: Int?

    public init(
        id: String, name: String, zone: CalibrationZone?, plannedSec: Int, skipped: Bool = false,
        cadenceSPM: Double? = nil, cadenceSamples: Int = 0, speedMPS: Double? = nil,
        speedSource: SpeedSource? = nil, stepLengthM: Double? = nil, rpe: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.zone = zone
        self.plannedSec = plannedSec
        self.skipped = skipped
        self.cadenceSPM = cadenceSPM
        self.cadenceSamples = cadenceSamples
        self.speedMPS = speedMPS
        self.speedSource = speedSource
        self.stepLengthM = stepLengthM
        self.rpe = rpe
    }

    enum CodingKeys: String, CodingKey {
        case id, name, zone, skipped, rpe
        case plannedSec = "planned_sec"
        case cadenceSPM = "cadence_spm"
        case cadenceSamples = "cadence_samples"
        case speedMPS = "speed_mps"
        case speedSource = "speed_source"
        case stepLengthM = "step_length_m"
    }
}

/// The derived zones. Every field is a conclusion, not a reading, and the
/// segments it came from are kept alongside it so it can be recomputed.
public struct CalibrationProfile: Sendable, Codable, Equatable {
    public var jogSPM: Double?
    public var sprintSPM: Double?
    public var jogSpeedMPS: Double?
    public var sprintSpeedMPS: Double?
    /// Percentage rise in cadence from jog to sprint. Expected to be small —
    /// about 24% synthetically — which is the finding that demoted cadence from
    /// the input to one input.
    public var cadenceRangePct: Double?
    /// The same for speed. Synthetically about 154%.
    public var speedRangePct: Double?

    enum CodingKeys: String, CodingKey {
        case jogSPM = "jog_spm"
        case sprintSPM = "sprint_spm"
        case jogSpeedMPS = "jog_speed_mps"
        case sprintSpeedMPS = "sprint_speed_mps"
        case cadenceRangePct = "cadence_range_pct"
        case speedRangePct = "speed_range_pct"
    }

    /// Step length at each end of the range, when speed was captured. This is
    /// the pair that actually separated jogging from sprinting.
    public var jogStepLengthM: Double? {
        EffortEngine.stepLength(speedMPS: jogSpeedMPS, cadenceSPM: jogSPM ?? 0)
    }

    public var sprintStepLengthM: Double? {
        EffortEngine.stepLength(speedMPS: sprintSpeedMPS, cadenceSPM: sprintSPM ?? 0)
    }

    /// True when cadence barely moved between jog and sprint, meaning a
    /// cadence-only model cannot tell them apart for this person. The UI is
    /// expected to say so plainly rather than present a profile it does not
    /// trust.
    public var cadenceIsWeakDiscriminator: Bool {
        guard let pct = cadenceRangePct else { return false }
        return pct < 12
    }
}

public struct CalibrationLog: Sendable, Codable {
    public static let currentSchema = "runwith.calibration.v1"

    public var schema: String
    public var env: CalibrationEnvironment
    public var startedAt: String
    public var completedAt: String
    public var device: String?
    public var motionAvailable: Bool
    public var profile: CalibrationProfile
    public var segments: [CalibrationSegment]

    public init(
        schema: String = CalibrationLog.currentSchema,
        env: CalibrationEnvironment,
        startedAt: String,
        completedAt: String,
        device: String? = nil,
        motionAvailable: Bool,
        profile: CalibrationProfile,
        segments: [CalibrationSegment]
    ) {
        self.schema = schema
        self.env = env
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.device = device
        self.motionAvailable = motionAvailable
        self.profile = profile
        self.segments = segments
    }

    enum CodingKeys: String, CodingKey {
        case schema, env, device, profile, segments
        case startedAt = "started_at"
        case completedAt = "completed_at"
        case motionAvailable = "motion_available"
    }
}

public enum CalibrationDerivation {

    /// Fills in each measured segment's step length, then derives the profile.
    ///
    /// Same formula as the web prototype, including its rounding, so that the
    /// two never produce different numbers from the same run.
    public static func derive(segments: [CalibrationSegment]) -> (segments: [CalibrationSegment], profile: CalibrationProfile) {
        var out = segments
        for i in out.indices {
            guard out[i].zone != nil, let cadence = out[i].cadenceSPM, cadence > 0 else { continue }
            if let length = EffortEngine.stepLength(speedMPS: out[i].speedMPS, cadenceSPM: cadence) {
                out[i].stepLengthM = round(length * 1000) / 1000
            }
        }

        let measured = out.filter { $0.zone != nil && ($0.cadenceSPM ?? 0) > 0 }
        let jog = measured.first { $0.zone == .jog }
        let sprint = measured.first { $0.zone == .sprint }

        let profile = CalibrationProfile(
            jogSPM: jog?.cadenceSPM,
            sprintSPM: sprint?.cadenceSPM,
            jogSpeedMPS: jog?.speedMPS,
            sprintSpeedMPS: sprint?.speedMPS,
            cadenceRangePct: percentRise(from: jog?.cadenceSPM, to: sprint?.cadenceSPM),
            speedRangePct: percentRise(from: jog?.speedMPS, to: sprint?.speedMPS)
        )

        return (out, profile)
    }

    private static func percentRise(from: Double?, to: Double?) -> Double? {
        guard let from, let to, from > 0 else { return nil }
        return round(((to - from) / from) * 1000) / 10
    }
}

// MARK: - JSON

public extension CalibrationLog {
    static func decode(from data: Data) throws -> CalibrationLog {
        try JSONDecoder().decode(CalibrationLog.self, from: data)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }
}
