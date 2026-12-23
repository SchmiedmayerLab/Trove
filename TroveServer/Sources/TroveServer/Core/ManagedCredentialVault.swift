// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization


/// Encrypts credentials and reads exact versions through the selected secret store.
struct ManagedCredentialVault: Sendable {
    typealias Start<Response: Sendable> = @Sendable () throws -> PendingResponse<Response>
    typealias Submit = @Sendable () throws -> Void
    typealias Authorization = @Sendable (@escaping Submit) async throws -> Void
    typealias PrepareWrite = @Sendable (Data, UUID, String?) async throws -> Start<Reference>
    typealias PrepareRead = @Sendable (Reference) async throws -> Start<Data>
    typealias PrepareLocate = @Sendable (UUID) async throws -> Start<Reference>

    struct PendingResponse<Response: Sendable>: Sendable {
        let response: @Sendable () async throws -> Response
        let cancel: @Sendable () -> Void
    }

    private final class RequestHandoff<Response: Sendable>: Sendable {
        private enum Stage {
            case ready, submitted(PendingResponse<Response>), closed
        }

        private let stage = Mutex(Stage.ready)

        func submit(_ start: Start<Response>) throws {
            try stage.withLock {
                try Task.checkCancellation()
                guard case .ready = $0 else { throw Failure.unavailable }
                $0 = .closed
                $0 = .submitted(try start())
            }
        }

        func submittedResponse() throws -> PendingResponse<Response> {
            try stage.withLock {
                try Task.checkCancellation()
                guard case let .submitted(response) = $0 else { throw Failure.unavailable }
                return response
            }
        }

        func cancel() {
            let pending = stage.withLock { stage -> PendingResponse<Response>? in
                defer { stage = .closed }
                guard case let .submitted(response) = stage else {
                    return nil
                }
                return response
            }
            pending?.cancel()
        }
    }

    enum Failure: Error, Equatable {
        case invalidConfiguration
        case invalidCredential
        /// A write may have succeeded. Reconcile it before allowing another write.
        case writeUnconfirmed
        /// The provider refused the request with the named error, so it changed nothing.
        case rejected(String)
        case unavailable
    }

    struct Resource: Sendable {
        let name: String

        init(awsRegion: String, secretName: String) throws {
            guard Self.validAWSSegment(awsRegion), Self.validAWSSegment(secretName) else { throw Failure.invalidConfiguration }
            self.name = "aws-secrets-manager/\(awsRegion)/\(secretName)"
        }

        init(projectNumber: UInt64, secretID: String) throws {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
            guard projectNumber > 0, (1...255).contains(secretID.utf8.count),
                  secretID.unicodeScalars.allSatisfy(allowed.contains) else {
                throw Failure.invalidConfiguration
            }
            self.name = "projects/\(projectNumber)/secrets/\(secretID)"
        }

        static func validAWSSegment(_ value: String) -> Bool {
            (1...96).contains(value.utf8.count)
                && value.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }

    struct Reference: Codable, Sendable, Equatable {
        let resource: String
        let version: String
        let secretARN: String?

        init(resource: String, version: String, secretARN: String? = nil) {
            self.resource = resource
            self.version = version
            self.secretARN = secretARN
        }

        static func isValidVersion(_ version: String) -> Bool {
            let bytes = version.utf8
            return (1...64).contains(bytes.count) && bytes.allSatisfy {
                switch $0 {
                case 45, 48...57, 65...90, 95, 97...122: true
                default: false
                }
            }
        }

        static func sameARN(_ lhs: String?, _ rhs: String?) -> Bool {
            guard let lhs, let rhs else {
                return lhs == nil && rhs == nil
            }
            return lhs.utf8.elementsEqual(rhs.utf8)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.version.utf8.elementsEqual(rhs.version.utf8)
                && lhs.resource.utf8.elementsEqual(rhs.resource.utf8)
                && sameARN(lhs.secretARN, rhs.secretARN)
        }
    }

    let resource: Resource
    private let encryption: CredentialEncryption
    private let prepareWrite: PrepareWrite
    private let prepareRead: PrepareRead
    private let prepareLocate: PrepareLocate?

    init(
        resource: Resource,
        encryption: CredentialEncryption,
        prepareWrite: @escaping PrepareWrite,
        prepareRead: @escaping PrepareRead,
        prepareLocate: PrepareLocate? = nil
    ) {
        self.resource = resource
        self.encryption = encryption
        self.prepareWrite = prepareWrite
        self.prepareRead = prepareRead
        self.prepareLocate = prepareLocate
    }

    static func dispatch<Response: Sendable>(
        _ start: @escaping Start<Response>, authorize: Authorization
    ) async throws -> Response {
        let handoff = RequestHandoff<Response>()
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await authorize {
                    try handoff.submit(start)
                }
                // The authorization transaction ends before the response is awaited.
                let pending = try handoff.submittedResponse()
                return try await pending.response()
            } catch {
                handoff.cancel()
                throw error
            }
        } onCancel: {
            handoff.cancel()
        }
    }

    func tagRequest(credential: Data, binding: Data) throws -> CredentialEncryption.RequestTag {
        try encryption.tagRequest(credential: credential, binding: binding)
    }

    func matchesRequest(_ tag: CredentialEncryption.RequestTag, credential: Data, binding: Data) throws -> Bool {
        try encryption.matchesRequest(tag, credential: credential, binding: binding)
    }

    func prepareAdd(
        _ credential: Data, attemptID: UUID, ownedSecretARN: String? = nil, authenticatedData: (String) throws -> Data
    ) async throws -> Start<Reference> {
        let bytes: Data
        do {
            let envelope = try encryption.seal(credential, authenticatedData: authenticatedData)
            bytes = try JSONEncoder().encode(envelope)
        } catch {
            throw Failure.unavailable
        }
        let start = try await prepareWrite(bytes, attemptID, ownedSecretARN)
        return {
            let pending = try start()
            return PendingResponse(response: {
                let reference = try await pending.response()
                guard reference.resource.utf8.elementsEqual(resource.name.utf8), Reference.isValidVersion(reference.version) else {
                    throw Failure.writeUnconfirmed
                }
                return reference
            }, cancel: pending.cancel)
        }
    }

    /// Finds the version that a first write with this attempt identifier created, for a provider that stores the
    /// attempt identifier with the version. Nil when the provider cannot look a version up this way.
    func locateFirstWrite(_ attemptID: UUID, authorize: Authorization) async throws -> Reference? {
        guard let prepareLocate else {
            return nil
        }
        let reference = try await Self.dispatch(try await prepareLocate(attemptID), authorize: authorize)
        guard reference.resource.utf8.elementsEqual(resource.name.utf8),
              reference.version.utf8.elementsEqual(attemptID.uuidString.lowercased().utf8) else { throw Failure.unavailable }
        return reference
    }

    /// Reads only the authorized version. Providers must reject aliases and implicit rotation.
    func access(
        _ reference: Reference,
        authenticatedData: (String) throws -> Data,
        validate: (Data) throws -> Void = { _ in },
        authorize: Authorization
    ) async throws -> Data {
        guard reference.resource.utf8.elementsEqual(resource.name.utf8), Reference.isValidVersion(reference.version) else {
            throw Failure.unavailable
        }
        do {
            let start = try await prepareRead(reference)
            let bytes = try await Self.dispatch(start, authorize: authorize)
            try Task.checkCancellation()
            let envelope = try JSONDecoder().decode(CredentialEncryption.Envelope.self, from: bytes)
            let credential = try encryption.open(envelope, authenticatedData: authenticatedData)
            try validate(credential)
            try Task.checkCancellation()
            return credential
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }
}
