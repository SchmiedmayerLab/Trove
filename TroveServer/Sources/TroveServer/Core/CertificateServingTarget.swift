// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation


/// One independently registered serving Secret and cluster generation.
struct CertificateServingBinding: Equatable, Sendable {
    let site: CertificatePublicationSite
    let generation: String
    let clusterUID: String
    let servingSecretUID: String
    let namespace: String
    let secretName: String
}


struct CertificateServingRegistration: Equatable, Sendable {
    enum Bootstrap: String, Sendable {
        case empty
        case ready
    }

    let binding: CertificateServingBinding
    let bootstrap: Bootstrap

    var authority: CertificateServingAuthority {
        .registered(uid: binding.servingSecretUID, permitsEmpty: bootstrap == .empty)
    }

    static func validIdentifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            $0 == 45 || $0 == 46 || $0 == 95 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }
}


struct CertificateServingAuthority: Equatable, Sendable {
    let uid: String
    let permitsEmpty: Bool

    static func registered(uid: String, permitsEmpty: Bool = false) -> Self {
        .init(uid: uid, permitsEmpty: permitsEmpty)
    }

    func matches(_ snapshot: ServingCertificateSnapshot) -> Bool {
        !uid.isEmpty && snapshot.uid == uid && (!snapshot.isEmpty || permitsEmpty)
    }
}


/// Explicit maintenance can retire an abandoned candidate of the still-current predecessor only after its
/// writers have been independently and durably fenced, including in-flight AWS writes. The fence must
/// prevent resumption/restaging of this candidate, reconcile any accepted or uncertain promotion, and survive
/// an interrupted cleanup. A time limit or an unverified caller declaration is insufficient.
protocol CertificateCandidateRetirementAuthority: Sendable {
    func fenceAbandoned(_ candidate: CertificateCandidate, for binding: CertificateServingBinding) async throws
}


struct ServingCertificateSnapshot: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case empty
        case certificate(version: String, pair: PublishedCertificate)
    }

    let binding: CertificateServingBinding
    let uid: String
    let resourceVersion: String
    let content: Content

    var isEmpty: Bool { content == .empty }

    var version: String? {
        if case let .certificate(version, _) = content {
            return version
        }
        return nil
    }

    var pair: PublishedCertificate? {
        if case let .certificate(_, pair) = content {
            return pair
        }
        return nil
    }

    init(binding: CertificateServingBinding, uid: String, resourceVersion: String, content: Content) {
        self.binding = binding
        self.uid = uid
        self.resourceVersion = resourceVersion
        self.content = content
    }

    init(binding: CertificateServingBinding, uid: String, resourceVersion: String, version: String, pair: PublishedCertificate) {
        self.init(binding: binding, uid: uid, resourceVersion: resourceVersion, content: .certificate(version: version, pair: pair))
    }

    func matches(_ confirmed: CertificatePublisher.Confirmed) -> Bool {
        binding == confirmed.binding && content == .certificate(version: confirmed.version, pair: confirmed.pair)
    }
}


/// Every operation authenticates the independently registered generation, cluster and Secret UID.
/// Provisioning must fence old writers and in-flight AWS writes before changing the registration.
/// The publisher never creates or replaces a missing Secret. Even an authorized empty target has
/// a registered UID and resource version. Every installation uses both as atomic preconditions.
protocol CertificateServingTarget: Sendable {
    func verifyActive(_ binding: CertificateServingBinding) async throws -> CertificateServingAuthority
    func snapshot(for binding: CertificateServingBinding) async throws -> ServingCertificateSnapshot
    func install(
        _ confirmed: CertificatePublisher.Confirmed, replacing snapshot: ServingCertificateSnapshot, for binding: CertificateServingBinding
    ) async throws
}
