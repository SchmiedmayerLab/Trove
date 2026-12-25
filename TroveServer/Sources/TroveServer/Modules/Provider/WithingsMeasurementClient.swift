//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveFHIRContract
import GroveProviderFHIR
import TroveAPITypes


/// Only facts consumed by this consented conversion can change its retained conversion instant.
private struct WithingsConversionFingerprint: Encodable {
    let date: Int64
    let timeZone: String
    let model: String?
    let deviceToken: String?
    let measures: [WithingsMeasureResponse.Group.Measure]
}


/// One Grove conversion result of a measure group, reduced to what acquisition retains.
struct WithingsConversion: Sendable {
    enum OmissionCode: String {
        /// The device dated the measurement later than collection can wait for.
        case measuredAhead = "provider-omission.measured-ahead"
        /// The provider no longer attributes an accepted measurement to this person, or its value was deleted.
        case withdrawnBySource = "provider-omission.withdrawn-by-source"
        case notYetImplemented = "provider-omission.not-yet-implemented"
        case notAdmitted = "provider-omission.not-admitted"
        case missingRequiredEvidence = "provider-omission.missing-required-evidence"
        case invalidValue = "provider-omission.invalid-value"
    }

    let sourceToken: String
    let record: Data?
    let omissions: [CollectionOmissionEntry.Reason]

    init(sourceToken: String, record: Data?, omissions: [CollectionOmissionEntry.Reason]) {
        self.sourceToken = sourceToken
        self.record = record
        self.omissions = omissions
    }

    init(_ result: ProviderConversionResult) {
        self.init(sourceToken: result.sourceToken, record: result.record?.json, omissions: result.omissions.map { omission in
            let code: OmissionCode = switch omission.reason {
            case .notYetImplemented: .notYetImplemented
            case .notAdmitted: .notAdmitted
            case .missingRequiredEvidence: .missingRequiredEvidence
            case .invalidValue: .invalidValue
            }
            return .init(code: code.rawValue, location: String(omission.element.prefix(256)))
        })
    }
}


/// Numeric measure groups retain the upstream group ID, date, exact integer scaling and stated device facts.
/// One request covers every demanded source token; each group is then converted for the tokens whose windows contain it.
/// The refusal policy is to omit: a consented group the converter refuses, or carries only in part, is kept as an omission
/// with Grove's reasons while the page continues.
struct WithingsMeasurementClient: ProviderAcquisitionClient {
    typealias Converter = @Sendable (WithingsMeasureGroup, ProviderConversionContext) throws -> [WithingsConversion]

    /// What one group yields for one source token.
    private struct Conversion {
        var record: Data?
        var omission: ProviderOmission?
    }

    /// The numeric `getmeas` sources this client fetches; the other Withings endpoints have no acquisition client.
    static let qualifiedSourceTokens: Set<String> = Set(
        ProviderCapabilities.sources(for: .withings)
            .filter { $0.conversionSupport == .structured && $0.token.hasPrefix("getmeas:") }
            .map(\.token)
    )

    let provider = ConnectedProvider.withings
    let transport: ProviderHTTPTransport
    let limits: EventSubmissionLimits.Configuration
    var convert: Converter = { group, context in try ProviderFHIRConverter.convert(group, context: context).map(WithingsConversion.init) }

    var qualifiedSourceTokens: Set<String> {
        Self.qualifiedSourceTokens
    }

    private static func device(_ group: WithingsMeasureResponse.Group, scope: ProviderConversionContext.Scope) throws -> RecordingDevice? {
        let token = group.deviceid ?? group.hashedDeviceID
        guard group.model != nil || token != nil else {
            return nil
        }
        var device = RecordingDevice()
        device.model = group.model
        if let token {
            guard case .account(let account) = scope else { throw ProviderFailure.invalidConfiguration }
            device.stableUnitToken = token
            device.tokenScope = account.system.rawValue + "/" + account.value
        }
        return device
    }

    private static func measureTypes(_ token: String) throws -> Set<Int> {
        guard token.hasPrefix("getmeas:") else { throw ProviderFailure.invalidPayload }
        let values = token.dropFirst("getmeas:".count).split(separator: "+")
        let types = values.compactMap { Int($0) }
        guard !types.isEmpty, types.count == values.count else { throw ProviderFailure.invalidPayload }
        return Set(types)
    }

    private static func fields(_ request: ProviderAcquisitionRequest, types: Set<Int>) throws -> [String: String] {
        var fields = [
            "action": "getmeas", "category": "1", "meastypes": types.sorted().map(String.init).joined(separator: ",")
        ]
        switch request.query {
        case .changes(let since):
            fields["lastupdate"] = String(since)
        case .history(let range):
            // Withings does not state whether the bounds are inclusive. The local window filter is exact.
            fields["startdate"] = String(max(0, Int64(range.lowerBound.timeIntervalSince1970.rounded(.down)) - 1))
            fields["enddate"] = String(Int64(range.upperBound.timeIntervalSince1970.rounded(.up)) + 1)
        }
        if let cursor = request.cursor {
            guard let offset = Int64(cursor), offset >= 0 else { throw ProviderFailure.invalidPayload }
            fields["offset"] = cursor
        }
        return fields
    }

    /// Withings reports failures in the body of an HTTP 200 response.
    /// See https://developer.withings.com/api-reference/#tag/response_status.
    static func requireSuccess(_ status: Int) throws {
        switch status {
        case 0: return
        case 100...102, 200, 401: throw ProviderFailure.reauthorizationRequired
        case 522: throw ProviderFailure.transient
        // The limit counts the requests of one minute for the whole application.
        case 601: throw ProviderTransportRetry(notBefore: Date().addingTimeInterval(ProviderTransportRetry.defaultDelay))
        default: throw ProviderFailure.invalidPayload
        }
    }

    private static func body(_ response: WithingsMeasureResponse) throws -> WithingsMeasureResponse.Body {
        try requireSuccess(response.status)
        guard let body = response.body else { throw ProviderFailure.invalidPayload }
        return body
    }

    private static func omission(
        _ group: WithingsMeasureResponse.Group,
        kind: CollectionOmissionEntry.Kind,
        reasons: [CollectionOmissionEntry.Reason],
        sourceToken: String,
        request: ProviderAcquisitionRequest
    ) throws -> ProviderOmission {
        let context = ProviderConversionContext(
            producer: request.producer, scope: request.scope, instant: request.acquiredAt, sourceTimeZone: .gmt
        )
        let identity = try context.sourceIdentity(provider: .withings, sourceType: sourceToken, nativeRecordID: String(group.grpid))
        return .init(
            kind: kind,
            sourceToken: sourceToken,
            recordSystem: identity.identifier.identifier.system.rawValue,
            recordValue: identity.identifier.identifier.value,
            effectiveAt: Date(timeIntervalSince1970: TimeInterval(group.date)),
            reasons: reasons
        )
    }

    private static func refusal(
        _ group: WithingsMeasureResponse.Group,
        _ code: WithingsConversion.OmissionCode,
        at location: String,
        sourceToken: String,
        request: ProviderAcquisitionRequest
    ) throws -> Conversion {
        .init(omission: try omission(
            group, kind: .recordRefused, reasons: [.init(code: code.rawValue, location: location)], sourceToken: sourceToken, request: request
        ))
    }

    func fetch(_ request: ProviderAcquisitionRequest, credentials: ProviderCredentials) async throws -> ProviderAcquisitionPage {
        let tokens = Set(request.demands.map(\.sourceToken))
        guard request.registration.provider == .withings, !tokens.isEmpty, tokens.isSubset(of: qualifiedSourceTokens) else {
            throw ProviderFailure.scopeLost
        }
        let types: [String: Set<Int>] = try tokens.reduce(into: [:]) { $0[$1] = try Self.measureTypes($1) }
        let fields = try Self.fields(request, types: types.values.reduce(into: []) { $0.formUnion($1) })
        let bytes = try await transport.send(.withingsMeasures, ProviderHTTPTransport.form(fields), credentials.accessToken, limits.bundleBytes)
        let response: WithingsMeasureResponse
        do { response = try JSONDecoder().decode(WithingsMeasureResponse.self, from: bytes) } catch { throw ProviderFailure.invalidPayload }
        return try await page(Self.body(response), request: request, types: types)
    }

    private func page(
        _ body: WithingsMeasureResponse.Body, request: ProviderAcquisitionRequest, types: [String: Set<Int>]
    ) async throws -> ProviderAcquisitionPage {
        guard TimeZone(identifier: body.timezone) != nil, [0, 1].contains(body.more) else { throw ProviderFailure.invalidPayload }
        guard body.measuregrps.count <= ProviderAcquisitionPage.maximumRows, !request.isHistory || body.more == 0 else {
            throw ProviderFailure.capacityExceeded
        }
        let progress = try progress(body, request: request)
        // The feed began a day before the windows of a history range were added, so it returns every later change itself.
        let nextStart = progress?.nextStart ?? Int64(request.queryAsOf.timeIntervalSince1970.rounded(.down)) - ProviderCheckpoint.changeOverlap
        var records: [Data] = []
        var omissions: [ProviderOmission] = []
        var excluded = 0
        var seen: Set<Int64> = []
        for row in body.measuregrps {
            guard let seconds = row.date else { throw ProviderFailure.invalidPayload }
            let date = Date(timeIntervalSince1970: TimeInterval(seconds))
            let tokens = Set(request.demands.filter { $0.covers(date) }.map(\.sourceToken)).sorted()
            guard !tokens.isEmpty else {
                excluded += 1
                continue
            }
            guard let group = row.group, group.grpid > 0, seen.insert(group.grpid).inserted else { throw ProviderFailure.invalidPayload }
            var isUsed = false
            for token in tokens {
                guard let result = try await conversion(
                    group, source: (token, types[token] ?? []), zoneName: body.timezone, nextStart: nextStart, request: request
                ) else { continue }
                isUsed = true
                if let record = result.record { records.append(record) }
                if let omission = result.omission { omissions.append(omission) }
            }
            excluded += isUsed ? 0 : 1
        }
        return .init(
            records: records,
            nextCursor: try nextCursor(body, request: request),
            complete: body.more == 0,
            excludedRows: excluded,
            omissions: omissions,
            resumeFrom: progress?.covered
        )
    }

    private func nextCursor(_ body: WithingsMeasureResponse.Body, request: ProviderAcquisitionRequest) throws -> String? {
        guard body.more == 1 else {
            return nil
        }
        guard let offset = body.offset, offset >= 0, String(offset) != request.cursor else { throw ProviderFailure.invalidPayload }
        return String(offset)
    }

    /// The provider time that the pass covers, and the start of the next pass.
    private func progress(
        _ body: WithingsMeasureResponse.Body, request: ProviderAcquisitionRequest
    ) throws -> (covered: Int64, nextStart: Int64)? {
        guard case .changes(let since) = request.query else {
            return nil
        }
        guard let answered = body.updatetime?.seconds, answered > 0 else { throw ProviderFailure.invalidPayload }
        let cutoff = Int64(request.queryAsOf.timeIntervalSince1970.rounded(.down))
        let covered = min(request.resumeFrom ?? answered, answered, cutoff)
        return (covered, max(since, covered - ProviderCheckpoint.changeOverlap))
    }

    /// Converts a group inside a consented window for one source token. Returns nil when it carries nothing for the token,
    /// or when it is dated after the cutoff and a later pass returns it again.
    private func conversion(
        _ group: WithingsMeasureResponse.Group,
        source: (token: String, types: Set<Int>),
        zoneName: String,
        nextStart: Int64,
        request: ProviderAcquisitionRequest
    ) async throws -> Conversion? {
        let sourceToken = source.token
        guard group.measures.count <= 256, [0, 1, 2, 4, 5, 7, 8, 15].contains(group.attrib) else { throw ProviderFailure.invalidPayload }
        let measures = group.measures.filter { source.types.contains($0.type) }.sorted { $0.type < $1.type }
        guard Set(measures.map(\.type)).count == measures.count else { throw ProviderFailure.invalidPayload }
        guard group.category == 1, group.attrib != 1, !measures.isEmpty else {
            // A changed group that was accepted before shows that the measurement was reassigned or deleted.
            guard group.modified != nil, group.modified != group.created,
                  try await request.conversions.contains(sourceToken: sourceToken, nativeID: String(group.grpid)) else { return nil }
            return try Self.refusal(group, .withdrawnBySource, at: "measures", sourceToken: sourceToken, request: request)
        }
        guard TimeInterval(group.date) <= request.queryAsOf.timeIntervalSince1970 else {
            let isReturnedAgain = group.modified.map { $0 > nextStart } ?? false
            return isReturnedAgain ? nil : try Self.refusal(group, .measuredAhead, at: "date", sourceToken: sourceToken, request: request)
        }
        guard measures.count == source.types.count else {
            return try Self.refusal(group, .missingRequiredEvidence, at: "measures", sourceToken: sourceToken, request: request)
        }
        return try await converted(group, measures: measures, sourceToken: sourceToken, zoneName: zoneName, request: request)
    }

    private func converted(
        _ group: WithingsMeasureResponse.Group,
        measures: [WithingsMeasureResponse.Group.Measure],
        sourceToken: String,
        zoneName: String,
        request: ProviderAcquisitionRequest
    ) async throws -> Conversion {
        guard let zone = TimeZone(identifier: zoneName) else { throw ProviderFailure.invalidPayload }
        let device = try Self.device(group, scope: request.scope)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let evidence = try encoder.encode(WithingsConversionFingerprint(
            date: group.date, timeZone: zoneName, model: group.model, deviceToken: device?.stableUnitToken, measures: measures
        ))
        let context = ProviderConversionContext(
            producer: request.producer,
            scope: request.scope,
            instant: try await request.conversions.instant(sourceToken: sourceToken, nativeID: String(group.grpid), evidence: evidence),
            sourceTimeZone: zone,
            recordingDevice: device
        )
        let results = try convert(.init(
            id: String(group.grpid),
            date: Date(timeIntervalSince1970: TimeInterval(group.date)),
            measures: measures.map { .init(type: $0.type, value: $0.value, unit: $0.unit) }
        ), context)
        guard results.count == 1, let result = results.first, result.sourceToken == sourceToken,
              result.record != nil || !result.omissions.isEmpty, result.omissions.count <= 32 else { throw ProviderFailure.invalidPayload }
        guard !result.omissions.isEmpty else {
            return .init(record: result.record)
        }
        let reasons = Array(Set(result.omissions)).sorted { ($0.code, $0.location) < ($1.code, $1.location) }
        let kind: CollectionOmissionEntry.Kind = result.record == nil ? .recordRefused : .fieldsOmitted
        return .init(
            record: result.record,
            omission: try Self.omission(group, kind: kind, reasons: reasons, sourceToken: sourceToken, request: request)
        )
    }
}
