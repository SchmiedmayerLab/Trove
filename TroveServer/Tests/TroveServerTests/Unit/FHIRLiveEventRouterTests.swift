// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import Foundation
import GroveFHIRContract
import Synchronization
import Testing
@testable import TroveServer


struct FHIRLiveEventRouterTests {
    private let manifest = NativeQualificationFixture.bytes
    private let officialIdentity = "sha256:" + String(repeating: "a", count: 64)

    private func fixture() throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "ImmutablePointEvent", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    @Test(arguments: FHIRValidationShadow.Path.allCases)
    func onlyExactQualifiedBytesSkipOfficialValidation(path: FHIRValidationShadow.Path) async throws {
        let original = try fixture()
        let calls = Mutex([Data]())
        let identity = officialIdentity
        let official = FHIRValidationClient(expectedIdentity: identity) { bytes in
            calls.withLock { $0.append(bytes) }
            return (200, try JSONSerialization.data(withJSONObject: [
                "valid": true, "sha256": FHIRValidationClient.digest(bytes),
                "validatorIdentity": identity, "contractRevision": FHIRValidationClient.contractRevision
            ]))
        }
        let qualification = try NativeQualificationFixture.router { graph in
            graph.json == original ? .valid : nil
        }
        let live = FHIRValidationShadow.Admission(path: path, observer: nil)
        let admitted = try await qualification.project(original, official: official, live: live)
        #expect(admitted.validatorIdentity == "sha256:" + FHIRValidationClient.digest(manifest))
        #expect(admitted.rawBytes == original)
        let alternate = original + Data([0x20])
        let fallback = try await qualification.project(alternate, official: official, live: live)
        #expect(fallback.validatorIdentity == identity && fallback.rawBytes == alternate)
        let serving = try FHIRLiveEventRouter(cpuWidth: "2")
        let baseline = try await serving.project(original, official: official, live: live)
        #expect(baseline.validatorIdentity == identity && baseline.rawBytes == original)
        #expect(baseline.eventIdentifierValue == admitted.eventIdentifierValue)
        #expect(baseline.outputs.first?.value.quantityValue == admitted.outputs.first?.value.quantityValue)
        let sent = calls.withLock { $0 }
        #expect(sent == [alternate, original])
    }

    @Test(arguments: [ProfileValidationResult.Outcome.invalid, .indeterminate])
    func uncertainOrNegativeNativeOutcomeCannotOverrideOfficialFailure(outcome: ProfileValidationResult.Outcome) async throws {
        let bytes = try fixture()
        let calls = Mutex(0)
        let router = try NativeQualificationFixture.router { _ in outcome }
        let official = FHIRValidationClient(expectedIdentity: officialIdentity) { original in
            #expect(original == bytes)
            calls.withLock { $0 += 1 }
            return (503, Data())
        }
        await #expect {
            try await router.project(bytes, official: official, live: .init(path: .participant, observer: nil))
        } throws: { ($0 as? ServerError)?.status.code == 503 }
        let count = calls.withLock { $0 }
        #expect(count == 1)
    }

    @Test
    func occupiedSlotBackpressuresProviderWithoutCallingOfficial() async throws {
        let bytes = try fixture()
        let router = try NativeQualificationFixture.router { _ in .valid }
        try #require(router.tryReserve())
        defer { router.releaseReservation() }
        let calls = Mutex(0)
        let official = FHIRValidationClient(expectedIdentity: officialIdentity) { original in
            #expect(original == bytes)
            calls.withLock { $0 += 1 }
            return (503, Data())
        }
        await #expect {
            try await router.project(bytes, official: official, live: .init(path: .providerDrain, observer: nil))
        } throws: { ($0 as? ServerError)?.status.code == 503 }
        let count = calls.withLock { $0 }
        #expect(count == 0)
    }

    @Test
    func cancellationDuringInspectionReleasesPermit() async throws {
        let bytes = try fixture()
        let inspections = Mutex(0)
        let router = try NativeQualificationFixture.router { _ in
            let first = inspections.withLock {
                $0 += 1
                return $0 == 1
            }
            if first {
                withUnsafeCurrentTask { $0?.cancel() }
                return .indeterminate
            }
            return .valid
        }
        let calls = Mutex(0)
        let official = FHIRValidationClient(expectedIdentity: officialIdentity) { _ in
            calls.withLock { $0 += 1 }
            return (503, Data())
        }
        let child = Task {
            try await router.project(bytes, official: official, live: .init(path: .participant, observer: nil))
        }
        await #expect(throws: CancellationError.self) { try await child.value }
        let event = try await router.project(bytes, official: official, live: .init(path: .providerDrain, observer: nil))
        #expect(event.validatorIdentity == "sha256:" + FHIRValidationClient.digest(manifest))
        let inspected = inspections.withLock { $0 }
        let sent = calls.withLock { $0 }
        #expect(inspected == 2)
        #expect(sent == 0)
    }

    @Test
    func startupWidthUsesEffectiveCores() throws {
        // NIO reports integer cores: 250m and 1 CPU report one, 1500m and 2 CPUs report two.
        for (cores, expected) in [(0, 1), (1, 1), (2, 2), (8, 2)] {
            #expect(try FHIRLiveEventRouter.configuredWidth(nil, cores: cores) == expected)
            #expect(try FHIRLiveEventRouter.configuredWidth("2", cores: cores) == expected)
            #expect(try FHIRLiveEventRouter.configuredWidth("1", cores: cores) == 1)
        }
        for invalid in ["", "0", "3", "02"] {
            #expect(throws: ServerError.self) { try FHIRLiveEventRouter.configuredWidth(invalid, cores: 2) }
        }
    }

    @Test
    func servingConfigurationCannotInjectQualification() {
        #expect(throws: ServerError.self) {
            try FHIRLiveEventRouter(testing: .production, manifest: manifest, approvedIdentity: NativeQualificationFixture.identity) { _ in nil }
        }
        #expect(throws: ServerError.self) { try FHIRLiveEventRouter(cpuWidth: "0") }
    }
}

extension FHIRLiveEventRouterTests {
    enum Fault: CaseIterable {
        case changedManifest, unapprovedDigest, wrongPurpose, wrongContract, malformedDigest, officialPin
        case build, guide, terminology, scope, witnessIdentity, otherBytes, incomplete, unqualified
    }

    @Test(arguments: Fault.allCases)
    func mismatchedEvidenceReturnsOfficialIdentity(_ fault: Fault) async throws {
        let original = try fixture()
        var fields = try #require(JSONSerialization.jsonObject(with: manifest) as? [String: String])
        let other = String(repeating: "b", count: 64)
        var bytes = manifest
        var approved = NativeQualificationFixture.identity
        if fault == .changedManifest { bytes.append(0x20) }
        if fault == .unapprovedDigest { approved = "sha256:" + other }
        let mutations: [Fault: (String, String)] = [
            .wrongPurpose: ("purpose", "questionnaire-response-structure"), .wrongContract: ("contractRevision", "unrelated"),
            .malformedDigest: ("scopeSHA256", other.uppercased()), .officialPin: ("referenceValidatorIdentity", "sha256:" + other),
            .build: ("buildSHA256", other), .guide: ("guideSHA256", other),
            .terminology: ("terminologySHA256", other), .scope: ("scopeSHA256", other)
        ]
        if let (key, value) = mutations[fault] { fields[key] = value }
        let witnessBytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        if [.wrongPurpose, .wrongContract, .malformedDigest, .officialPin].contains(fault) {
            bytes = witnessBytes
            approved = "sha256:" + FHIRValidationClient.digest(bytes)
        }
        let pins = try JSONDecoder().decode(NativeEventManifest.self, from: witnessBytes)
        let reports = Mutex(0)
        let calls = Mutex([Data]())
        let router = try FHIRLiveEventRouter(testing: .testing, manifest: bytes, approvedIdentity: approved) { graph in
            reports.withLock { $0 += 1 }
            return NativeEventWitness(
                manifest: pins,
                validatorIdentity: fault == .witnessIdentity ? "sha256:" + other : NativeQualificationFixture.identity,
                inputSHA256: fault == .otherBytes ? other : FHIRValidationClient.digest(graph.json),
                complete: fault != .incomplete,
                admissionQualified: fault != .unqualified,
                outcome: .valid
            )
        }
        let identity = officialIdentity
        let official = FHIRValidationClient(expectedIdentity: identity) { bytes in
            calls.withLock { $0.append(bytes) }
            return (200, try JSONSerialization.data(withJSONObject: [
                "valid": true, "sha256": FHIRValidationClient.digest(bytes),
                "validatorIdentity": identity, "contractRevision": FHIRValidationClient.contractRevision
            ]))
        }
        let event = try await router.project(original, official: official, live: .init(path: .participant, observer: nil))
        #expect(event.validatorIdentity == identity && event.rawBytes == original)
        let sent = calls.withLock { $0 }
        let inspected = reports.withLock { $0 }
        #expect(sent == [original])
        let skipped: [Fault] = [.changedManifest, .unapprovedDigest, .wrongPurpose, .wrongContract, .malformedDigest, .officialPin]
        #expect(inspected == (skipped.contains(fault) ? 0 : 1))
    }
}
