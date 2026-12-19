// swift-tools-version:6.0

//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import PackageDescription


let package = Package(
    name: "TroveParticipant",
    defaultLocalization: "en",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "TroveParticipant", targets: ["TroveParticipant"]),
        .library(name: "TroveParticipantUI", targets: ["TroveParticipantUI"])
    ],
    dependencies: [
        .package(path: "../TroveAPI"),
        .package(url: "https://github.com/SchmiedmayerLab/Grove.git", revision: "d6c7346bcadfbf1b19158164b22cec5fc44119bc"),
        .package(url: "https://github.com/apple/FHIRModels.git", .upToNextMinor(from: "0.9.4")),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.1.2"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20")
    ],
    targets: [
        .target(
            name: "TroveParticipant",
            dependencies: [
                .product(name: "TroveAPIClient", package: "TroveAPI"),
                .product(name: "TroveAPITypes", package: "TroveAPI"),
                .product(name: "GroveLocalization", package: "Grove"),
                .product(name: "GroveProviderFHIR", package: "Grove"),
                .product(name: "GroveStudyDefinition", package: "Grove"),
                .product(name: "ModelsR4", package: "FHIRModels"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ]
        ),
        .target(
            name: "TroveParticipantUI",
            dependencies: [
                .product(name: "GroveQuestionnaire", package: "Grove"),
                .product(name: "GroveQuestionnaireUI", package: "Grove")
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "TroveParticipantTests",
            dependencies: [
                .target(name: "TroveParticipant"),
                .product(name: "TroveAPIClient", package: "TroveAPI"),
                .product(name: "TroveAPITypes", package: "TroveAPI"),
                .product(name: "GroveStudyDefinition", package: "Grove"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ZIPFoundation", package: "ZIPFoundation")
            ]
        )
    ]
)
