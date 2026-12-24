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
        case notYetImplemented = "provider-omission.not-yet-implemented"
        case notAdmitted = "provider-omission.not-admitted"
        case missingRequiredEvidence = "provider-omission.missing-required-evidence"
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
            }
            return .init(code: code.rawValue, location: String(omission.element.prefix(256)))
        })
    }
}


/// Numeric measure groups retain the upstream group ID, date, exact integer scaling and stated device facts.
/// The stream's refusal policy is to omit: a consented group the converter refuses, or carries only in part, is kept
/// as an omission with Grove's reasons while the page continues.
struct WithingsMeasurementClient: ProviderAcquisitionClient {
    typealias Converter = @Sendable (WithingsMeasureGroup, ProviderConversionContext) throws -> [WithingsConversion]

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

    private static func device(_ group: WithingsMeasureResponse.Group, scope: ProviderConversionContext.Scope) throws -> RecordingDevice {
        var device = RecordingDevice()
        device.model = group.model
        if let token = group.deviceid ?? group.hashedDeviceID {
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

    func fetch(_ request: ProviderAcquisitionRequest, credentials: ProviderCredentials) async throws -> ProviderAcquisitionPage {
        guard request.registration.provider == .withings, qualifiedSourceTokens.contains(request.sourceToken),
              let capability = ProviderCapabilities.sources(for: .withings).first(where: { $0.token == request.sourceToken }),
              request.demands.contains(where: { demand in
                  capability.outputProfiles.contains { $0.value?.url.absoluteString == demand.profile }
              }) else {
            throw ProviderFailure.scopeLost
        }
        let types = try Self.measureTypes(request.sourceToken)
        var fields = [
            "action": "getmeas", "category": "1", "meastypes": types.sorted().map(String.init).joined(separator: ","),
            "startdate": String(Int64(request.window.lowerBound.timeIntervalSince1970.rounded(.down))),
            "enddate": String(Int64(request.window.upperBound.timeIntervalSince1970.rounded(.up)))
        ]
        if let cursor = request.cursor {
            guard let offset = Int64(cursor), offset >= 0 else { throw ProviderFailure.invalidPayload }
            fields["offset"] = cursor
        }
        let bytes = try await transport.send(.withingsMeasures, ProviderHTTPTransport.form(fields), credentials.accessToken, limits.bundleBytes)
        let response: WithingsMeasureResponse
        do { response = try JSONDecoder().decode(WithingsMeasureResponse.self, from: bytes) } catch { throw ProviderFailure.invalidPayload }
        return try await convert(response, request: request, types: types)
    }

    private func convert(
        _ response: WithingsMeasureResponse, request: ProviderAcquisitionRequest, types: Set<Int>
    ) async throws -> ProviderAcquisitionPage {
        guard response.status == 0, let body = response.body, let zone = TimeZone(identifier: body.timezone),
              body.measuregrps.count <= 256, [0, 1].contains(body.more) else { throw ProviderFailure.invalidPayload }
        var records: [Data] = []
        var omissions: [ProviderOmission] = []
        var excluded = 0
        var totalBytes = 0
        var seen: Set<Int64> = []
        for group in body.measuregrps {
            guard seen.insert(group.grpid).inserted else { throw ProviderFailure.invalidPayload }
            guard let converted = try await record(group, zoneName: body.timezone, zone: zone, request: request, types: types) else {
                excluded += 1
                continue
            }
            omissions += converted.omissions
            guard let record = converted.record else { continue }
            guard record.count <= limits.recordBytes, record.count <= limits.bundleBytes - totalBytes else {
                throw ProviderFailure.capacityExceeded
            }
            totalBytes += record.count
            records.append(record)
        }
        let next: String?
        if body.more == 1 {
            guard let offset = body.offset, offset >= 0, String(offset) != request.cursor else { throw ProviderFailure.invalidPayload }
            next = String(offset)
        } else { next = nil }
        return .init(records: records, nextCursor: next, complete: body.more == 0, excludedRows: excluded, omissions: omissions)
    }

    /// Converts one measure group. Returns nil for a group outside the consented demand; a malformed group fails the page.
    /// A consented group yields its record, its converter omissions, or both.
    private func record(
        _ group: WithingsMeasureResponse.Group, zoneName: String, zone: TimeZone, request: ProviderAcquisitionRequest, types: Set<Int>
    ) async throws -> (record: Data?, omissions: [ProviderOmission])? {
        guard group.grpid > 0, group.measures.count <= 256,
              Set(group.measures.map(\.type)).count == group.measures.count else { throw ProviderFailure.invalidPayload }
        let date = Date(timeIntervalSince1970: TimeInterval(group.date))
        guard CollectionMeasurementWindow.valid(date) else { throw ProviderFailure.invalidPayload }
        guard [0, 1, 2, 4, 5, 7, 8, 15].contains(group.attrib) else { throw ProviderFailure.invalidPayload }
        guard group.category == 1, group.attrib != 1, request.demands.contains(where: { date >= $0.start && date < $0.end }) else {
            return nil
        }
        let device = try Self.device(group, scope: request.scope)
        let measures = group.measures.filter { types.contains($0.type) }
        guard measures.count == types.count else { throw ProviderFailure.invalidPayload }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let fingerprintBytes = try encoder.encode(WithingsConversionFingerprint(
            date: group.date,
            timeZone: zoneName,
            model: group.model,
            deviceToken: device.stableUnitToken,
            measures: measures.sorted { $0.type < $1.type }
        ))
        let instant = try await request.conversionInstant(String(group.grpid), fingerprintBytes)
        let context = ProviderConversionContext(
            producer: request.producer,
            scope: request.scope,
            instant: instant,
            sourceTimeZone: zone,
            recordingDevice: group.model != nil || device.stableUnitToken != nil ? device : nil
        )
        let results = try convert(.init(
            id: String(group.grpid),
            date: date,
            measures: measures.map { .init(type: $0.type, value: $0.value, unit: $0.unit) }
        ), context)
        guard results.count == 1, let result = results.first, result.sourceToken == request.sourceToken,
              result.record != nil || !result.omissions.isEmpty, result.omissions.count <= 32 else { throw ProviderFailure.invalidPayload }
        guard !result.omissions.isEmpty else {
            return (result.record, [])
        }
        let identity = try context.sourceIdentity(provider: .withings, sourceType: request.sourceToken, nativeRecordID: String(group.grpid))
        let omission = ProviderOmission(
            kind: result.record == nil ? .recordRefused : .fieldsOmitted,
            sourceToken: request.sourceToken,
            recordSystem: identity.identifier.identifier.system.rawValue,
            recordValue: identity.identifier.identifier.value,
            effectiveAt: date,
            reasons: Array(Set(result.omissions)).sorted { ($0.code, $0.location) < ($1.code, $1.location) }
        )
        return (result.record, [omission])
    }
}
