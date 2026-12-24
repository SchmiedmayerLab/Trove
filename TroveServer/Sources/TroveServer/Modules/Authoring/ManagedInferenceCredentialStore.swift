// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization


/// Stores sealed inference credentials in an operator-provisioned Secret Manager resource.
struct ManagedInferenceCredentialStore: Sendable {
    typealias Send = @Sendable () async throws -> Data
    typealias Start = @Sendable () throws -> PendingResponse
    typealias PrepareTransport = @Sendable (Method, URL, Data?) async throws -> PreparedRequest

    enum PreparedRequest: Sendable {
        case read(Start)
        case write(Start)
    }

    struct PendingResponse: Sendable {
        let response: Send
        let cancel: @Sendable () -> Void
    }

    enum Failure: Error, Equatable {
        case invalidConfiguration
        case invalidCredential
        /// A write may have succeeded. Reconcile it before allowing another write.
        case writeUnconfirmed
        case unavailable
    }

    enum Method: Sendable { case get, post }

    struct Resource: Sendable {
        fileprivate let managed: ManagedCredentialVault.Resource
        var name: String { managed.name }

        init(projectNumber: UInt64, secretID: String) throws {
            do {
                managed = try .init(projectNumber: projectNumber, secretID: secretID)
            } catch {
                throw Failure.invalidConfiguration
            }
        }
    }

    struct Reference: Decodable, Sendable, Equatable {
        private enum CodingKeys: String, CodingKey {
            case resource = "secret_resource"
            case version = "secret_version"
            case arn = "aws_secret_arn"
            case awsVersion = "aws_secret_version"
        }

        let resource: String
        let version: Int64?
        let awsReceipt: AWSTeamCredentialVault.Receipt?

        init(resource: String, version: Int64) {
            self.resource = resource
            self.version = version
            self.awsReceipt = nil
        }

        init(resource: String, receipt: AWSTeamCredentialVault.Receipt) {
            self.resource = resource
            self.version = nil
            self.awsReceipt = receipt
        }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let resource = try fields.decode(String.self, forKey: .resource)
            let version = try fields.decodeIfPresent(Int64.self, forKey: .version)
            let arn = try fields.decodeIfPresent(String.self, forKey: .arn)
            let awsVersion = try fields.decodeIfPresent(String.self, forKey: .awsVersion)
            if let version, version > 0, arn == nil, awsVersion == nil, resource.hasPrefix("projects/") {
                self.init(resource: resource, version: version)
            } else if let arn, let awsVersion, version == nil, resource.hasPrefix("aws-secrets-manager/") {
                self.init(resource: resource, receipt: .init(arn: arn, version: awsVersion))
            } else {
                throw Failure.unavailable
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.version == rhs.version && lhs.awsReceipt == rhs.awsReceipt && lhs.resource.utf8.elementsEqual(rhs.resource.utf8)
        }

        func isValid(for reservation: InferenceCredentialWrites.Reservation) -> Bool {
            guard resource.utf8.elementsEqual(reservation.resource.utf8) else {
                return false
            }
            if let awsReceipt {
                return awsReceipt.version.utf8.elementsEqual(reservation.context.credentialRevision.uuidString.lowercased().utf8)
                    && (reservation.ownedARN == nil || ManagedCredentialVault.Reference.sameARN(awsReceipt.arn, reservation.ownedARN))
            }
            return version.map { $0 > 0 } == true && reservation.ownedARN == nil
        }
    }

    struct ConfirmedWrite: Sendable {
        let reservation: InferenceCredentialWrites.Reservation
        let reference: Reference
        let lastFour: String?
    }

    struct Context: Sendable {
        let groupID: UUID
        let connectionID: UUID
        let credentialRevision: UUID
        let selectionID: UUID?

        init(groupID: UUID, connectionID: UUID, credentialRevision: UUID, selectionID: UUID? = nil) {
            self.groupID = groupID
            self.connectionID = connectionID
            self.credentialRevision = credentialRevision
            self.selectionID = selectionID
        }

        func authenticatedData(keyID: String) throws -> Data {
            try JSONEncoder().encode([
                "trove-inference-credential-v1", groupID.uuidString.lowercased(),
                connectionID.uuidString.lowercased(), credentialRevision.uuidString.lowercased(), keyID
            ])
        }
    }

    private enum Backend: Sendable {
        case google(ManagedCredentialVault)
        case aws(AWSTeamCredentialVault)
    }

    private let resource: String
    private let backend: Backend

    init(resource: Resource, encryption: CredentialEncryption, prepareTransport: @escaping PrepareTransport) {
        self.resource = resource.name
        self.backend = .google(.init(
            resource: resource.managed, encryption: encryption, prepareTransport: Self.vaultTransport(from: prepareTransport)
        ))
    }

    init(aws: AWSTeamCredentialVault) {
        self.resource = aws.resource
        self.backend = .aws(aws)
    }

    static func vaultTransport(from transport: @escaping PrepareTransport) -> ManagedCredentialVault.PrepareTransport {
        { method, url, body in
            let request = try await transport(method == .get ? .get : .post, url, body)
            let start: Start
            switch (method, request) {
            case (.get, .read(let submit)), (.post, .write(let submit)):
                start = submit
            default:
                throw Failure.unavailable
            }
            return {
                let pending = try start()
                return .init(response: pending.response, cancel: pending.cancel)
            }
        }
    }

    static func isValidCredential(_ bytes: Data) -> Bool {
        (1...4096).contains(bytes.count) && bytes.allSatisfy { (33...126).contains($0) }
    }
}


extension ManagedInferenceCredentialStore {
    private struct WriteAuthority: Sendable {
        let writes: InferenceCredentialWrites
        let routeID: String
        let prepare: @Sendable () async throws -> InferenceCredentialWrites.Authorization
    }

    private static func lastFour(_ credential: Data) -> String? {
        credential.count >= 8 ? String(decoding: credential.suffix(4), as: UTF8.self) : nil
    }

    /// Reserves and adds one remote version. Activation must commit separately.
    func reserveAndAdd(
        _ credential: Data,
        context: Context,
        registeredRouteID: String,
        writes: InferenceCredentialWrites,
        prepareAuthorization: @escaping @Sendable () async throws -> InferenceCredentialWrites.Authorization
    ) async throws -> ConfirmedWrite {
        guard Self.isValidCredential(credential) else { throw Failure.invalidCredential }
        let authority = WriteAuthority(writes: writes, routeID: registeredRouteID, prepare: prepareAuthorization)
        let start: ManagedCredentialVault.Start<Reference>
        let aws: AWSTeamCredentialVault?
        let preparedARN: String?
        switch backend {
        case .google(let vault):
            start = try await prepareGoogleAdd(credential, context: context, vault: vault)
            aws = nil
            preparedARN = nil
        case .aws(let vault):
            let plan = try await writes.withAWSPlan(
                context, routeID: registeredRouteID, aws: vault, authorize: prepareAuthorization()
            ) { plan, _ in plan }
            switch plan {
            case .recover(let receipt):
                return try await recover(receipt, credential: credential, context: context, vault: vault, authority: authority)
            case .add(let arn):
                preparedARN = arn
                start = try await prepareAWSAdd(credential, context: context, ownedARN: arn, vault: vault)
            }
            aws = vault
        }
        try Task.checkCancellation()
        let initial = try await prepareAuthorization()
        let reservation = InferenceCredentialWrites.Reservation(context: context, resource: resource, ownedARN: preparedARN)
        try await writes.reserve(reservation, registeredRouteID: registeredRouteID, aws: aws, authorize: initial)
        return try await dispatch(start, credential: credential, reservation: reservation, authority: authority)
    }

    private func dispatch(
        _ start: @escaping ManagedCredentialVault.Start<Reference>,
        credential: Data,
        reservation: InferenceCredentialWrites.Reservation,
        authority: WriteAuthority
    ) async throws -> ConfirmedWrite {
        let writes = authority.writes
        let enteredStart = Mutex(false)
        do {
            let current = try await authority.prepare()
            let reference = try await ManagedCredentialVault.dispatch({
                // Even a thrown start may have handed the request to the transport.
                enteredStart.withLock { $0 = true }
                return try start()
            }) { submit in
                try await writes.authorizeDispatch(reservation, registeredRouteID: authority.routeID, authorize: current, submit: submit)
            }
            let confirmed = ConfirmedWrite(reservation: reservation, reference: reference, lastFour: Self.lastFour(credential))
            try await writes.recordConfirmation(confirmed)
            return confirmed
        } catch {
            if enteredStart.withLock({ $0 }) {
                try await writes.recordUnconfirmed(.uncertain, for: reservation)
                throw Failure.writeUnconfirmed
            }
            try await writes.recordUnconfirmed(.notSent, for: reservation)
            try Task.checkCancellation()
            throw error
        }
    }

    private func recover(
        _ receipt: AWSTeamCredentialVault.Receipt, credential: Data, context: Context, vault: AWSTeamCredentialVault, authority: WriteAuthority
    ) async throws -> ConfirmedWrite {
        let recovered = try await vault.access(receipt, context: context) { submit in
            try await authority.writes.withAWSPlan(context, routeID: authority.routeID, aws: vault, authorize: authority.prepare()) { plan, _ in
                guard case .recover(receipt) = plan else { throw Failure.unavailable }
                try submit()
            }
        }
        guard recovered == credential else { throw Failure.unavailable }
        let confirmed = ConfirmedWrite(
            reservation: .init(context: context, resource: resource, ownedARN: receipt.arn),
            reference: .init(resource: resource, receipt: receipt),
            lastFour: Self.lastFour(recovered)
        )
        try await authority.writes.withAWSPlan(context, routeID: authority.routeID, aws: vault, authorize: authority.prepare()) { plan, sql in
            guard case .recover(receipt) = plan else { throw Failure.unavailable }
            try await InferenceCredentialWrites.recordConfirmation(confirmed, recovering: true, on: sql)
        }
        return confirmed
    }

    private func prepareAWSAdd(
        _ credential: Data, context: Context, ownedARN: String?, vault: AWSTeamCredentialVault
    ) async throws -> ManagedCredentialVault.Start<Reference> {
        let start = try await vault.prepareAdd(credential, context: context, ownedARN: ownedARN)
        return {
            let pending = try start()
            return .init(response: {
                try await Reference(resource: resource, receipt: pending.response())
            }, cancel: pending.cancel)
        }
    }

    private func prepareGoogleAdd(
        _ credential: Data, context: Context, vault: ManagedCredentialVault
    ) async throws -> ManagedCredentialVault.Start<Reference> {
        let start: ManagedCredentialVault.Start<ManagedCredentialVault.Reference>
        do {
            start = try await vault.prepareAdd(
                credential, attemptID: context.credentialRevision, authenticatedData: context.authenticatedData(keyID:)
            )
        } catch is ManagedCredentialVault.Failure {
            throw Failure.unavailable
        }
        return {
            let pending = try start()
            return .init(response: {
                let reference = try await pending.response()
                guard let version = Int64(reference.version) else { throw Failure.writeUnconfirmed }
                return Reference(resource: reference.resource, version: version)
            }, cancel: pending.cancel)
        }
    }

    /// Reads only the authorized version. Secret Manager aliases and implicit rotation are excluded.
    func access(
        _ reference: Reference, context: Context, authorize: @escaping HostedAuthoringDispatchGate.Authorization
    ) async throws -> Data {
        guard reference.resource.utf8.elementsEqual(resource.utf8) else { throw Failure.unavailable }
        let authorizeVault: ManagedCredentialVault.Authorization = { submit in
            try await authorize { try submit() }
        }
        do {
            switch backend {
            case .aws(let aws):
                guard let receipt = reference.awsReceipt else { throw Failure.unavailable }
                return try await aws.access(receipt, context: context, authorize: authorizeVault)
            case .google(let vault):
                guard let version = reference.version, version > 0 else { throw Failure.unavailable }
                return try await vault.access(
                    .init(resource: resource, version: String(version)),
                    authenticatedData: context.authenticatedData(keyID:),
                    validate: { credential in
                        guard Self.isValidCredential(credential) else { throw Failure.unavailable }
                    },
                    authorize: authorizeVault
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }
}
