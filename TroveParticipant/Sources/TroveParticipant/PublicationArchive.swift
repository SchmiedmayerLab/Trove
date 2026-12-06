//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import GroveLocalization
import GroveStudyDefinition
import ModelsR4
import TroveAPITypes
import ZIPFoundation


struct PublicationArchive {
    private typealias Failure = StudyBundleStore.StoreError

    private struct DefinitionFormat: Decodable {
        let schemaVersion: String
    }

    private struct ExtractionPlan {
        var children: [[String]: Set<String>] = [[]: []]
        var files: [(components: [String], entry: ArchiveEntry)] = []
        private var filePaths: Set<[String]> = []
        private var explicitPaths: Set<[String]> = []
        private var aliases: [String: String] = [:]

        mutating func add(_ components: [String], entry: ArchiveEntry) throws {
            guard explicitPaths.insert(components).inserted else { throw Failure.invalidArchive }
            var parent: [String] = []
            for (index, component) in components.enumerated() {
                let child = parent + [component]
                let path = child.joined(separator: "/")
                let key = path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
                if let existing = aliases.updateValue(path, forKey: key), !existing.utf8.elementsEqual(path.utf8) {
                    throw Failure.invalidArchive
                }
                children[parent, default: []].insert(component)
                if index < components.count - 1 || entry.record.isDirectory {
                    guard !filePaths.contains(child) else { throw Failure.invalidArchive }
                    // The leaf may be an explicit empty directory.
                    if children[child] == nil {
                        children[child] = []
                    }
                } else {
                    guard children[child] == nil else { throw Failure.invalidArchive }
                    filePaths.insert(child)
                    files.append((child, entry))
                }
                parent = child
            }
        }
    }

    private struct ArchiveEntry {
        let record: PublicationZIPLayout.Record
        let entry: Entry
    }

    static let maximumZIPBytes = PublicationArchiveBudget.maximumZIPBytes

    private let layout: PublicationZIPLayout
    private let archive: Archive
    private let entries: [ArchiveEntry]

    init(bytes: Data, acknowledgment: StudyBundleStore.Acknowledgment) throws {
        guard bytes.count <= Self.maximumZIPBytes else { throw Failure.archiveTooLarge }
        guard Self.sha256(bytes) == acknowledgment.bundleSHA256 else { throw Failure.digestMismatch }
        let layout = try PublicationZIPLayout(bytes: bytes, maximumEntries: PublicationArchiveBudget.maximumEntries)
        let records = try layout.records()
        guard let archive = try? Archive(data: bytes, accessMode: .read, pathEncoding: .utf8) else { throw Failure.invalidArchive }
        let entries = Array(archive)
        guard entries.count == records.count else { throw Failure.invalidArchive }
        self.entries = try zip(records, entries).map { record, entry in
            let expectedType: Entry.EntryType = record.isDirectory ? .directory : .file
            guard entry.type == expectedType else { throw Failure.invalidArchive }
            return ArchiveEntry(record: record, entry: entry)
        }
        self.layout = layout
        self.archive = archive
    }

    static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func isSafeComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".."
            && !component.utf8.contains(where: { [0x2f, 0x5c, 0x3a].contains($0) })
            && component.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func pathComponents(_ path: String, isDirectory: Bool) throws -> [String] {
        var bytes = path.utf8[...]
        if isDirectory && bytes.last == 0x2f {
            bytes = bytes.dropLast()
        }
        let components = bytes.split(separator: 0x2f, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF8.self)
        }
        guard (1...32).contains(components.count), components.allSatisfy(isSafeComponent) else {
            throw Failure.invalidArchive
        }
        return components
    }

    private static func destination(for components: [String], in directory: URL, isDirectory: Bool) -> URL {
        var url = directory
        for (index, component) in components.enumerated() {
            url.append(component: component, directoryHint: isDirectory || index < components.count - 1 ? .isDirectory : .notDirectory)
        }
        return url
    }

    private static func requireType(_ expected: FileAttributeType, at url: URL) throws {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == expected else {
            throw Failure.invalidStoredBundle
        }
    }

    private static func validateInventory(_ plan: ExtractionPlan, in directory: URL) throws {
        for (components, names) in plan.children {
            let url = destination(for: components, in: directory, isDirectory: true)
            let expected = components.isEmpty ? names.union([StudyBundleStore.archiveFilename]) : names
            let actual = try FileManager.default.contentsOfDirectory(atPath: url.path)
            // Foundation can decompose Unicode in filenames. Preserve case and require one item per planned name.
            guard actual.count == expected.count, Set(actual) == expected else { throw Failure.invalidStoredBundle }
        }
    }

    func open(in directory: URL, extract: Bool, acknowledgment: StudyBundleStore.Acknowledgment) throws -> StudyBundle {
        let root = try bundleRoot(studyID: acknowledgment.studyID)
        let plan = try extractionPlan(root: root)

        // Create or verify parents before touching any descendant.
        for components in plan.children.keys.sorted(by: { $0.count < $1.count }) where !components.isEmpty {
            let url = Self.destination(for: components, in: directory, isDirectory: true)
            if extract {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                try Self.requireType(.typeDirectory, at: url)
            }
        }
        if !extract {
            try Self.validateInventory(plan, in: directory)
        }
        for (components, entry) in plan.files {
            let url = Self.destination(for: components, in: directory, isDirectory: false)
            try process(entry, at: url, extract: extract)
        }
        if extract {
            try Self.validateInventory(plan, in: directory)
        }

        let bundleURL = Self.destination(for: [root], in: directory, isDirectory: true)
        let definitionBytes = try Data(contentsOf: bundleURL.appending(component: "definition.json"))
        let decoder = JSONDecoder()
        // Grove compares semantic version precedence, which ignores build metadata.
        guard (try? decoder.decode(DefinitionFormat.self, from: definitionBytes))?.schemaVersion == StudyDefinition.schemaVersion.description,
              let definition = try? decoder.decode(
                  StudyDefinition.self, from: definitionBytes, configuration: .init(allowTrivialSchemaMigrations: false)
              ) else { throw Failure.invalidArchive }
        guard definition.id == acknowledgment.studyID, definition.studyRevision == acknowledgment.revision else {
            throw Failure.bundleIdentityMismatch
        }
        let policyURL = bundleURL.appending(component: PublicationCollectionPolicy.filename, directoryHint: .notDirectory)
        try PublicationCollectionPolicy.validate(at: policyURL, acknowledgment: acknowledgment)
        try Self.validateDefinition(definition, in: bundleURL, plan: plan)
        return try StudyBundle(bundleUrl: bundleURL)
    }

    private func bundleRoot(studyID: UUID) throws -> String {
        guard let first = entries.first else { throw Failure.invalidArchive }
        let components = try Self.pathComponents(first.record.path, isDirectory: first.record.isDirectory)
        guard let root = components.first, root.hasSuffix(".\(StudyBundle.fileExtension)"),
              UUID(uuidString: String(root.dropLast(StudyBundle.fileExtension.count + 1))) == studyID else {
            throw Failure.bundleIdentityMismatch
        }
        return root
    }

    private func extractionPlan(root: String) throws -> ExtractionPlan {
        var plan = ExtractionPlan()
        var budget = PublicationArchiveBudget()

        for member in entries {
            let entry = member.entry
            let isDirectory = member.record.isDirectory
            let components = try Self.pathComponents(member.record.path, isDirectory: isDirectory)
            guard let first = components.first, first.utf8.elementsEqual(root.utf8),
                  isDirectory || (entry.type == .file && components.count > 1) else {
                throw Failure.invalidArchive
            }
            if isDirectory && (entry.isCompressed || entry.uncompressedSize != 0 || entry.compressedSize != 0 || entry.checksum != 0) {
                throw Failure.invalidArchive
            }
            guard budget.includeEntry(expandedBytes: entry.uncompressedSize) else { throw Failure.archiveTooLarge }

            try plan.add(components, entry: member)
        }

        let rootFiles = plan.files.lazy.map(\.components).filter { $0.count == 2 }.map { Array($0[1].utf8) }
        guard rootFiles.contains(Array("definition.json".utf8)),
              rootFiles.contains(Array(PublicationCollectionPolicy.filename.utf8)) else {
            throw Failure.invalidArchive
        }
        return plan
    }

    private func process(_ member: ArchiveEntry, at url: URL, extract: Bool) throws {
        let entry = member.entry
        let file: FileHandle
        if extract {
            try Data().write(to: url, options: .withoutOverwriting)
            file = try FileHandle(forWritingTo: url)
        } else {
            try Self.requireType(.typeRegular, at: url)
            file = try FileHandle(forReadingFrom: url)
        }
        defer { try? file.close() }

        var remaining = entry.uncompressedSize
        func consume(_ chunk: Data) throws {
            guard chunk.count <= remaining else { throw Failure.invalidArchive }
            remaining -= UInt64(chunk.count)
            if extract {
                try file.write(contentsOf: chunk)
            } else if !chunk.isEmpty, try file.read(upToCount: chunk.count) != chunk {
                throw Failure.invalidStoredBundle
            }
        }
        let checksum: UInt32
        if let range = member.record.deflateRange {
            checksum = try layout.inflate(range, consume: consume)
        } else {
            checksum = try archive.extract(entry, consumer: consume)
        }
        guard remaining == 0, checksum == entry.checksum else { throw Failure.invalidArchive }
        if !extract, !(try file.read(upToCount: 1) ?? Data()).isEmpty {
            throw Failure.invalidStoredBundle
        }
    }
}


extension PublicationArchive {
    private static func resources(
        for reference: StudyBundle.FileReference,
        in bundleURL: URL,
        plan: ExtractionPlan
    ) throws -> [LocalizedFileResource.Resolved] {
        let category = reference.category.rawValue
        guard isSafeComponent(category), isSafeComponent(reference.filename),
              isSafeComponent(reference.fileExtension) else {
            throw Failure.invalidArchive
        }
        let resource = LocalizedFileResource("\(reference.filename).\(reference.fileExtension)")
        let subdirectory = [bundleURL.lastPathComponent, category]
        let urls = (plan.children[subdirectory] ?? []).map { name in
            destination(for: [category, name], in: bundleURL, isDirectory: false)
        }
        let matches = LocalizedFileResolution.selectCandidatesIgnoringLocalization(matching: resource, from: urls)
        guard matches.allSatisfy({ plan.children[subdirectory + [$0.url.lastPathComponent]] == nil }) else {
            throw Failure.invalidArchive
        }
        return matches
    }

    private static func validateText(_ reference: StudyBundle.FileReference, in bundleURL: URL, plan: ExtractionPlan) throws {
        guard reference.fileExtension == "md" else { throw Failure.invalidArchive }
        let files = try resources(for: reference, in: bundleURL, plan: plan)
        guard !files.isEmpty, Set(files.map(\.localization)).count == files.count else {
            throw Failure.invalidArchive
        }
        for file in files {
            let bytes = try Data(contentsOf: file.url)
            guard !bytes.isEmpty, String(data: bytes, encoding: .utf8) != nil else { throw Failure.invalidArchive }
        }
    }

    private static func validateQuestionnaire(
        _ reference: StudyBundle.FileReference,
        in bundleURL: URL,
        plan: ExtractionPlan
    ) throws {
        let files = try resources(for: reference, in: bundleURL, plan: plan)
        guard reference.category == .questionnaire, reference.fileExtension == "json",
              files.count == 1, let file = files.first else {
            throw Failure.invalidArchive
        }
        // Decode the exact archived resource. Grove's questionnaire accessor can merge locale files.
        let bytes = try Data(contentsOf: file.url)
        guard case .questionnaire(let questionnaire) = try? JSONDecoder().decode(ResourceProxy.self, from: bytes),
              let language = questionnaire.language?.value?.string, LocalizationKey(language) == file.localization else {
            throw Failure.invalidArchive
        }
    }

    private static func validateDefinition(_ definition: StudyDefinition, in bundleURL: URL, plan: ExtractionPlan) throws {
        let componentIDs = Set(definition.components.map(\.id))
        let schedules = definition.componentSchedules
        guard componentIDs.count == definition.components.count, Set(schedules.map(\.id)).count == schedules.count,
              schedules.allSatisfy({ componentIDs.contains($0.componentId) }) else { throw Failure.invalidArchive }

        if let consent = definition.metadata.consentFileRef {
            guard consent.category == .consent else { throw Failure.invalidArchive }
            try validateText(consent, in: bundleURL, plan: plan)
        }
        for component in definition.components {
            switch component {
            case .informational(let article):
                guard article.fileRef.category == .informationalArticle else { throw Failure.invalidArchive }
                try validateText(article.fileRef, in: bundleURL, plan: plan)
            case .questionnaire(let questionnaire):
                try validateQuestionnaire(questionnaire.fileRef, in: bundleURL, plan: plan)
            case .healthDataCollection, .timedWalkingTest, .customActiveTask:
                break
            }
        }
    }
}
