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


extension FHIRLiveEventRouterTests {
    enum StartupFault: CaseIterable {
        case missingInput, missingLinkedIdentity, unqualified, approval, modifiedBytes, purpose, contract
        case build, guide, terminology, scope, localReference, configuredReference
    }

    private func approvedInput() throws -> NativeEventQualificationInput {
        try #require(NativeEventQualificationInput(
            base64: manifest.base64EncodedString(),
            approvedIdentity: NativeQualificationFixture.identity
        ))
    }

    @Test
    func currentLinkedPinHasAnExplicitGraphCoverageGap() throws {
        let original = try fixture()
        var result: ProfileValidationResult?
        _ = try ExchangeGraph(validating: original, kind: .active) { graph, evaluate in
            #expect(graph.json == original)
            result = evaluate()
        }
        let evaluated = try #require(result)
        #expect(evaluated.diagnostics.contains { $0.code == "profile.graph-coverage" })
        #expect(!WearableProfileValidator.admissionQualified)
        #expect(NativeEventManifest.linkedIdentity == nil)
    }

    @Test
    func servingInputAloneCannotQualifyCurrentLinkedEvaluator() async throws {
        let original = try fixture()
        let input = try approvedInput()
        let serving = try FHIRLiveEventRouter(cpuWidth: "1", input: input, referenceIdentity: officialIdentity)
        try #require(serving.tryReserve())
        defer { serving.releaseReservation() }
        let calls = Mutex([Data]())
        let official = acceptingOfficial { bytes in calls.withLock { $0.append(bytes) } }
        let event = try await serving.project(original, official: official, live: .init(path: .participant, observer: nil))
        #expect(event.rawBytes == original && event.validatorIdentity == officialIdentity)
        #expect(calls.withLock { $0 } == [original])
    }

    @Test(arguments: StartupFault.allCases)
    func startupRefusesIncompatibleQualification(_ fault: StartupFault) async throws {
        let original = try fixture()
        let local = try JSONDecoder().decode(NativeEventManifest.self, from: manifest)
        var fields = try #require(JSONSerialization.jsonObject(with: manifest) as? [String: String])
        let otherDigest = String(repeating: "b", count: 64)
        let changes: [StartupFault: (String, String)] = [
            .purpose: ("purpose", "questionnaire"),
            .contract: ("contractRevision", "other"),
            .build: ("buildSHA256", otherDigest),
            .guide: ("guideSHA256", otherDigest),
            .terminology: ("terminologySHA256", otherDigest),
            .scope: ("scopeSHA256", otherDigest),
            .localReference: ("referenceValidatorIdentity", "sha256:" + otherDigest)
        ]
        var bytes = manifest
        if let (key, value) = changes[fault] {
            fields[key] = value
            bytes = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        }
        if fault == .modifiedBytes {
            bytes.append(32)
        }
        // Recompute approval for changed identities so the local mismatch, rather than only the digest mismatch, is exercised.
        let approved = switch fault {
        case .approval: "sha256:" + otherDigest
        case .modifiedBytes: NativeQualificationFixture.identity
        default: "sha256:" + FHIRValidationClient.digest(bytes)
        }
        let input = fault == .missingInput ? nil : NativeEventQualificationInput(base64: bytes.base64EncodedString(), approvedIdentity: approved)
        let inspections = Mutex(0)
        let calls = Mutex([Data]())
        let router = try FHIRLiveEventRouter(
            testing: .testing,
            input: input,
            linked: fault == .missingLinkedIdentity ? nil : local,
            admissionQualified: fault != .unqualified,
            referenceIdentity: fault == .configuredReference ? "sha256:" + otherDigest : officialIdentity
        ) { _ in
            inspections.withLock { $0 += 1 }
            return nil
        }
        let official = acceptingOfficial { bytes in calls.withLock { $0.append(bytes) } }
        let event = try await router.project(original, official: official, live: .init(path: .providerStage, observer: nil))
        #expect(event.validatorIdentity == officialIdentity && event.rawBytes == original)
        #expect(inspections.withLock { $0 } == 0)
        #expect(calls.withLock { $0 } == [original])
    }

    @Test
    func qualifiedStartupStillRequiresTheActiveOfficialReference() async throws {
        let original = try fixture()
        let inspections = Mutex(0)
        let calls = Mutex([Data]())
        let router = try NativeQualificationFixture.router { _ in
            inspections.withLock { $0 += 1 }
            return .valid
        }
        // A client with a different official pin cannot be bypassed by the startup qualification.
        let changedReference = "sha256:" + String(repeating: "b", count: 64)
        let official = acceptingOfficial(identity: changedReference) { bytes in calls.withLock { $0.append(bytes) } }
        let event = try await router.project(original, official: official, live: .init(path: .providerDrain, observer: nil))
        #expect(event.validatorIdentity == changedReference && event.rawBytes == original)
        #expect(inspections.withLock { $0 } == 0)
        #expect(calls.withLock { $0 } == [original])
    }

    @Test
    func unsupportedReceiverContentStillUsesOfficialAndRefuses() async throws {
        var document = try #require(JSONSerialization.jsonObject(with: fixture()) as? [String: Any])
        var entries = try #require(document["entry"] as? [[String: Any]])
        let index = try #require(entries.firstIndex { ($0["resource"] as? [String: Any])?["resourceType"] as? String == "Observation" })
        var observation = try #require(entries[index]["resource"] as? [String: Any])
        let author = try #require(observation["subject"] as? [String: Any])
        observation["note"] = [["text": "A note with unsupported author attribution.", "authorReference": author]]
        entries[index]["resource"] = observation
        document["entry"] = entries
        let bytes = try JSONSerialization.data(withJSONObject: document, options: .sortedKeys)
        try #require(bytes.count <= FHIRValidationShadow.maximumBytes)
        _ = try ExchangeGraph(validating: bytes, kind: .active)
        let inspections = Mutex(0)
        let calls = Mutex([Data]())
        let router = try NativeQualificationFixture.router { graph in
            #expect(graph.json == bytes)
            inspections.withLock { $0 += 1 }
            return .valid
        }
        let official = acceptingOfficial { raw in calls.withLock { $0.append(raw) } }
        await #expect {
            try await router.project(bytes, official: official, live: .init(path: .participant, observer: nil))
        } throws: { ($0 as? ServerError)?.status.code == 422 }
        #expect(inspections.withLock { $0 } == 1)
        #expect(calls.withLock { $0 } == [bytes])
    }

    @Test
    func oversizedGraphSkipsNativeEvenWhilePermitsAreBusy() async throws {
        var bytes = try fixture()
        try #require(bytes.count <= FHIRValidationShadow.maximumBytes)
        bytes.append(Data(repeating: 32, count: FHIRValidationShadow.maximumBytes - bytes.count + 1))
        let original = bytes
        let inspections = Mutex(0)
        let calls = Mutex([Data]())
        let router = try NativeQualificationFixture.router { _ in
            inspections.withLock { $0 += 1 }
            return .valid
        }
        try #require(router.tryReserve())
        defer { router.releaseReservation() }
        let official = acceptingOfficial { raw in calls.withLock { $0.append(raw) } }
        let event = try await router.project(original, official: official, live: .init(path: .participant, observer: nil))
        #expect(event.validatorIdentity == officialIdentity && event.rawBytes == original)
        #expect(inspections.withLock { $0 } == 0)
        #expect(calls.withLock { $0 } == [original])
    }

    @Test
    func configurationAndManifestRequireExactBoundedBytes() throws {
        let input = try approvedInput()
        let local = try JSONDecoder().decode(NativeEventManifest.self, from: manifest)
        #expect(input.verified(linked: local, admissionQualified: true, referenceIdentity: officialIdentity) == local)
        #expect(NativeEventQualificationInput(base64: nil, approvedIdentity: NativeQualificationFixture.identity) == nil)
        #expect(NativeEventQualificationInput(base64: "invalid!!!", approvedIdentity: NativeQualificationFixture.identity) == nil)
        #expect(NativeEventQualificationInput(base64: manifest.base64EncodedString(), approvedIdentity: nil) == nil)
        let oversized = Data(repeating: 0x20, count: NativeEventManifest.maximumBytes + 1)
        #expect(NativeEventQualificationInput(base64: oversized.base64EncodedString(), approvedIdentity: NativeQualificationFixture.identity) == nil)
        // Digest approval alone cannot turn an ambiguous or extended manifest into the exact supported schema.
        for extra in [
            #","scopeSHA256":"2faa2f05b5b02895c1a132e371ed41ad589984a6fdabd1656e586689a19b8210"}"#,
            #","extra":true}"#
        ] {
            let changed = Data(manifest.dropLast()) + Data(extra.utf8)
            #expect(NativeEventManifest.verified(changed, approvedIdentity: "sha256:" + FHIRValidationClient.digest(changed)) == nil)
        }
        #expect(throws: ServerError.self) {
            try FHIRLiveEventRouter(
                testing: .production,
                input: input,
                linked: local,
                admissionQualified: true,
                referenceIdentity: officialIdentity
            ) { _ in nil }
        }
    }

    private func acceptingOfficial(identity: String? = nil, record: @escaping @Sendable (Data) -> Void) -> FHIRValidationClient {
        // The official fixture sees the exact original bytes, including any fallback.
        let identity = identity ?? officialIdentity
        return FHIRValidationClient(expectedIdentity: identity) { bytes in
            record(bytes)
            return (200, try JSONSerialization.data(withJSONObject: [
                "valid": true, "sha256": FHIRValidationClient.digest(bytes),
                "validatorIdentity": identity, "contractRevision": FHIRValidationClient.contractRevision
            ]))
        }
    }
}
