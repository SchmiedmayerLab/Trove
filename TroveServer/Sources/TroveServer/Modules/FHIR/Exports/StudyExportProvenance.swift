// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import ModelsR4


/// A single derivation resource can contain every grant and target of a captured event.
/// The projection owner appends grants and targets in order, then streams the finished entry.
final class StudyExportProvenance {
    /// The finished entry. Each write replays both spools from their start in bounded chunks.
    final class Entry: Sendable {
        let id: String
        private let fields: [String: StudyProjectionJSON]
        private let entities: FileHandle
        private let targets: FileHandle

        var streamed: StudyExportProjection.Streamed {
            .init(address: "urn:uuid:" + id, type: .provenance, id: id) { sink in try self.write(to: sink) }
        }

        fileprivate init(id: String, fields: [String: StudyProjectionJSON], entities: FileHandle, targets: FileHandle) {
            self.id = id
            self.fields = fields
            self.entities = entities
            self.targets = targets
        }

        func write(to sink: (Data) throws -> Void) throws {
            try sink(Data(#"{"fullUrl":"#.utf8))
            try sink(StudyProjectionJSON.string("urn:uuid:" + id).encoded())
            try sink(Data(#","resource":{"#.utf8))
            for (index, key) in (Array(fields.keys) + ["entity", "target"]).sorted().enumerated() {
                if index > 0 { try sink(Data(",".utf8)) }
                try sink(JSONEncoder().encode(key))
                try sink(Data(":".utf8))
                if let field = fields[key] {
                    try sink(field.encoded())
                } else {
                    try sink(Data("[".utf8))
                    let spool = key == "entity" ? entities : targets
                    try spool.seek(toOffset: 0)
                    while let bytes = try spool.read(upToCount: StudyExportArchiveWriter.chunkSize), !bytes.isEmpty {
                        try _Concurrency.Task.checkCancellation()
                        try sink(bytes)
                    }
                    try sink(Data("]".utf8))
                }
            }
            try sink(Data("}}".utf8))
        }

        deinit {
            try? entities.close()
            try? targets.close()
        }
    }

    let id: String
    private let context: StudyPointExport.Context
    private let entities: FileHandle
    private let targets: FileHandle
    private var previousGrant: UUID?
    private var hasTarget = false
    private var finished = false

    init(context: StudyPointExport.Context) throws {
        id = StudyProjectionIdentity.projected(context.projectionIdentity, name: "derivation").uuidString.lowercased()
        self.context = context
        entities = try StudyExportArchiveContents.openSpool()
        do {
            targets = try StudyExportArchiveContents.openSpool()
        } catch {
            try? entities.close()
            throw error
        }
    }

    func appendGrant(_ grant: UUID) throws {
        guard !finished, previousGrant.map({ $0 < grant }) ?? true else { throw ServerError.unexpectedError }
        if previousGrant != nil { try entities.write(contentsOf: Data(",".utf8)) }
        try entities.write(contentsOf: StudyPointExport.source(grant, system: context.grantSystem.rawValue).encoded())
        previousGrant = grant
    }

    func appendTarget(_ fullURL: String) throws {
        guard !finished else { throw ServerError.unexpectedError }
        if hasTarget { try targets.write(contentsOf: Data(",".utf8)) }
        try targets.write(contentsOf: StudyPointExport.reference(fullURL).encoded())
        hasTarget = true
    }

    /// Hands both spools to the finished entry, which closes them when it is released.
    func finish(policies: [String], taskSource: StudyProjectionJSON? = nil) throws -> Entry {
        guard !finished, hasTarget, previousGrant != nil else { throw ServerError.unexpectedError }
        let fields = try StudyPointExport.derivationFields(id: id, context: context, policies: policies)
        if let taskSource {
            try entities.write(contentsOf: Data(",".utf8))
            try entities.write(contentsOf: taskSource.encoded())
        }
        finished = true
        return Entry(id: id, fields: fields, entities: entities, targets: targets)
    }

    deinit {
        if !finished {
            try? entities.close()
            try? targets.close()
        }
    }
}
