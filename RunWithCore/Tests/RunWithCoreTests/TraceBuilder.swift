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
        cadenceSPM: Double?,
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
            .map { "\($0.t.ms)ms \($0.from.rawValue)->\($0.to.rawValue) Δ\(String(format: "%.3f", $0.deltaPct))" }
            .joined(separator: "\n")
    }
}
