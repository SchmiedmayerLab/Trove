// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
// SPDX-License-Identifier: MIT

import GroveFHIRContract
import ModelsR4
import Testing


/// Retained records and exports contain these addresses, so a Grove update must not change them unnoticed.
struct GroveCanonicalsTests {
    @Test(arguments: [
        (Canonicals.researchStudy, "http://hl7.org/fhir/StructureDefinition/workflow-researchStudy"),
        (Canonicals.gatewayDevice, "http://hl7.org/fhir/StructureDefinition/observation-gatewayDevice"),
        (Canonicals.timezone, "http://hl7.org/fhir/StructureDefinition/timezone"),
        (Canonicals.versionAlgorithm, "http://hl7.org/fhir/StructureDefinition/artifact-versionAlgorithm"),
        (Canonicals.isoLifecycleEvent, "http://terminology.hl7.org/CodeSystem/iso-21089-lifecycle"),
        (Canonicals.mdc, "urn:iso:std:iso:11073:10101"),
        (Canonicals.identifierRoleCodeSystem, "https://grovealliance.org/fhir/mobile/CodeSystem/grove-identifier-role"),
        (Canonicals.workoutSegmentTypeCodeSystem, "https://grovealliance.org/fhir/mobile/CodeSystem/grove-workout-segment-type"),
        (
            Canonicals.healthKitUnmappedSourceValue,
            "https://grovealliance.org/fhir/healthkit/StructureDefinition/healthkit-unmapped-source-value"
        )
    ])
    func systemsAndExtensionsKeepTheirAddresses(uri: FHIRPrimitive<FHIRURI>, address: String) {
        #expect(uri.value?.url.absoluteString == address)
    }

    @Test(arguments: [
        (Profile.groveMobileWorkoutSegment, "mobile/StructureDefinition/grove-mobile-workout-segment"),
        (Profile.groveQuestionnaireResponse, "questionnaire/StructureDefinition/grove-questionnaire-response"),
        (Profile.groveStudyQuestionnaireTask, "study/StructureDefinition/grove-study-questionnaire-task"),
        (Profile.groveStudyQuestionnaireComponent, "study/StructureDefinition/grove-study-questionnaire-component"),
        (Profile.groveStudyProtocol, "study/StructureDefinition/grove-study-protocol")
    ])
    func profilesKeepTheirAddresses(profile: FHIRPrimitive<Canonical>, path: String) {
        #expect(profile.value?.url.absoluteString == "https://grovealliance.org/fhir/" + path)
    }
}
