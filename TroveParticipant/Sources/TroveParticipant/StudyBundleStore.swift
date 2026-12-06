//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Darwin
import Foundation
import GroveStudyDefinition


/// Stores immutable participant study bundles under a private, deployment-specific directory.
public struct StudyBundleStore: Sendable {
    /// Downloads the published ZIP using credentials for the supplied account.
    public typealias ArchiveLoader = @Sendable (Account, Acknowledgment) async throws -> Data

    /// The issuer and subject of the authenticated or previously authenticated account.
    public struct Account: Encodable, Sendable {
        public let issuer: URL
        public let subject: String

        public init(issuer: URL, subject: String) {
            self.issuer = issuer
            self.subject = subject
        }
    }

    /// The revision and exact ZIP digest acknowledged for this account, supplied by the caller.
    public struct Acknowledgment: Sendable {
        public let studyID: UUID
        public let revision: UInt
        public let bundleSHA256: String

        public init(studyID: UUID, revision: UInt, bundleSHA256: String) throws {
            guard revision > 0, bundleSHA256.utf8.count == 64,
                  bundleSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw StoreError.invalidAcknowledgment
            }
            self.studyID = studyID
            self.revision = revision
            self.bundleSHA256 = bundleSHA256
        }
    }

    public enum StoreError: Error, Equatable {
        case invalidAcknowledgment
        case invalidArchive
        case archiveTooLarge
        case digestMismatch
        case bundleIdentityMismatch
        case invalidStoredBundle
    }

    private struct Location {
        let account: URL
        let study: URL
        let revision: URL
    }

    private struct AccountCacheKey: Encodable {
        let deploymentNamespace: String
        let issuer: String
        let subject: String
    }

    static let archiveFilename = "bundle.zip"

    private let root: URL
    private let deploymentNamespace: String
    private let loadArchive: ArchiveLoader

    /// Supply an app-private directory and the stable, configured UUID of the Trove deployment.
    public init(root: URL, deploymentNamespace: UUID, loadArchive: @escaping ArchiveLoader) {
        self.root = root
        self.deploymentNamespace = deploymentNamespace.uuidString.lowercased()
        self.loadArchive = loadArchive
    }

    /// Uses the configured backend URL as the deployment identity.
    public init(root: URL, deployment: URL, loadArchive: @escaping ArchiveLoader) {
        self.root = root
        deploymentNamespace = deployment.absoluteString
        self.loadArchive = loadArchive
    }

    private static func createPrivateDirectory(at url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch CocoaError.fileWriteFileExists {
            // A concurrent install may have created this directory.
        }
        guard try fileType(at: url) == .typeDirectory else {
            throw StoreError.invalidStoredBundle
        }
    }

    private static func fileType(at url: URL) throws -> FileAttributeType? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Returns the installed bundle, or downloads and installs it if this revision is absent.
    /// A conflicting or damaged installation fails without replacing its bytes.
    public func install(for account: Account, acknowledgment: Acknowledgment) async throws -> StudyBundle {
        let location = try location(for: account, acknowledgment: acknowledgment)
        if let installed = try openInstalled(at: location, acknowledgment: acknowledgment) {
            return installed
        }

        let bytes = try await loadArchive(account, acknowledgment)
        try Task.checkCancellation()
        let archive = try PublicationArchive(bytes: bytes, acknowledgment: acknowledgment)

        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try Self.fileType(at: root) == .typeDirectory else { throw StoreError.invalidStoredBundle }
        try Self.createPrivateDirectory(at: location.account)
        try Self.createPrivateDirectory(at: location.study)

        let staging = location.study.appending(component: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }

        try bytes.write(to: staging.appending(component: Self.archiveFilename), options: .withoutOverwriting)
        let bundle = try archive.open(in: staging, extract: true, acknowledgment: acknowledgment)
        try Task.checkCancellation()
        // Publish within the same directory, atomically and without replacing an existing entry.
        if renamex_np(staging.path, location.revision.path, UInt32(RENAME_EXCL)) != 0 {
            let failure = POSIXErrorCode(rawValue: errno) ?? .EIO
            if failure == .EEXIST, let installed = try openInstalled(at: location, acknowledgment: acknowledgment) {
                return installed
            }
            throw POSIXError(failure)
        }
        return try StudyBundle(bundleUrl: location.revision.appending(component: bundle.bundleUrl.lastPathComponent, directoryHint: .isDirectory))
    }

    /// Opens the acknowledged revision from local storage. A missing revision returns nil.
    public func openOffline(for account: Account, acknowledgment: Acknowledgment) throws -> StudyBundle? {
        try openInstalled(at: location(for: account, acknowledgment: acknowledgment), acknowledgment: acknowledgment)
    }

    private func location(for account: Account, acknowledgment: Acknowledgment) throws -> Location {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let identity = AccountCacheKey(
            deploymentNamespace: deploymentNamespace,
            issuer: account.issuer.absoluteString,
            subject: account.subject
        )
        let key = PublicationArchive.sha256(try encoder.encode(identity))
        let accountDirectory = root.appending(component: key, directoryHint: .isDirectory)
        let studyDirectory = accountDirectory.appending(component: acknowledgment.studyID.uuidString.lowercased(), directoryHint: .isDirectory)
        return Location(
            account: accountDirectory,
            study: studyDirectory,
            revision: studyDirectory.appending(component: String(acknowledgment.revision), directoryHint: .isDirectory)
        )
    }

    private func openInstalled(at location: Location, acknowledgment: Acknowledgment) throws -> StudyBundle? {
        for directory in [root, location.account, location.study, location.revision] {
            guard let type = try Self.fileType(at: directory) else {
                return nil
            }
            guard type == .typeDirectory else {
                throw StoreError.invalidStoredBundle
            }
        }

        let zip = location.revision.appending(component: Self.archiveFilename)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: zip.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let byteCount = attributes[.size] as? Int,
              byteCount <= PublicationArchive.maximumZIPBytes else {
            throw StoreError.invalidStoredBundle
        }
        let archive = try PublicationArchive(bytes: Data(contentsOf: zip), acknowledgment: acknowledgment)
        return try archive.open(in: location.revision, extract: false, acknowledgment: acknowledgment)
    }
}
