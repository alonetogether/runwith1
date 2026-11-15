// Time, as a value the core is handed rather than something it reads.
//
// The engine must be a pure function of its inputs, because the only practical
// way to tune effort thresholds is to replay a recorded run thousands of times
// faster than it happened. Any call to a system clock inside the model destroys
// that, so there isn't one.

/// Milliseconds since the start of a run. Monotonic, never wall-clock.
///
/// Deliberately distinct from an absolute timestamp: mixing "1.4 seconds into
/// the run" with "14:22 on Tuesday" is a bug that type-checks if both are Int64.
public struct RunTime: Hashable, Comparable, Sendable, Codable {
    public var ms: Int64

    public init(ms: Int64) { self.ms = ms }

    public static let zero = RunTime(ms: 0)

    public static func seconds(_ s: Double) -> RunTime { RunTime(ms: Int64(s * 1000)) }

    public var seconds: Double { Double(ms) / 1000 }

    public static func < (a: RunTime, b: RunTime) -> Bool { a.ms < b.ms }

    public static func - (a: RunTime, b: RunTime) -> Int64 { a.ms - b.ms }

    public func adding(ms delta: Int64) -> RunTime { RunTime(ms: ms + delta) }
}
