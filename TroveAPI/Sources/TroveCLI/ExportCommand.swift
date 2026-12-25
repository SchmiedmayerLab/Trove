// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import ArgumentParser
import Foundation
import TroveAPIClient


#if canImport(Darwin)
import Darwin


#else
import Glibc


#endif


struct ExportCommand: AsyncParsableCommand {
    struct WaitOptions: ParsableArguments {
        @Option(help: "Minutes to wait for the archive (1-1440). Preparation continues on the server.") var waitMinutes = 60

        /// The number of status reads at the ten-second poll interval.
        var maximumReads: Int {
            waitMinutes * 6
        }

        func validate() throws {
            guard (1...1440).contains(waitMinutes) else { throw CLIError.invalidInput }
        }
    }

    struct Options: ParsableArguments {
        @OptionGroup var connection: ConnectionOptions
        @Option(transform: CLIInput.uuid) var study: UUID
        @Argument(transform: CLIInput.uuid) var export: UUID
    }

    struct Create: AsyncParsableCommand {
        @OptionGroup var connection: ConnectionOptions
        @OptionGroup var capture: ExportCaptureOptions
        @Option(transform: CLIInput.uuid) var study: UUID
        @Option(transform: CLIInput.uuid) var requestId: UUID
        @Flag var history = false
        @OptionGroup var wait: WaitOptions
        @Flag(help: "Capture membership without requesting preparation.") var queueOnly = false

        func run() async throws {
            let scope = try capture.value()
            try await connection.withStreamingClient { client in
                let (job, id) = try await client.createStudyExport(
                    study, requestID: requestId, versions: history ? .history : .current, scope: scope
                )
                if queueOnly || job.status == .ready {
                    try CLIInput.write(job)
                } else {
                    let ready = try await client.prepareStudyExport(
                        study, export: id, captured: job, maximumReads: wait.maximumReads, report: ExportCommand.report
                    )
                    try CLIInput.write(ready)
                }
            }
        }
    }

    struct Get: AsyncParsableCommand {
        @OptionGroup var options: Options

        func run() async throws {
            try await options.connection.withStreamingClient { client in
                let job = try await client.getStudyExport(options.study, export: options.export)
                try CLIInput.write(job)
            }
        }
    }

    struct Execute: AsyncParsableCommand {
        @OptionGroup var options: Options
        @OptionGroup var wait: WaitOptions

        func run() async throws {
            try await options.connection.withStreamingClient { client in
                let captured = try await client.getStudyExport(options.study, export: options.export)
                let ready = try await client.prepareStudyExport(
                    options.study,
                    export: options.export,
                    captured: captured,
                    maximumReads: wait.maximumReads,
                    report: ExportCommand.report
                )
                try CLIInput.write(ready)
            }
        }
    }

    struct Page: AsyncParsableCommand {
        @OptionGroup var options: Options
        @Option var offset = 0
        @Option var limit = 20

        func run() async throws {
            guard offset >= 0, (1...100).contains(limit) else { throw CLIError.invalidInput }
            try await options.connection.withStreamingClient { client in
                let page = try await client.getStudyExportPage(options.study, export: options.export, offset: offset, limit: limit)
                try CLIInput.write(page)
            }
        }
    }

    struct Download: AsyncParsableCommand {
        @OptionGroup var options: Options

        static func writeArchive(
            study: UUID,
            export: UUID,
            using session: AuthoringClient,
            temporaryDirectory: URL = FileManager.default.temporaryDirectory,
            writeChunk: (Data) throws -> Void
        ) async throws {
            let manifest = try await session.getStudyExport(study, export: export)
            guard manifest.status == .ready, let size = manifest.byteCount, size >= 0,
                  let checksum = manifest.sha256, checksum.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else {
                throw CLIError.requestFailed
            }
            try await session.request(revision: nil) { client in
                let body = try await client.downloadStudyExport(.init(
                    path: .init(studyId: study.uuidString, exportId: export.uuidString)
                )).ok.body.binary
                try await ExportArchiveOutput.write(body, size: size, checksum: checksum, in: temporaryDirectory, writeChunk: writeChunk)
            }
        }

        func run() async throws {
            // A terminal would interpret the archive's bytes.
            guard isatty(STDOUT_FILENO) == 0 else { throw CLIError.exportOutputIsTerminal }
            // Let a closed stdout pipe surface as a write error.
            _ = signal(SIGPIPE, SIG_IGN)
            try await options.connection.withStreamingClient { session in
                try await Self.writeArchive(study: options.study, export: options.export, using: session) { bytes in
                    try FileHandle.standardOutput.write(contentsOf: bytes)
                }
            }
        }
    }

    static let configuration = CommandConfiguration(
        commandName: "export", subcommands: [Create.self, Get.self, Execute.self, Page.self, Download.self]
    )

    private static func report(_ state: Components.Schemas.FrozenExportPreparation) {
        guard isatty(STDERR_FILENO) != 0 else {
            return
        }
        let message: String
        switch state {
        case .queued: message = "Export preparation queued."
        case .preparing: message = "Preparing export archive."
        case .awaiting, .blocked: return
        }
        try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
    }
}


extension AuthoringClient {
    private static func checkedExport(
        _ job: Components.Schemas.FrozenExport, study: UUID, export: UUID
    ) throws -> Components.Schemas.FrozenExport {
        guard UUID(uuidString: job.studyId) == study, UUID(uuidString: job.id) == export else {
            throw CLIError.requestFailed
        }
        return job
    }

    func createStudyExport(
        _ study: UUID,
        requestID: UUID,
        versions: Components.Schemas.StudyDataVersions,
        scope: Components.Schemas.FrozenExportScope? = nil
    ) async throws -> (job: Components.Schemas.FrozenExport, id: UUID) {
        try await request(revision: nil) { client in
            let job = try await client.createStudyExport(.init(
                path: .init(studyId: study.uuidString),
                body: .json(.init(requestId: requestID.uuidString, versions: versions, scope: scope))
            )).ok.body.json
            guard UUID(uuidString: job.studyId) == study, let id = UUID(uuidString: job.id), job.versions == versions,
                  ExportCaptureOptions.confirms(job.scope, requested: scope) else {
                throw CLIError.requestFailed
            }
            return (job, id)
        }
    }

    private func submitStudyExport(_ study: UUID, export: UUID) async throws -> Components.Schemas.FrozenExport {
        try await request(revision: nil) { client in
            let job = try await client.executeStudyExport(.init(
                path: .init(studyId: study.uuidString, exportId: export.uuidString),
                query: .init(background: true)
            )).ok.body.json
            return try Self.checkedExport(job, study: study, export: export)
        }
    }

    /// Every failure names the export, so its owner can continue with `trove export execute`.
    func prepareStudyExport(
        _ study: UUID,
        export: UUID,
        captured: Components.Schemas.FrozenExport,
        maximumReads: Int,
        wait: () async throws -> Void = { try await Task.sleep(for: .seconds(10)) },
        report: (Components.Schemas.FrozenExportPreparation) -> Void
    ) async throws -> Components.Schemas.FrozenExport {
        do {
            try Task.checkCancellation()
            var manifest = try await submitStudyExport(study, export: export)
            var previous: Components.Schemas.FrozenExportPreparation?
            for read in 0...maximumReads {
                if read > 0 {
                    try await wait()
                    try Task.checkCancellation()
                    do {
                        manifest = try await getStudyExport(study, export: export)
                    } catch CLIError.httpStatus(503) {
                        // The server has no free connection, cannot reach the identity provider, or cannot lock the records of an
                        // export that has just finished.
                        continue
                    }
                }
                try Task.checkCancellation()
                // Only a ready export has no preparation state, and a submitted one is no longer awaiting preparation.
                guard manifest.versions == captured.versions, ExportCaptureOptions.confirms(manifest.scope, requested: captured.scope),
                      (manifest.status == .ready) == (manifest.preparation == nil), manifest.preparation != .awaiting else {
                    throw CLIError.requestFailed
                }
                guard let state = manifest.preparation else {
                    return manifest
                }
                guard state != .blocked else {
                    throw CLIError.exportPreparationBlocked
                }
                if state != previous {
                    report(state)
                    previous = state
                }
            }
            throw CLIError.exportPreparationPending
        } catch {
            guard let failure = CLIError.preservingCancellation(error) as? CLIError else {
                throw error
            }
            throw CLIError.exportPreparationFailed(export, failure)
        }
    }

    func getStudyExport(_ study: UUID, export: UUID) async throws -> Components.Schemas.FrozenExport {
        try await request(revision: nil) { client in
            let job = try await client.getStudyExport(.init(
                path: .init(studyId: study.uuidString, exportId: export.uuidString)
            )).ok.body.json
            return try Self.checkedExport(job, study: study, export: export)
        }
    }

    func getStudyExportPage(_ study: UUID, export: UUID, offset: Int, limit: Int) async throws -> Components.Schemas.FrozenExportPage {
        try await request(revision: nil) { client in
            let page = try await client.getStudyExportPage(.init(
                path: .init(studyId: study.uuidString, exportId: export.uuidString),
                query: .init(offset: offset, limit: limit)
            )).ok.body.json
            guard UUID(uuidString: page.exportId) == export, page.members.count <= limit else {
                throw CLIError.requestFailed
            }
            if let next = page.nextOffset, page.members.isEmpty || next < page.members.count || next - page.members.count != offset {
                throw CLIError.requestFailed
            }
            return page
        }
    }
}
