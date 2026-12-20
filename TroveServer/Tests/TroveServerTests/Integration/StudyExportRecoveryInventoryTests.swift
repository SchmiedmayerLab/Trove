// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import TroveServer
import Vapor


extension StudyExportRecoveryClosureTests {
    @Test
    func rejectsMissingExtraAndWrongOwnershipBeforeReadback() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            let selected = try #require(await provider.recoveryInventory.first)
            let wrongStudy = Closure.VersionInventory(studyID: UUID(), scope: selected.scope, objects: selected.objects)
            let wrongAttempt = Closure.VersionInventory(
                studyID: selected.studyID, scope: .init(jobID: selected.scope.jobID, attemptID: UUID()), objects: selected.objects
            )
            let extra = Closure.VersionInventory(studyID: UUID(), scope: .init(jobID: UUID(), attemptID: UUID()), objects: [])
            for inventory in [[], [wrongStudy], [wrongAttempt], [extra], [selected, extra]] {
                await #expect(throws: Closure.Failure.invalidInventory) {
                    _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: inventory)
                }
            }
            await #expect(throws: Closure.Failure.duplicateIdentity) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: [selected, selected])
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test
    func rejectsMissingAndRepeatedObjectVersionBindings() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            let descriptor = try await Self.publish(header, provider: provider, on: app.db)
            let selected = try #require(await provider.recoveryInventory.first)
            let missing = Closure.VersionInventory(
                studyID: selected.studyID, scope: selected.scope, objects: Array(selected.objects.dropLast())
            )
            await #expect(throws: RecoveryExportVersionReader.Failure.invalidInventory) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: [missing])
            }
            let duplicate = Closure.VersionInventory(
                studyID: selected.studyID, scope: selected.scope, objects: selected.objects + [try #require(selected.objects.first)]
            )
            await #expect(throws: Closure.Failure.duplicateIdentity) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: [duplicate])
            }
            var wrong = selected.objects
            let index = try #require(wrong.firstIndex { $0.logicalKey == descriptor.scope.rootsKey })
            let root = wrong[index]
            wrong[index] = .init(
                target: root.target,
                logicalKey: root.logicalKey,
                key: root.key,
                versionID: "wrong-exact-version",
                lastModified: root.lastModified,
                byteCount: root.byteCount,
                sha256: root.sha256,
                contentType: root.contentType,
                metadata: root.metadata
            )
            let incorrect = Closure.VersionInventory(studyID: selected.studyID, scope: selected.scope, objects: wrong)
            await #expect(throws: RecoveryExportVersionReader.Failure.identityMismatch) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: [incorrect])
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test
    func rejectsRepeatedVersionAcrossExports() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let first = try await Self.capture(on: app.db)
            let second = try await Self.capture(on: app.db)
            _ = try await Self.publish(first, provider: provider, on: app.db)
            _ = try await Self.publish(second, provider: provider, on: app.db)
            let selections = await provider.recoveryInventory
            try #require(selections.count == 2)
            let firstObject = try #require(selections[0].objects.first)
            let secondObject = try #require(selections[1].objects.first)
            let repeated = RecoveryExportVersionReader.Observation(
                target: secondObject.target,
                logicalKey: secondObject.logicalKey,
                key: secondObject.key,
                versionID: firstObject.versionID,
                lastModified: secondObject.lastModified,
                byteCount: secondObject.byteCount,
                sha256: secondObject.sha256,
                contentType: secondObject.contentType,
                metadata: secondObject.metadata
            )
            let duplicateVersion = Closure.VersionInventory(
                studyID: second.studyID, scope: selections[1].scope, objects: [repeated] + Array(selections[1].objects.dropFirst())
            )
            await #expect(throws: Closure.Failure.duplicateIdentity) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: [selections[0], duplicateVersion])
            }
            #expect(await provider.downloads.isEmpty)
        }
    }

    @Test
    func rejectsExtraObjectInOneExportInventory() async throws {
        try await TestApp.withApp { app, _ in
            let provider = ArchiveTestStorage()
            let header = try await Self.capture(on: app.db)
            _ = try await Self.publish(header, provider: provider, on: app.db)
            let selected = try #require(await provider.recoveryInventory.first)
            let object = try #require(selected.objects.first)
            let logical = selected.scope.segmentKey(999)
            let extra = RecoveryExportVersionReader.Observation(
                target: object.target,
                logicalKey: logical,
                key: "artifacts/" + logical,
                versionID: UUID().uuidString,
                lastModified: object.lastModified,
                byteCount: object.byteCount,
                sha256: object.sha256,
                contentType: object.contentType,
                metadata: object.metadata
            )
            let surplus = Closure.VersionInventory(studyID: header.studyID, scope: selected.scope, objects: selected.objects + [extra])
            await #expect(throws: RecoveryExportVersionReader.Failure.invalidInventory) {
                _ = try await Self.verify(on: app.db, provider: provider, limits: Self.standard, inventory: [surplus])
            }
            #expect(await provider.downloads.isEmpty)
        }
    }
}
