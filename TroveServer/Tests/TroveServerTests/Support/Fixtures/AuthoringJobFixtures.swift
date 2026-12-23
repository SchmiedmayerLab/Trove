//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Fluent
import Foundation
@testable import TroveServer


/// One authoring job in each state a restored database can hold.
struct AuthoringJobFixtures: Sendable {
    /// Queued, extracting, extracted, in candidate review and unsupported.
    let open: [UUID]
    let applied: UUID
    let cancelled: UUID
    let expired: UUID

    static func create(on database: any Database) async throws -> Self {
        let group = try await GroupFixtures.createGroup(on: database)
        let study = try await StudyFixtures.createStudy(on: database, groupId: group.requireId())
        let passages = Data("{}".utf8)
        func add(_ update: (AuthoringJobRecord) -> Void) async throws -> UUID {
            try await create(study: study, on: database, update)
        }
        let open = try await [
            add { _ in },
            add {
                $0.status = .extracting
                $0.attempt = UUID()
                $0.leaseUntil = Date().addingTimeInterval(60)
            },
            add {
                $0.status = .extracted
                $0.passages = passages
            },
            add {
                $0.status = .extracted
                $0.passages = passages
                $0.candidate = Data("{}".utf8)
                $0.attempt = UUID()
                $0.leaseUntil = Date().addingTimeInterval(60)
            },
            add { $0.status = .unsupported }
        ]
        return try await .init(
            open: open,
            applied: add {
                $0.status = .extracted
                $0.passages = passages
                $0.candidate = Data("{}".utf8)
                $0.appliedRevision = study.draftRevision
            },
            cancelled: add { $0.erase(as: .cancelled) },
            expired: add { $0.erase(as: .expired) }
        )
    }

    static func create(
        study: Study, on database: any Database, _ update: (AuthoringJobRecord) -> Void = { _ in }
    ) async throws -> UUID {
        let source = Data("Synthetic source".utf8)
        let id = UUID()
        let job = AuthoringJobRecord()
        job.id = id
        job.studyID = try study.requireId()
        job.ownerKey = String(repeating: "a", count: 64)
        job.requestID = UUID()
        job.baseRevision = study.draftRevision
        job.status = .queued
        job.workUntil = Date().addingTimeInterval(600)
        job.source = source
        job.format = .text
        job.digest = ArtifactStore.digest(source)
        update(job)
        try await job.create(on: database)
        return id
    }

    static func status(of id: UUID, on database: any Database) async throws -> String? {
        try await AuthoringJobRecord.find(id, on: database)?.status.rawValue
    }
}
