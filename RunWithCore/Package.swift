// swift-tools-version: 6.0
import PackageDescription

// RunWithCore is the platform-free domain core. It builds and tests on Linux,
// which is the point: the effort model can be exercised against recorded traces
// without a phone, a treadmill, or Xcode.
//
// Nothing in Sources/RunWithCore may import CoreMotion, CoreLocation, HealthKit,
// UIKit or SwiftUI. Those live in the app target, which adapts them into the
// value types declared here.
let package = Package(
    name: "RunWithCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RunWithCore", targets: ["RunWithCore"])
    ],
    targets: [
        .target(name: "RunWithCore"),
        // Fixtures are read from disk by path, not through Bundle.module, so
        // that replaying a recorded run works the same on Linux and in Xcode.
        .testTarget(
            name: "RunWithCoreTests",
            dependencies: ["RunWithCore"],
            exclude: ["Fixtures"]
        ),
    ]
)
