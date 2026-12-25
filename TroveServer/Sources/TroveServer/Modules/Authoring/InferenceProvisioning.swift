// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Fluent
import FluentPostgresDriver
import Foundation
import SQLKit


/// Applies the deployment's inference routes with the schema owner's login, as the database operator does before the
/// server starts.
///
/// Each run registers the routes of the configuration file and, for a route with a platform credential vault, keeps
/// one platform credential per route generation. The credential is registered, written and activated through the same
/// service calls as a platform administrator's, audited with the actor `urn:trove:system inference-provisioning`. Its
/// identifier derives from the route and its generation, so a later run finds it: once the credential has an active or
/// retired version or is revoked, the run leaves it unchanged and does not read a key again. A first write whose outcome
/// is unknown is recovered by locating the version that its attempt created, where the vault can.
///
/// The first credential of a route holds the key of the deployment's credential source. A later generation holds the
/// key of the previous generation's active credential, so a key that an administrator rotated carries over; when an
/// administrator revoked that credential, the generation gets none. The run then assigns the credential to each route
/// team that exists, except a team whose assignment of a credential of any generation of the route was revoked; selects
/// the route as the platform default when no default was ever selected or when this provisioning selected an earlier
/// generation of it; and grants that default to each route team without an eligibility record and whose eligibility for
/// a default of the route was never revoked. Changes of an administrator are never undone.
///
/// The daily token allowances of hosted authoring and connection checks, which only the operator sets, are written
/// first; a run sets each configured allowance to its configured limits.
struct InferenceProvisioning: Sendable {
    typealias ReadCredential = @Sendable () async throws -> Data

    /// One daily token allowance of an upstream provider, as `INFERENCE_ALLOWANCE_LIMITS` lists it.
    struct Allowance: Equatable, Sendable, InferenceJSON.Fields {
        enum CodingKeys: String, CodingKey, CaseIterable {
            case id, dailyInput, dailyOutput
        }

        let id: String
        let dailyInput: Int64
        let dailyOutput: Int64

        /// Reads the JSON array of `INFERENCE_ALLOWANCE_LIMITS`. An unset or empty value lists none.
        static func configured(environment: [String: String]) throws -> [Self] {
            guard let value = environment["INFERENCE_ALLOWANCE_LIMITS"], !value.isEmpty else {
                return []
            }
            let limits = (1...Int64(Int32.max))
            guard let allowances = try? InferenceJSON.decode([InferenceJSON.Object<Self>].self, from: Data(value.utf8)).map(\.value),
                  allowances.allSatisfy({ allowance in
                      (1...120).contains(allowance.id.utf8.count)
                          && allowance.id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
                          && limits.contains(allowance.dailyInput) && limits.contains(allowance.dailyOutput)
                  }),
                  Set(allowances.map(\.id)).count == allowances.count else {
                throw Failure.allowance
            }
            return allowances
        }
    }

    struct RouteRegistration: Sendable {
        let id: String
        let generation: Int64
        let revision: String
        let evidenceSHA256: String
        let upstreamAllowanceID: String

        init(_ route: InferenceServingConfiguration.Route) throws {
            id = route.id
            generation = route.generation
            revision = route.revision
            evidenceSHA256 = try route.evidenceSHA256()
            upstreamAllowanceID = route.upstreamAllowanceID
        }
    }

    enum Registration: Equatable, Sendable {
        case registered, advanced, unchanged
    }

    enum Credential: Equatable, Sendable {
        /// The provider key from the source was written and activated in this run.
        case imported
        /// A first write that was interrupted before this run, such as one whose response was lost, was activated in this run.
        case recovered
        /// The key of the previous generation's active credential was written and activated in this run.
        case carried
        /// The credential had an active or retired version before this run, or another run activated one meanwhile.
        case kept
        /// An administrator revoked the credential, or one that its key was carried from.
        case revoked
        /// An administrator revoked the previous generation's credential, so this generation gets none.
        case previousRevoked
        /// A provider write is unconfirmed and could not be recovered. A platform administrator settles it.
        case unconfirmed
        /// The secret store refused the write with this error; nothing was written, and the next run writes again.
        case refused(String)
        /// The deployment names no credential source.
        case noSource
    }

    struct Report: Equatable, Sendable {
        var registrations: [Registration] = []
        var credentials: [Credential] = []
        var assignments = 0
        var defaultSelected = false
        var eligibilityGrants = 0
        /// Route teams that no team has the identifier of.
        var missingTeams: Set<UUID> = []
    }

    enum Failure: Error, CustomStringConvertible {
        case registration(String)
        case allowance

        var description: String {
            switch self {
            case let .registration(reason): "Inference route registration: \(reason)"
            case .allowance:
                "Invalid INFERENCE_ALLOWANCE_LIMITS: expected a JSON array of objects with a distinct id of lowercase letters, "
                    + "digits, hyphens and underscores and a dailyInput and dailyOutput from 1 to 2147483647"
            }
        }
    }

    /// Credential identifiers are name-based UUIDs of `route-id:generation` in this namespace.
    static let credentialNamespace = UUID(uuidString: "6f0b1c55-8a67-4c50-9a5e-2f1c7e0b3d42")! // swiftlint:disable:this force_unwrapping
    static let credentialLabel = "Deployment provider key"

    let allowances: [Allowance]
    let routes: [RouteRegistration]
    let service: InferenceConnectionService
    let readCredential: ReadCredential?
    let access: PlatformAdministrationAccess

    static func credentialID(routeID: String, generation: Int64) -> UUID {
        .nameBased(namespace: credentialNamespace, name: "\(routeID):\(generation)")
    }

    static func assignmentID(credentialID: UUID, groupID: UUID) -> UUID {
        .nameBased(namespace: credentialID, name: groupID.uuidString.lowercased())
    }

    func run() async throws -> Report {
        var report = Report()
        try await writeAllowances()
        for route in routes {
            report.registrations.append(try await register(route))
        }
        // Only routes whose credentials this run keeps can become the platform default; the first one does.
        var selectable: [(RouteRegistration, InferenceConnectionService.Route)] = []
        for route in routes {
            guard let configured = service.configuredRoute(route.id), configured.platformCredentialVault != nil else {
                continue
            }
            let credential = try await provisionCredential(route, configured: configured, report: &report)
            report.credentials.append(credential)
            if [.imported, .recovered, .carried, .kept].contains(credential) {
                selectable.append((route, configured))
            }
        }
        if let (route, configured) = selectable.first {
            try await selectDefault(route, configured: configured, report: &report)
        }
        return report
    }
}


extension InferenceProvisioning {
    private func writeAllowances() async throws {
        guard !allowances.isEmpty else {
            return
        }
        try await service.database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
            for allowance in allowances {
                try await sql.raw("""
                    INSERT INTO hosted_authoring_allowance_limits (id, daily_input, daily_output)
                    VALUES (\(bind: allowance.id), \(bind: allowance.dailyInput), \(bind: allowance.dailyOutput))
                    ON CONFLICT (id) DO UPDATE SET daily_input = excluded.daily_input, daily_output = excluded.daily_output
                    """)
                    .run()
            }
        }
    }
}


extension InferenceProvisioning {
    private struct RegistrationRow: Decodable {
        enum CodingKeys: String, CodingKey {
            case generation
            case revision = "route_revision"
            case evidenceSHA256 = "evidence_sha256"
            case upstreamAllowanceID = "upstream_allowance_id"
            case retired
        }

        let generation: Int64
        let revision: String
        let evidenceSHA256: String
        let upstreamAllowanceID: String
        let retired: Bool
    }

    private static func register(_ route: RouteRegistration, over current: RegistrationRow?, on sql: any SQLDatabase) async throws -> Registration {
        guard let current else {
            guard route.generation == 1 else {
                throw Failure.registration("route \(route.id) is not registered; its first generation is 1")
            }
            try await sql.raw("""
                INSERT INTO inference_route_registrations (id, route_id, generation, route_revision, evidence_sha256, upstream_allowance_id)
                VALUES (\(bind: UUID()), \(bind: route.id), 1, \(bind: route.revision),
                    \(bind: route.evidenceSHA256), \(bind: route.upstreamAllowanceID))
                """)
                .run()
            return .registered
        }
        guard !current.retired else { throw Failure.registration("route \(route.id) is retired") }
        guard current.upstreamAllowanceID.utf8.elementsEqual(route.upstreamAllowanceID.utf8) else {
            throw Failure.registration("route \(route.id) keeps its upstream allowance identifier")
        }
        if current.generation == route.generation {
            guard current.revision.utf8.elementsEqual(route.revision.utf8),
                  current.evidenceSHA256.utf8.elementsEqual(route.evidenceSHA256.utf8) else {
                throw Failure.registration("route \(route.id) changed without a new generation")
            }
            return .unchanged
        }
        guard current.generation + 1 == route.generation else {
            throw Failure.registration("route \(route.id) is at generation \(current.generation); the next one is \(current.generation + 1)")
        }
        try await sql.raw("""
            UPDATE inference_route_registrations
            SET generation = \(bind: route.generation), route_revision = \(bind: route.revision),
                evidence_sha256 = \(bind: route.evidenceSHA256)
            WHERE route_id = \(bind: route.id) AND generation = \(bind: current.generation)
            """)
            .run()
        return .advanced
    }

    /// Inserts generation 1 or advances the registration by one generation; the allowance never changes.
    private func register(_ route: RouteRegistration) async throws -> Registration {
        try await service.database.transaction { transaction in
            guard let sql = transaction as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
            try await TeamRows.useReadCommitted(on: transaction)
            if transaction is any PostgresDatabase {
                // The exclusive counterpart of InferenceRouteRegistration.lock.
                try await sql.raw("""
                    SELECT pg_catalog.pg_advisory_xact_lock(
                        pg_catalog.hashtext('trove-inference-route-registration'), pg_catalog.hashtext(\(bind: route.id)::text COLLATE "C")
                    )
                    """)
                    .run()
            } else {
                try await IntegrationCredentialRepository.lockSQLiteCredentialWriter(on: sql)
            }
            let current = try await sql.raw("""
                SELECT generation, route_revision, evidence_sha256, upstream_allowance_id, retired
                FROM inference_route_registrations WHERE route_id = \(bind: route.id)
                """)
                .first(decoding: RegistrationRow.self)
            return try await Self.register(route, over: current, on: sql)
        }
    }
}


extension InferenceProvisioning {
    private struct VersionRow: Decodable {
        let id: UUID
        let state: String
    }

    private static func teamExists(_ groupID: UUID, on sql: any SQLDatabase) async throws -> Bool {
        let row = try await sql.raw("SELECT id FROM groups WHERE id = \(bind: groupID)").first()
        return row != nil
    }

    private func reviewed(_ route: RouteRegistration) -> InferenceConnectionService.ReviewedCredentialRoute {
        .init(id: route.id, generation: route.generation, evidenceSHA256: route.evidenceSHA256)
    }

    private func provisionCredential(
        _ route: RouteRegistration, configured: InferenceConnectionService.Route, report: inout Report
    ) async throws -> Credential {
        guard let sql = service.database as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
        let reviewed = reviewed(route)
        let credentialID = Self.credentialID(routeID: route.id, generation: route.generation)
        let registered = try await sql.raw("""
            SELECT revocation_audit_id IS NOT NULL AS revoked FROM integration_credentials WHERE id = \(bind: credentialID)
            """)
            .first(decodingColumn: "revoked", as: Bool.self)
        if registered == true {
            return .revoked
        }
        let versions = try await sql.raw("""
            SELECT id, state FROM integration_credential_versions WHERE credential_id = \(bind: credentialID)
            """)
            .all(decoding: VersionRow.self)
        let outcome: Credential
        if versions.contains(where: { ["active", "retired"].contains($0.state) }) {
            outcome = .kept
        } else if let pending = versions.first(where: { ["dispatching", "uncertain"].contains($0.state) }) {
            let request = InferenceConnectionService.PlatformCredentialRotationRequest(
                route: reviewed, credentialID: credentialID, versionID: pending.id, expectedVersionID: nil
            )
            guard try await service.recoverPlatformCredentialFirstWrite(request, access: access) else {
                return .unconfirmed
            }
            outcome = .recovered
        } else if let confirmed = versions.first(where: { $0.state == "confirmed" }) {
            let request = InferenceConnectionService.PlatformCredentialRotationRequest(
                route: reviewed, credentialID: credentialID, versionID: confirmed.id, expectedVersionID: nil
            )
            try await service.activateConfirmedPlatformCredential(request, access: access)
            outcome = .recovered
        } else {
            let written = try await writeFirstVersion(route, credentialID: credentialID, registered: registered != nil, configured: configured)
            guard [.imported, .carried, .kept].contains(written) else {
                return written
            }
            outcome = written
        }
        try await assign(credentialID, route: reviewed, teams: configured.platformTeams, report: &report)
        return outcome
    }

    /// Assigns the credential to each route team that exists and never had an assignment of it.
    private func assign(
        _ credentialID: UUID,
        route: InferenceConnectionService.ReviewedCredentialRoute,
        teams: Set<UUID>,
        report: inout Report
    ) async throws {
        guard let sql = service.database as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
        for groupID in teams.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard try await Self.teamExists(groupID, on: sql) else {
                report.missingTeams.insert(groupID)
                continue
            }
            let assigned = try await sql.raw("""
                SELECT id FROM integration_credential_assignments
                WHERE credential_id = \(bind: credentialID) AND group_id = \(bind: groupID)
                """)
                .first()
            guard assigned == nil, try await !assignmentWasRevoked(groupID, routeID: route.id, on: sql) else {
                continue
            }
            let assignment = IntegrationCredentialRepository.Assignment(
                id: Self.assignmentID(credentialID: credentialID, groupID: groupID), credentialID: credentialID, groupID: groupID
            )
            try await service.changePlatformCredential(.assign(assignment), route: route, access: access)
            report.assignments += 1
        }
    }
}


extension InferenceProvisioning {
    private struct DefaultRow: Decodable {
        enum CodingKeys: String, CodingKey {
            case revision
            case routeID = "route_id"
            case routeGeneration = "route_generation"
            case actorSubject = "actor_subject"
            case actorIssuer = "actor_issuer"
        }

        let revision: UUID
        let routeID: String?
        let routeGeneration: Int64?
        let actorSubject: String?
        let actorIssuer: String?
    }

    private func currentDefault(on sql: any SQLDatabase) async throws -> DefaultRow {
        guard let row = try await sql.raw("""
            SELECT settings.revision, settings.route_id, settings.route_generation, audit.actor_issuer, audit.actor_subject
            FROM inference_platform_default AS settings
            LEFT JOIN audit_events AS audit ON audit.id = settings.audit_id
            WHERE settings.singleton = 1
            """)
            .first(decoding: DefaultRow.self) else { throw InferenceConnectionService.Failure.unavailable }
        return row
    }

    private func selectedByProvisioning(_ row: DefaultRow) throws -> Bool {
        let actor = try access.currentActor().actor
        return row.actorIssuer?.utf8.elementsEqual(actor.issuer.utf8) == true
            && row.actorSubject?.utf8.elementsEqual(actor.subject.utf8) == true
    }

    /// Selects the route and grants its teams the default, each only while the credential is unrevoked.
    private func selectDefault(
        _ route: RouteRegistration, configured: InferenceConnectionService.Route, report: inout Report
    ) async throws {
        guard let sql = service.database as? any SQLDatabase else { throw InferenceConnectionService.Failure.unavailable }
        let credentialID = Self.credentialID(routeID: route.id, generation: route.generation)
        var current = try await currentDefault(on: sql)
        let follows = try current.routeID?.utf8.elementsEqual(route.id.utf8) == true
            && (current.routeGeneration ?? route.generation) < route.generation && selectedByProvisioning(current)
        if current.routeID == nil || follows {
            _ = try await service.setPlatformDefault(.init(
                expectedRevision: current.revision,
                routeID: route.id,
                generation: route.generation,
                evidenceSHA256: route.evidenceSHA256,
                credentialID: credentialID
            ), access: access)
            report.defaultSelected = true
            current = try await currentDefault(on: sql)
        }
        guard current.routeID?.utf8.elementsEqual(route.id.utf8) == true, current.routeGeneration == route.generation,
              try selectedByProvisioning(current) else {
            return
        }
        for groupID in configured.platformTeams.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard try await Self.teamExists(groupID, on: sql) else {
                continue
            }
            let recorded = try await sql.raw("""
                SELECT sequence FROM inference_platform_default_eligibility
                WHERE default_revision = \(bind: current.revision) AND group_id = \(bind: groupID)
                """)
                .first()
            guard recorded == nil, try await !defaultWasRevoked(groupID, routeID: route.id, on: sql) else {
                continue
            }
            _ = try await service.setPlatformDefaultEligibility(.init(
                groupID: groupID, defaultRevision: current.revision, expectedSequence: 0, eligible: true, credentialID: credentialID
            ), access: access)
            report.eligibilityGrants += 1
        }
    }
}
