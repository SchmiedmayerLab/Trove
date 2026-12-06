//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Vapor


/// Uses restricted database and cleanup-capable storage credentials; not exposed through HTTP.
struct CleanupArtifactsCommand: AsyncCommand {
    struct Signature: CommandSignature {
        @Option(name: "limit", help: "Maximum artifacts and export attempts per sweep (1–100 each; default 100).") var limit: Int?
    }

    static let name = "cleanup-artifacts"

    let auditConfiguration: AuditConfiguration

    var help: String {
        "Remove expired unaccepted artifacts, unreferenced export objects and unused derived artifacts."
    }

    func run(using context: CommandContext, signature: Signature) async throws {
        let limit = signature.limit ?? 100
        guard (1...100).contains(limit) else { throw ArtifactStore.Failure.invalidCleanupBatch }
        let database = context.application.db(.psql)
        let provider = try S3ObjectStorageProvider(application: context.application, config: .init())
        let storage = ObjectStorageService(provider: provider)
        let failed: Int
        do {
            let artifacts = try await ArtifactStore(database: database, storage: storage)
                .cleanup(limit: limit, auditContext: .artifactCleanup(configuration: auditConfiguration))
            context.console.print("Artifact cleanup: \(artifacts.deleted) delete requests completed; \(artifacts.failed) failed.")
            let attempts = try await StudyExportExecution.cleanup(on: database, limit: limit) { prefix in
                try await provider.deletePrefix(prefix)
            }
            context.console.print("Study export cleanup: \(attempts.deleted) attempts swept; \(attempts.failed) failed.")
            let swept = try await DerivedArtifactCache(storage: storage).sweep()
            context.console.print("Derived artifact sweep: \(swept) unreachable entries deleted.")
            failed = artifacts.failed + attempts.failed
        } catch {
            try? await storage.shutdown()
            throw error
        }
        try await storage.shutdown()
        guard failed == 0 else { throw ServerError.internalServerError("Artifact cleanup requires retry") }
    }
}
