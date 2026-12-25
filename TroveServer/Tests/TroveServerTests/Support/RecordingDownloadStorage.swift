//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer


/// Small deterministic storage double; large streaming behavior requires separate evidence.
actor RecordingDownloadStorage: BufferedTestObjectStorageProvider {
    private let storage: any ObjectStorageProvider
    private var action: (@Sendable () async throws -> Void)?
    private var uploadAction: (@Sendable () async throws -> Void)?
    private(set) var readKeys: [String] = []
    var reads: Int { readKeys.count }
    var hasPendingUploadAction: Bool { uploadAction != nil }

    init(storage: any ObjectStorageProvider = InMemoryObjectStorageProvider()) {
        self.storage = storage
    }

    func reset(afterRead action: (@Sendable () async throws -> Void)? = nil) {
        readKeys.removeAll()
        self.action = action
    }

    func beforeNextUpload(_ action: @escaping @Sendable () async throws -> Void) {
        uploadAction = action
    }

    func uploadBuffered(data: Data, key: String, contentType: String) async throws {
        let action = uploadAction
        uploadAction = nil
        try await action?()
        try await storage.upload(data: data, key: key, contentType: contentType)
    }

    func downloadBuffered(key: String, maximumBytes: Int) async throws -> Data {
        readKeys.append(key)
        let bytes = try await storage.download(key: key, maximumBytes: maximumBytes)
        let action = self.action
        self.action = nil
        try await action?()
        return bytes
    }

    func delete(key: String) async throws { try await storage.delete(key: key) }
    func ensureBucketExists() {}
    func shutdown() {}
}
