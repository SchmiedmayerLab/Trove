// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import NIOCore
import Synchronization
import Vapor


/// Validates and projects one original live record. No production qualification is configured.
final class FHIRLiveEventRouter: Sendable {
    typealias Inspect = @Sendable (ExchangeGraph) -> NativeEventWitness?
    private struct Qualification: Sendable {
        let manifest: NativeEventManifest
        let identity: String
        let inspect: Inspect
    }

    private let qualification: Qualification?
    private let available: Mutex<Int>

    init() {
        qualification = nil
        available = Mutex(0)
    }

    /// Bounds concurrent native work per process; selecting a width does not supply a qualification.
    init(cpuWidth: String?) throws {
        qualification = nil
        available = Mutex(try Self.configuredWidth(cpuWidth, cores: NIOCore.System.coreCount))
    }

    /// Exercises the qualified branch on a synthetic fixture without changing the serving initializer.
    init(testing environment: Environment, manifest bytes: Data, approvedIdentity: String, width: Int = 1, inspect: @escaping Inspect) throws {
        guard environment == .testing, (1...2).contains(width) else { throw FHIRValidationClient.unavailable }
        if let manifest = NativeEventManifest.verified(bytes, approvedIdentity: approvedIdentity) {
            qualification = Qualification(manifest: manifest, identity: approvedIdentity, inspect: inspect)
        } else {
            qualification = nil
        }
        available = Mutex(width)
    }

    static func configuredWidth(_ setting: String?, cores: Int) throws -> Int {
        switch setting {
        case nil, "2": return max(1, min(cores, 2))
        case "1": return 1
        default: throw ServerError.conflict("Invalid native event CPU width")
        }
    }

    func project(
        _ bytes: Data, official: FHIRValidationClient, live: FHIRValidationShadow.Admission
    ) async throws -> ValidatedExchangeEvent {
        try Task.checkCancellation()
        if let qualification, qualification.manifest.referenceValidatorIdentity == official.expectedIdentity,
           bytes.count <= FHIRValidationShadow.maximumBytes,
           let event = try qualifiedEvent(bytes, qualification: qualification) {
            try Task.checkCancellation()
            return event
        }
        try Task.checkCancellation()
        let identity = try await official.validate(bytes)
        try Task.checkCancellation()
        let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: identity, live: qualification == nil ? live : nil)
        try Task.checkCancellation()
        return event
    }

    func tryReserve() -> Bool {
        available.withLock { permits in
            guard permits > 0 else {
                return false
            }
            permits -= 1
            return true
        }
    }

    func releaseReservation() {
        available.withLock { $0 += 1 }
    }

    private func qualifiedEvent(_ bytes: Data, qualification: Qualification) throws -> ValidatedExchangeEvent? {
        guard tryReserve() else {
            try Task.checkCancellation()
            throw FHIRValidationClient.unavailable
        }
        defer { releaseReservation() }
        guard let quantities = try? ValidatedQuantityLexemes.extract(from: bytes),
              (try? FHIRPointProjection.declaresRetraction(bytes)) == false else {
            return nil
        }
        var accepted = false
        let graph = try? ExchangeGraph(validating: bytes, kind: .active) { graph, _ in
            guard !FHIRValidationShadow.containsRecording(graph) else {
                return
            }
            guard let witness = qualification.inspect(graph) else {
                return
            }
            accepted = witness.admissionQualified && witness.complete && witness.outcome == .valid
                && witness.validatorIdentity == qualification.identity && witness.manifest == qualification.manifest
                && witness.inputSHA256 == FHIRValidationClient.digest(bytes)
        }
        try Task.checkCancellation()
        guard let graph, accepted else {
            return nil
        }
        do {
            return try FHIRPointProjection.projectActive(
                graph, quantities: quantities, validatorIdentity: qualification.identity
            )
        } catch {
            throw FHIRValidationClient.invalid
        }
    }
}
