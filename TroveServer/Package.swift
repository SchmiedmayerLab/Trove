// swift-tools-version:6.2
//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import class Foundation.ProcessInfo
import PackageDescription


// The participant reader is Apple-only. Keep the cross-package regression opt-in for server builds.
#if os(macOS)
let testParticipantArchive = ProcessInfo.processInfo.environment["TROVE_TEST_PARTICIPANT_ARCHIVE"] == "1"
#else
let testParticipantArchive = false
#endif

let package = Package(
    name: "TroveServer",
    platforms: [
        .macOS(.v26)
    ],
    dependencies: [
        // 💧 A server-side Swift web framework.
        .package(url: "https://github.com/vapor/vapor.git", from: "4.115.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.26.0"),
        // 🗄 An ORM for SQL and NoSQL databases.
        .package(url: "https://github.com/vapor/fluent.git", from: "4.9.0"),
        // 🐘 Fluent driver for Postgres.
        .package(url: "https://github.com/vapor/fluent-postgres-driver.git", from: "2.8.0"),
        // 🪶 Fluent driver for SQLite (used for testing).
        .package(url: "https://github.com/vapor/fluent-sqlite-driver.git", from: "4.6.0"),
        // 🔵 Non-blocking, event-driven networking for Swift. Used for custom executors
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        // OpenAPI runtime & transport
        .package(url: "https://github.com/apple/swift-openapi-runtime.git", from: "1.12.1"),
        .package(url: "https://github.com/swift-server/swift-openapi-vapor.git", from: "1.0.0"),
        // Shared API types, client, and server stubs (inlined in this monorepo)
        .package(path: "../TroveAPI"),
        .package(url: "https://github.com/vapor/jwt-kit.git", from: "5.0.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.19.4"),
        // BER encoding of the directory lookup's LDAP messages.
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.8.1"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.0"),
        .package(url: "https://github.com/SchmiedmayerLab/Grove.git", revision: "b828e06601503cde68734dc10de50bf3d19ffb25"),
        .package(url: "https://github.com/soto-project/soto.git", from: "7.0.0"),
        .package(url: "https://github.com/apple/FHIRModels.git", .upToNextMinor(from: "0.9.4"))
    ] + swiftLintPackage() + (testParticipantArchive ? [.package(path: "../TroveParticipant")] : []),
    targets: [
        .executableTarget(
            name: "TroveServer",
            dependencies: [
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
                .product(name: "FluentSQLiteDriver", package: "fluent-sqlite-driver"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "OpenAPIVapor", package: "swift-openapi-vapor"),
                .product(name: "TroveAPIServer", package: "TroveAPI"),
                .product(name: "GroveStudyDefinition", package: "Grove"),
                .product(name: "GroveHealthKit", package: "Grove"),
                .product(name: "GroveHealthKitBulkExport", package: "Grove"),
                .product(name: "Grove", package: "Grove"),
                .product(name: "GroveFoundation", package: "Grove"),
                .product(name: "GroveConsent", package: "Grove"),
                .product(name: "GroveFHIRContract", package: "Grove"),
                .product(name: "GroveLLM", package: "Grove"),
                .product(name: "GroveLLMOpenAI", package: "Grove"),
                .product(name: "GroveProviderFHIR", package: "Grove"),
                .product(name: "GroveSensorKitFHIR", package: "Grove"),
                .product(name: "GroveQuestionnaireFHIR", package: "Grove"),
                .product(name: "GroveQuestionnaireExtraction", package: "Grove"),
                .target(name: "GroveVapor"),
                .product(name: "JWTKit", package: "jwt-kit"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
                .product(name: "GroveLocalization", package: "Grove"),
                .product(name: "SotoS3", package: "soto"),
                .product(name: "SotoSecretsManager", package: "soto"),
                .product(name: "SotoSTS", package: "soto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "ModelsR4", package: "FHIRModels")
            ],
            resources: [.copy("Migrations/Postgres/SQL/CreateTaskObservationFinalization.sql")],
            swiftSettings: swiftSettings,
            plugins: [] + swiftLintPlugin()
        ),
        .target(
            name: "GroveVapor",
            dependencies: [
                .product(name: "Grove", package: "Grove"),
                .product(name: "Vapor", package: "vapor")
            ],
            swiftSettings: swiftSettings,
            plugins: [] + swiftLintPlugin()
        ),
        .testTarget(
            name: "TroveServerTests",
            dependencies: [
                .target(name: "TroveServer"),
                .product(name: "TroveAPIClient", package: "TroveAPI"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "GroveFHIRContract", package: "Grove"),
                .product(name: "GroveQuestionnaireExtraction", package: "Grove"),
                .product(name: "ModelsR4", package: "FHIRModels"),
                .product(name: "GroveLLM", package: "Grove"),
                .product(name: "GroveLLMOpenAI", package: "Grove"),
                .product(name: "GroveProviderFHIR", package: "Grove"),
                .product(name: "GroveSensorKitFHIR", package: "Grove"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "CryptoExtras", package: "swift-crypto"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOEmbedded", package: "swift-nio"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "JWTKit", package: "jwt-kit"),
                .product(name: "SotoS3", package: "soto")
            ] + (testParticipantArchive ? [.product(name: "TroveParticipant", package: "TroveParticipant")] : []),
            exclude: [
                "Resources/ImmutablePointEvent.json.license", "Resources/HealthKitPointEvent.json.license",
                "Resources/HealthKitSleepEvent.json.license", "Resources/HealthKitWorkoutEvent.json.license",
                "Resources/HealthKitWorkoutRouteEvent.json.license", "Resources/HealthKitBodyWeightEvent.json.license",
                "Resources/HealthKitHeartbeatSeriesWriterRecordEvent.json.license",
                "Resources/HomeVitals/questionnaire.json.license", "Resources/HomeVitals/questionnaire-response.json.license",
                "Resources/HomeVitals/unit12-conformance-draft.json.license"
            ],
            resources: [
                .copy("Resources/ImmutablePointEvent.json"), .copy("Resources/HealthKitPointEvent.json"),
                .copy("Resources/HealthKitSleepEvent.json"), .copy("Resources/HealthKitWorkoutEvent.json"),
                .copy("Resources/HealthKitWorkoutRouteEvent.json"), .copy("Resources/HealthKitBodyWeightEvent.json"),
                .copy("Resources/HealthKitComponentEvents"), .copy("Resources/HealthKitClinicalDocuments"),
                .copy("Resources/HealthKitHeartbeatSeriesWriterRecordEvent.json"), .copy("Resources/HomeVitals")
            ],
            swiftSettings: swiftSettings + (testParticipantArchive ? [.define("TROVE_TEST_PARTICIPANT_ARCHIVE")] : []),
            plugins: [] + swiftLintPlugin()
        )
    ]
)

var swiftSettings: [SwiftSetting] {
    [
        .enableUpcomingFeature("ExistentialAny")
    ]
}

func swiftLintPlugin() -> [Target.PluginUsage] {
    // Fully quit Xcode and open again with `open --env TROVE_DEVELOPMENT_SWIFTLINT /Applications/Xcode.app`
    if ProcessInfo.processInfo.environment["TROVE_DEVELOPMENT_SWIFTLINT"] != nil {
        [.plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLint")]
    } else {
        []
    }
}

func swiftLintPackage() -> [PackageDescription.Package.Dependency] {
    if ProcessInfo.processInfo.environment["TROVE_DEVELOPMENT_SWIFTLINT"] != nil {
        [.package(url: "https://github.com/realm/SwiftLint.git", from: "0.55.1")]
    } else {
        []
    }
}
