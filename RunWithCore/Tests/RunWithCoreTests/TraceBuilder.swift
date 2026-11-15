import Foundation
@testable import RunWithCore

/// Builds traces the shape a phone would record one, so a test can describe a
/// run in English ("hold 170 spm for ninety seconds, then drop to 140 for three")
/// instead of listing timestamps.
struct TraceBuilder {
    private(set) var samples: [ObservedSample] = []
    private var cursorMS: Int64 = 0
    var source: SampleSource = .replay

    init(startAtMS: Int64 = 0) {
        cursorMS = startAtMS
    }

    /// Emit samples at `everyMS` for `seconds`, at a fixed cadence and speed.
    mutating func hold(
        cadenceSPM: Double? = nil,
        speedMPS: Double? = nil,
        seconds: Double,
        everyMS: Int64 = 1000
    ) {
        let endMS = cursorMS + Int64(seconds * 1000)
        while cursorMS < endMS {
            samples.append(ObservedSample(
                t: RunTime(ms: cursorMS),
                source: source,
                cadenceSPM: cadenceSPM,
                speedMPS: speedMPS
            ))
            cursorMS += everyMS
        }
    }

    /// Emit one sample and advance. For the cases where a single observation at
    /// a known moment is the point — a belt speed typed in once, a lone stray
    /// GPS fix.
    mutating func one(
        cadenceSPM: Double? = nil,
        speedMPS: Double? = nil,
        source: SampleSource? = nil,
        thenAdvanceMS advance: Int64 = 1000
    ) {
        samples.append(ObservedSample(
            t: RunTime(ms: cursorMS),
            source: source ?? self.source,
            cadenceSPM: cadenceSPM,
            speedMPS: speedMPS
        ))
        cursorMS += advance
    }

    /// Let time pass with no observations at all — a sensor dropout, or an app
    /// that got backgrounded. Not the same as a sample reporting zero.
    mutating func silence(seconds: Double) {
        cursorMS += Int64(seconds * 1000)
    }

    func trace(
        environment: TraceEnvironment = .synthetic,
        notes: String? = nil
    ) -> RunTrace {
        RunTrace(
            recordedAt: "2026-11-15T00:00:00Z",
            device: "TraceBuilder",
            environment: environment,
            notes: notes,
            samples: samples
        )
    }
}

extension TraceReplay.Result {
    /// Did the model ever commit this state?
    func committed(_ state: EffortState) -> Bool {
        transitions.contains { $0.to == state }
    }

    func reading(atMS ms: Int64) -> EffortReading? {
        readings.last { $0.t.ms <= ms }
    }

    var transitionSummary: String {
        transitions
            .map {
                let delta = $0.deltaPct.map { String(format: "%.3f", $0) } ?? "nil"
                let kind = $0.indexKind?.rawValue ?? "none"
                let cadence = $0.cadenceSPM.map { String(format: "%.1f", $0) } ?? "nil"
                return "\($0.t.ms)ms \($0.from.rawValue)->\($0.to.rawValue) Δ\(delta) via \(kind) cad=\(cadence)"
            }
            .joined(separator: "\n")
    }
}
