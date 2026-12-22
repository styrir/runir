// swift-tools-version: 6.2
import PackageDescription

// HOLD_CHECK compiles in main-thread timing helpers used in debug/test runs.
// Debug builds, and so the tests, always enable it; release builds omit it unless
// RUNIR_HOLD_CHECK=1 is explicitly set.
let holdCheck: [SwiftSetting] = Context.environment["RUNIR_HOLD_CHECK"] == "1" ? [.define("HOLD_CHECK")]
    : [.define("HOLD_CHECK", .when(configuration: .debug))]

let package = Package(
    name: "RunirMac",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "RunirCaptureSource", targets: ["RunirCaptureSource"]),
        .executable(name: "RunirCompanion", targets: ["RunirCompanion"]),
        .executable(name: "MinniApp", targets: ["MinniApp"]),
        .library(name: "RunirSources", targets: ["RunirSources"]),
        .library(name: "RunirSessionSearch", targets: ["RunirSessionSearch"]),
        .executable(name: "runir-session-searchd", targets: ["runir-session-searchd"]),
        .executable(name: "runir-reader", targets: ["runir-reader"]),
        .library(name: "MinniCore", targets: ["MinniCore"]),
        .executable(name: "minni", targets: ["MinniCLI"])
    ],
    targets: [
        // The only SQLite anything here may use; see Sources/CSQLite/README.md. Optimised in debug builds too.
        .target(name: "CSQLite", exclude: ["README.md", "BUILD.txt"], cSettings: [
            .define("_HAVE_SQLITE_CONFIG_H"), .headerSearchPath("."), .unsafeFlags(["-O2", "-w"])
        ]),
        .target(name: "CPageLayout", cSettings: [.unsafeFlags(["-O2"])]),
        .target(name: "RunirReaderLink", exclude: ["README.md"]),
        .target(name: "RunirReader", dependencies: ["RunirReaderLink", "RunirSources", "CSQLite"], exclude: ["README.md"]),
        // The program for the owner's session store. It must not depend on capture or test-run code.
        .executableTarget(name: "runir-reader", dependencies: ["RunirReader"]),
        .target(name: "RunirSources", dependencies: ["CSQLite"], exclude: ["README.md"], swiftSettings: holdCheck),
        .target(name: "RunirSessionSearch", dependencies: ["RunirSources"], swiftSettings: holdCheck),
        .executableTarget(name: "runir-session-searchd", dependencies: ["RunirSessionSearch", "RunirSources"]),
        .target(name: "MinniCore", dependencies: ["CSQLite", "CPageLayout"], swiftSettings: holdCheck),
        .executableTarget(name: "MinniCLI", dependencies: ["MinniCore", "CSQLite"]),
        .executableTarget(name: "runir-reader-testrun", dependencies: ["RunirReader", "RunirTestRun"]),
        .executableTarget(name: "runir-reader-status", dependencies: ["RunirReaderLink"]),
        .target(name: "RunirCaptureSource", dependencies: ["RunirSources", "MinniCore", "CSQLite"], exclude: ["README.md"]),
        .executableTarget(name: "RunirCompanion", dependencies: ["RunirSources", "RunirReaderLink", "MinniCore", "RunirCaptureSource", "RunirTestRun"], swiftSettings: holdCheck),
        .target(name: "RunirTestRun", dependencies: ["MinniCore", "CSQLite"], swiftSettings: holdCheck),
        .executableTarget(name: "runir-test-data", dependencies: ["RunirTestRun"]),
        .target(name: "RunirHarness", dependencies: ["RunirSources", "CSQLite"], exclude: ["README.md"]),
        .executableTarget(name: "runir-harness", dependencies: ["RunirHarness"]),
        .executableTarget(name: "MinniApp", dependencies: ["MinniCore", "RunirReaderLink", "CSQLite"], exclude: ["AGENTS.md"]),
        .target(name: "TestSupport", path: "Tests/TestSupport"),
        .target(name: "TestSupportLoad", path: "Tests/TestSupportLoad"),
        .target(name: "FileLayerSupport", dependencies: ["CSQLite"], path: "Tests/FileLayerSupport"),
        .executableTarget(name: "store-helper", dependencies: ["MinniCore", "FileLayerSupport", "CSQLite"], path: "Tests/StoreHelper"),
        .executableTarget(name: "system-sqlite", path: "Tests/SystemSQLite"),
        .testTarget(name: "RunirSessionSearchTests", dependencies: ["RunirSessionSearch", "RunirSources", "TestSupport", "runir-session-searchd"]),
        .testTarget(name: "RunirSourcesTests", dependencies: ["RunirSources", "TestSupport", "CSQLite", "FileLayerSupport"]),
        .testTarget(name: "HarnessTests", dependencies: ["RunirHarness", "RunirSources", "TestSupport", "CSQLite"], exclude: ["Corpora"]),
        .testTarget(name: "SourceAcceptanceTests", dependencies: ["RunirHarness", "TestSupport"]),
        .testTarget(name: "RunirReaderLinkTests", dependencies: ["RunirReaderLink", "TestSupport", "runir-reader-status"]),
        .testTarget(name: "RunirReaderTests", dependencies: ["RunirReader", "RunirReaderLink", "RunirSources", "RunirTestRun", "TestSupport", "runir-reader", "runir-reader-testrun"]),
        .testTarget(name: "RunirCaptureSourceTests", dependencies: ["RunirCaptureSource", "RunirSources", "MinniCore", "TestSupport", "CSQLite"]),
        .testTarget(name: "RunirCompanionTests", dependencies: ["RunirCompanion", "RunirSources", "RunirReaderLink", "RunirTestRun", "TestSupport", "CSQLite", "store-helper", "runir-reader-testrun"]),
        .testTarget(name: "MinniAppTests", dependencies: ["MinniApp", "MinniCore", "RunirReaderLink", "TestSupport", "TestSupportLoad"], exclude: ["AGENTS.md"]),
        .testTarget(name: "MinniCoreTests", dependencies: ["MinniCore", "TestSupport", "TestSupportLoad", "CSQLite", "CPageLayout", "system-sqlite", "store-helper"])
    ]
)
