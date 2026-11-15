// What a sensor actually said. Never what a formula concluded.
//
// The product's central claim is that a body did the work. That claim is only as
// strong as the ability to tell a reading apart from a guess, so the two never
// share a type. Observations are also the insurance policy: the effort
// thresholds in this project come from synthetic data and will be wrong, and
// retained observations let every past run be recomputed when they change.
// A run stored only as a summary is wrong forever.

/// Where a reading came from. Carried on every sample so a stored run can be
/// audited later without guessing which code path produced it.
public enum SampleSource: String, Sendable, Codable, CaseIterable {
    /// `CMPedometer` on the motion coprocessor.
    case pedometer
    /// `CLLocation`, outdoors only.
    case location
    /// A belt speed the runner typed in. The only ground truth that exists indoors.
    case manualTreadmill
    /// A recorded trace being replayed in a test.
    case replay
}

/// One moment as reported by hardware (or by a replayed recording of hardware).
///
/// Every field but `t` and `source` is optional on purpose. `CMPedometer`
/// exposes `currentCadence` and `currentPace` as optionals and both are absent
/// on some hardware; `CLLocation.speed` returns a negative number when it has no
/// valid fix, which callers must map to `nil` rather than passing through. The
/// model has to stay useful when it is handed almost nothing.
public struct ObservedSample: Sendable, Codable, Equatable {
    /// Time into the run at which the platform says this was measured.
    public var t: RunTime
    public var source: SampleSource

    /// Steps per minute, as reported. Note `CMPedometer.currentCadence` is in
    /// steps per *second* — multiply at the platform edge, not here.
    public var cadenceSPM: Double?

    /// Metres per second, as reported. `nil` when the platform had no valid
    /// reading; never a sentinel like -1.
    public var speedMPS: Double?

    public var distanceM: Double?
    public var stepCount: Int?

    /// Platform-reported accuracy for `speedMPS`, where one exists. Retained
    /// unused for now so that stored runs can later be filtered on it.
    public var speedAccuracyMPS: Double?

    public init(
        t: RunTime,
        source: SampleSource,
        cadenceSPM: Double? = nil,
        speedMPS: Double? = nil,
        distanceM: Double? = nil,
        stepCount: Int? = nil,
        speedAccuracyMPS: Double? = nil
    ) {
        self.t = t
        self.source = source
        self.cadenceSPM = cadenceSPM
        self.speedMPS = speedMPS
        self.distanceM = distanceM
        self.stepCount = stepCount
        self.speedAccuracyMPS = speedAccuracyMPS
    }

    enum CodingKeys: String, CodingKey {
        case t = "t_ms"
        case source
        case cadenceSPM = "cadence_spm"
        case speedMPS = "speed_mps"
        case distanceM = "distance_m"
        case stepCount = "step_count"
        case speedAccuracyMPS = "speed_accuracy_mps"
    }

    // t_ms is a bare integer in the trace format, not a nested object.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.t = RunTime(ms: try c.decode(Int64.self, forKey: .t))
        self.source = try c.decode(SampleSource.self, forKey: .source)
        self.cadenceSPM = try c.decodeIfPresent(Double.self, forKey: .cadenceSPM)
        self.speedMPS = try c.decodeIfPresent(Double.self, forKey: .speedMPS)
        self.distanceM = try c.decodeIfPresent(Double.self, forKey: .distanceM)
        self.stepCount = try c.decodeIfPresent(Int.self, forKey: .stepCount)
        self.speedAccuracyMPS = try c.decodeIfPresent(Double.self, forKey: .speedAccuracyMPS)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(t.ms, forKey: .t)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(cadenceSPM, forKey: .cadenceSPM)
        try c.encodeIfPresent(speedMPS, forKey: .speedMPS)
        try c.encodeIfPresent(distanceM, forKey: .distanceM)
        try c.encodeIfPresent(stepCount, forKey: .stepCount)
        try c.encodeIfPresent(speedAccuracyMPS, forKey: .speedAccuracyMPS)
    }
}
