//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
@testable import TroveServer


actor AdoptionEvidenceStorage: BufferedTestObjectStorageProvider {
    private var objects: [String: Data] = [:]
    private var nextUpload: (@Sendable () async throws -> Void)?
    private let corruptUploads: Bool
    private(set) var uploads = 0

    init(corruptUploads: Bool = false) {
        self.corruptUploads = corruptUploads
    }

    func afterNextUpload(_ action: @escaping @Sendable () async throws -> Void) {
        nextUpload = action
    }

    func uploadBuffered(data: Data, key: String, contentType: String) async throws {
        uploads += 1
        objects[key] = corruptUploads ? data + Data("corrupt".utf8) : data
        let action = nextUpload
        nextUpload = nil
        try await action?()
    }

    func downloadBuffered(key: String, maximumBytes: Int = 50 * 1024 * 1024) throws -> Data {
        guard let data = objects[key] else { throw ServerError.notFound("Synthetic evidence not found") }
        return data
    }

    func ensureBucketExists() {}
    func delete(key: String) { objects.removeValue(forKey: key) }
    func shutdown() {}
}
