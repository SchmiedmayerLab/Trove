// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT


/// Renders `docs/Collection-Coverage.md`; the family facts below describe the shared path of every row in a family.
extension CollectionCoverageMatrix {
    struct FamilyFacts: Sendable {
        let acquisition: String
        let permission: String
        let losses: String
        let evidence: [String]
    }

    static let custody = """
        The server validates each record, stores it once and grants it to each study whose accepted \
        requirement selects it. Researchers read records through study data pages and frozen exports, and \
        original recordings and documents through recording downloads.
        """

    static let facts: [Family: FamilyFacts] = [
        .healthKit: FamilyFacts(
            acquisition: """
                The participant app reads each accepted source type through an anchored HealthKit query and \
                converts the samples on the device with the Grove HealthKit converter.
                """,
            permission: """
                HealthKit read authorization for the source type. HealthKit does not report a denied read, so an \
                empty query establishes neither denial nor missing data.
                """,
            losses: """
                A measurement sample the converter refuses is skipped and kept as an omission with its diagnostic \
                code. A refused clinical record or document stops its stream before the record.
                """,
            evidence: [
                "QuantityAcquisitionTests", "CategoryAcquisitionTests", "StructuredHealthKitAcquisitionTests",
                "WorkoutRouteAcquisitionTests", "ClinicalDocumentAcquisitionTests", "HeartbeatSeriesAcquisitionTests",
                "ElectrocardiogramAcquisitionTests", "FoodAcquisitionTests", "QuantityCollectionCatalogTests",
                "HealthKitOmissionTests", "SourceFidelityExportTests"
            ]
        ),
        .sensorKit: FamilyFacts(
            acquisition: """
                The participant app fetches each accepted sensor with an anchored SensorKit fetch per sensor and \
                device and converts the batches with the Grove SensorKit converter.
                """,
            permission: "SensorKit authorization for the sensor, which requires the SensorKit research entitlement.",
            losses: """
                A batch the converter refuses stops the sensor's stream before the batch. Progress is kept per sensor \
                and device type. When SensorKit returns two devices of one type, Trove cannot tell them apart and reads \
                no data from that sensor.
                """,
            evidence: [
                "SensorKitCollectionCapabilityTests", "SensorKitHybridAcquisitionTests", "SensorKitRecordingAcquisitionTests",
                "SensorKitSliceSelectionTests", "FHIRSensorKitObservationTests", "FHIRSensorKitRecordingTests"
            ]
        ),
        .provider: FamilyFacts(
            acquisition: """
                The server fetches the approved sources of each connected account with stored checkpoints, as \
                [Provider Collection](Provider-Collection.md) describes.
                """,
            permission: """
                The participant's authorization of the provider account, limited to the registration's approved \
                scopes and source tokens.
                """,
            losses: """
                A consented measure group the converter cannot carry is kept as an omission with Grove's reasons \
                while the page continues.
                """,
            evidence: [
                "ProviderRegistrationTests", "ProviderIngestionTests", "ProviderWorkerTests", "WithingsChangeFeedTests",
                "ProviderFixtureAdmissionTests", "ProviderOmissionTests"
            ]
        )
    ]

    static func page(_ rows: [Row], groveRevision: String) -> String {
        var lines = header(groveRevision: groveRevision) + summary(rows)
        for family in Family.allCases {
            lines += section(family, rows: rows.filter { $0.family == family })
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func header(groveRevision: String) -> [String] {
        [
            "---",
            "title: Collection Coverage",
            "---",
            "",
            """
            <!--
            SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
            SPDX-License-Identifier: MIT
            -->
            """,
            "",
            "# Collection Coverage",
            "",
            """
            This page lists every row of the HealthKit, SensorKit and connected-provider inventories in Grove revision `\(groveRevision)` \
            with the coverage Trove provides.
            """,
            "`CollectionCoverageTests` computes it from the capabilities the server enables and fails when this page differs.",
            "Run the coverage test to regenerate the page.",
            "",
            "```sh",
            "TROVE_WRITE_COLLECTION_COVERAGE=1 swift test --package-path TroveServer --filter CollectionCoverageTests",
            "```",
            "",
            "Coverage states what Trove can collect.",
            "A missing sample does not establish refusal or non-adherence.",
            "",
            "## Coverage States",
            "",
            "| State | Meaning |",
            "| --- | --- |"
        ] + Coverage.allCases.map { "| \($0.rawValue) | \($0.definition) |" }
    }

    private static func summary(_ rows: [Row]) -> [String] {
        var lines = [
            "",
            "## Summary",
            "",
            "| Family | " + Coverage.allCases.map(\.rawValue).joined(separator: " | ") + " | Rows |",
            "| --- |" + String(repeating: " ---: |", count: Coverage.allCases.count + 1)
        ]
        for family in Family.allCases {
            let members = rows.filter { $0.family == family }
            let counts = Coverage.allCases.map { state in String(members.filter { $0.coverage == state }.count) }
            lines.append("| \(family.rawValue) | " + counts.joined(separator: " | ") + " | \(members.count) |")
        }
        return lines
    }

    private static func section(_ family: Family, rows: [Row]) -> [String] {
        guard let facts = facts[family] else {
            preconditionFailure("Every family states its shared facts")
        }
        let header = [
            "",
            "## \(family.rawValue)",
            "",
            "- **Acquisition:** \(facts.acquisition)",
            "- **Permission:** \(facts.permission)",
            "- **Custody and export:** \(custody)",
            "- **Known losses:** \(facts.losses)",
            "- **Evidence:** " + facts.evidence.map { "`\($0)`" }.joined(separator: ", ") + ".",
            "",
            "| Source | Coverage | Collected outputs | Detail |",
            "| --- | --- | --- | --- |"
        ]
        return header + rows.map { row in
            let outputs = row.collected.map { "`\($0.split(separator: "/").last.map(String.init) ?? $0)`" }
            let cells = [
                row.family == .provider ? row.source : "`\(row.source)`",
                row.coverage.rawValue,
                outputs.joined(separator: ", "),
                row.detail ?? ""
            ]
            return "| " + cells.map(cell).joined(separator: " | ") + " |"
        }
    }

    private static func cell(_ value: String) -> String {
        value.replacingOccurrences(of: "|", with: "\\|").replacingOccurrences(of: "\n", with: " ")
    }
}
