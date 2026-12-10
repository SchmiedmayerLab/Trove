---
title: Collection Coverage
---

<!--
SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
SPDX-License-Identifier: MIT
-->

# Collection Coverage

This page lists every row of the HealthKit, SensorKit and connected-provider inventories in Grove
revision `d0f5068f7b77b365b5298a2ec7345302284fee31` with the coverage Trove provides. `CollectionCoverageTests` computes it
from the capabilities the server enables and fails when this page differs. Regenerate it with:

```sh
TROVE_WRITE_COLLECTION_COVERAGE=1 swift test --package-path TroveServer --filter CollectionCoverageTests
```

Coverage states what Trove can collect. A missing sample does not establish refusal or non-adherence.

## Coverage States

| State | Meaning |
| --- | --- |
| Full | Trove collects every output the guide admits for the row. |
| Partial | Trove collects some of the row's admitted outputs; the owner tracks the rest. |
| Not collected | The guide admits the row and Trove does not collect it; the owner is a Trove issue. |
| Blocked | Collection depends on a change outside Trove, which the detail names and the owner issue tracks. |
| Unavailable | The platform or provider does not offer the source to Trove on supported systems. |
| Intentionally unsupported | The guide refuses the source by design. |
| Not admitted | The guide admits no output for the source; the guide tracks the mapping. |

## Summary

| Family | Full | Partial | Not collected | Blocked | Unavailable | Intentionally unsupported | Not admitted | Rows |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| HealthKit | 209 | 0 | 5 | 3 | 0 | 4 | 0 | 221 |
| SensorKit | 12 | 4 | 7 | 0 | 0 | 0 | 1 | 24 |
| Connected providers | 22 | 0 | 38 | 7 | 0 | 2 | 0 | 69 |

## HealthKit

- **Acquisition:** The participant app reads each accepted source type through an anchored HealthKit query and converts the samples on the device with the Grove HealthKit converter.
- **Permission:** HealthKit read authorization for the source type. HealthKit does not report a denied read, so an empty query establishes neither denial nor missing data.
- **Custody and export:** The server validates each record, stores it once and grants it to each study whose accepted requirement selects it. Researchers read records through study data pages and frozen exports, and original recordings and documents through recording downloads.
- **Known losses:** A measurement sample the converter refuses is skipped and kept as an omission with its diagnostic code. A refused clinical record or document stops its stream before the record.
- **Evidence:** `QuantityAcquisitionTests`, `CategoryAcquisitionTests`, `StructuredHealthKitAcquisitionTests`, `WorkoutRouteAcquisitionTests`, `ClinicalDocumentAcquisitionTests`, `HeartbeatSeriesAcquisitionTests`, `ElectrocardiogramAcquisitionTests`, `FoodAcquisitionTests`, `QuantityCollectionCatalogTests`, `HealthKitOmissionTests`, `SourceFidelityExportTests`.

| Source | Coverage | Collected outputs | Owner | Detail |
| --- | --- | --- | --- | --- |
| `HKCategoryTypeIdentifierAbdominalCramps` | Full | `healthkit-symptom-abdominal-cramps` |  |  |
| `HKCategoryTypeIdentifierAcne` | Full | `healthkit-symptom-acne` |  |  |
| `HKCategoryTypeIdentifierAppetiteChanges` | Full | `healthkit-symptom-appetite-changes` |  |  |
| `HKCategoryTypeIdentifierAppleStandHour` | Full | `healthkit-apple-stand-hour` |  |  |
| `HKCategoryTypeIdentifierAppleWalkingSteadinessEvent` | Full | `healthkit-walking-steadiness-notification` |  |  |
| `HKCategoryTypeIdentifierAudioExposureEvent` | Full | `healthkit-environmental-audio-exposure-notification` |  |  |
| `HKCategoryTypeIdentifierBladderIncontinence` | Full | `healthkit-bladder-incontinence` |  |  |
| `HKCategoryTypeIdentifierBleedingAfterMenopause` | Full | `healthkit-bleeding-after-menopause` |  |  |
| `HKCategoryTypeIdentifierBleedingAfterPregnancy` | Full | `healthkit-bleeding-after-pregnancy` |  |  |
| `HKCategoryTypeIdentifierBleedingDuringPregnancy` | Full | `healthkit-bleeding-during-pregnancy` |  |  |
| `HKCategoryTypeIdentifierBloating` | Full | `healthkit-symptom-bloating` |  |  |
| `HKCategoryTypeIdentifierBreastPain` | Full | `healthkit-symptom-breast-pain` |  |  |
| `HKCategoryTypeIdentifierCervicalMucusQuality` | Full | `grove-mobile-cervical-mucus-quality` |  |  |
| `HKCategoryTypeIdentifierChestTightnessOrPain` | Full | `healthkit-symptom-chest-tightness-or-pain` |  |  |
| `HKCategoryTypeIdentifierChills` | Full | `healthkit-symptom-chills` |  |  |
| `HKCategoryTypeIdentifierConstipation` | Full | `healthkit-symptom-constipation` |  |  |
| `HKCategoryTypeIdentifierContraceptive` | Full | `healthkit-contraceptive-use` |  |  |
| `HKCategoryTypeIdentifierCoughing` | Full | `healthkit-symptom-coughing` |  |  |
| `HKCategoryTypeIdentifierDiarrhea` | Full | `healthkit-symptom-diarrhea` |  |  |
| `HKCategoryTypeIdentifierDizziness` | Full | `healthkit-symptom-dizziness` |  |  |
| `HKCategoryTypeIdentifierDrySkin` | Full | `healthkit-symptom-dry-skin` |  |  |
| `HKCategoryTypeIdentifierFainting` | Full | `healthkit-symptom-fainting` |  |  |
| `HKCategoryTypeIdentifierFatigue` | Full | `healthkit-symptom-fatigue` |  |  |
| `HKCategoryTypeIdentifierFever` | Full | `healthkit-symptom-fever` |  |  |
| `HKCategoryTypeIdentifierGeneralizedBodyAche` | Full | `healthkit-symptom-generalized-body-ache` |  |  |
| `HKCategoryTypeIdentifierHairLoss` | Full | `healthkit-symptom-hair-loss` |  |  |
| `HKCategoryTypeIdentifierHandwashingEvent` | Full | `healthkit-handwashing-session` |  |  |
| `HKCategoryTypeIdentifierHeadache` | Full | `healthkit-symptom-headache` |  |  |
| `HKCategoryTypeIdentifierHeadphoneAudioExposureEvent` | Full | `healthkit-headphone-audio-exposure-notification` |  |  |
| `HKCategoryTypeIdentifierHeartburn` | Full | `healthkit-symptom-heartburn` |  |  |
| `HKCategoryTypeIdentifierHighHeartRateEvent` | Full | `healthkit-high-heart-rate-notification` |  |  |
| `HKCategoryTypeIdentifierHotFlashes` | Full | `healthkit-symptom-hot-flashes` |  |  |
| `HKCategoryTypeIdentifierHypertensionEvent` | Full | `healthkit-hypertension-notification` |  |  |
| `HKCategoryTypeIdentifierInfrequentMenstrualCycles` | Full | `healthkit-infrequent-menstrual-cycles` |  |  |
| `HKCategoryTypeIdentifierIntermenstrualBleeding` | Full | `grove-mobile-intermenstrual-bleeding` |  |  |
| `HKCategoryTypeIdentifierIrregularHeartRhythmEvent` | Full | `healthkit-irregular-heart-rhythm-notification` |  |  |
| `HKCategoryTypeIdentifierIrregularMenstrualCycles` | Full | `healthkit-irregular-menstrual-cycles` |  |  |
| `HKCategoryTypeIdentifierLactation` | Full | `healthkit-lactation-status` |  |  |
| `HKCategoryTypeIdentifierLossOfSmell` | Full | `healthkit-symptom-loss-of-smell` |  |  |
| `HKCategoryTypeIdentifierLossOfTaste` | Full | `healthkit-symptom-loss-of-taste` |  |  |
| `HKCategoryTypeIdentifierLowCardioFitnessEvent` | Full | `healthkit-low-cardio-fitness-notification` |  |  |
| `HKCategoryTypeIdentifierLowHeartRateEvent` | Full | `healthkit-low-heart-rate-notification` |  |  |
| `HKCategoryTypeIdentifierLowerBackPain` | Full | `healthkit-symptom-lower-back-pain` |  |  |
| `HKCategoryTypeIdentifierMemoryLapse` | Full | `healthkit-symptom-memory-lapse` |  |  |
| `HKCategoryTypeIdentifierMenopausalState` | Full | `healthkit-menopausal-state` |  |  |
| `HKCategoryTypeIdentifierMenstrualFlow` | Full | `grove-mobile-menstruation-flow` |  |  |
| `HKCategoryTypeIdentifierMindfulSession` | Full | `grove-mobile-mindfulness-session` |  |  |
| `HKCategoryTypeIdentifierMoodChanges` | Full | `healthkit-symptom-mood-changes` |  |  |
| `HKCategoryTypeIdentifierNausea` | Full | `healthkit-symptom-nausea` |  |  |
| `HKCategoryTypeIdentifierNightSweats` | Full | `healthkit-symptom-night-sweats` |  |  |
| `HKCategoryTypeIdentifierOvulationTestResult` | Full | `grove-mobile-ovulation-test-result` |  |  |
| `HKCategoryTypeIdentifierPelvicPain` | Full | `healthkit-symptom-pelvic-pain` |  |  |
| `HKCategoryTypeIdentifierPersistentIntermenstrualBleeding` | Full | `healthkit-persistent-intermenstrual-bleeding` |  |  |
| `HKCategoryTypeIdentifierPregnancy` | Full | `healthkit-pregnancy-status` |  |  |
| `HKCategoryTypeIdentifierPregnancyTestResult` | Full | `healthkit-pregnancy-test-result` |  |  |
| `HKCategoryTypeIdentifierProgesteroneTestResult` | Full | `healthkit-progesterone-test-result` |  |  |
| `HKCategoryTypeIdentifierProlongedMenstrualPeriods` | Full | `healthkit-prolonged-menstrual-periods` |  |  |
| `HKCategoryTypeIdentifierRapidPoundingOrFlutteringHeartbeat` | Full | `healthkit-symptom-rapid-pounding-or-fluttering-heartbeat` |  |  |
| `HKCategoryTypeIdentifierRunnyNose` | Full | `healthkit-symptom-runny-nose` |  |  |
| `HKCategoryTypeIdentifierSexualActivity` | Full | `grove-mobile-sexual-activity` |  |  |
| `HKCategoryTypeIdentifierShortnessOfBreath` | Full | `healthkit-symptom-shortness-of-breath` |  |  |
| `HKCategoryTypeIdentifierSinusCongestion` | Full | `healthkit-symptom-sinus-congestion` |  |  |
| `HKCategoryTypeIdentifierSkippedHeartbeat` | Full | `healthkit-symptom-skipped-heartbeat` |  |  |
| `HKCategoryTypeIdentifierSleepAnalysis` | Full | `grove-mobile-sleep-stage` |  |  |
| `HKCategoryTypeIdentifierSleepApneaEvent` | Full | `healthkit-sleep-apnea-notification` |  |  |
| `HKCategoryTypeIdentifierSleepChanges` | Full | `healthkit-symptom-sleep-changes` |  |  |
| `HKCategoryTypeIdentifierSoreThroat` | Full | `healthkit-symptom-sore-throat` |  |  |
| `HKCategoryTypeIdentifierToothbrushingEvent` | Full | `healthkit-toothbrushing-session` |  |  |
| `HKCategoryTypeIdentifierVaginalDryness` | Full | `healthkit-vaginal-dryness` |  |  |
| `HKCategoryTypeIdentifierVomiting` | Full | `healthkit-symptom-vomiting` |  |  |
| `HKCategoryTypeIdentifierWheezing` | Full | `healthkit-symptom-wheezing` |  |  |
| `HKCharacteristicTypeIdentifierActivityMoveMode` | Intentionally unsupported |  |  |  |
| `HKCharacteristicTypeIdentifierBiologicalSex` | Not collected |  | [Trove #148](https://github.com/SchmiedmayerLab/Trove/issues/148) | A characteristic describes the account, not a sample; the pinned Grove converter does not convert it. |
| `HKCharacteristicTypeIdentifierBloodType` | Not collected |  | [Trove #148](https://github.com/SchmiedmayerLab/Trove/issues/148) | A characteristic describes the account, not a sample; the pinned Grove converter does not convert it. |
| `HKCharacteristicTypeIdentifierDateOfBirth` | Not collected |  | [Trove #148](https://github.com/SchmiedmayerLab/Trove/issues/148) | A characteristic describes the account, not a sample; the pinned Grove converter does not convert it. |
| `HKCharacteristicTypeIdentifierFitzpatrickSkinType` | Not collected |  | [Trove #148](https://github.com/SchmiedmayerLab/Trove/issues/148) | A characteristic describes the account, not a sample; the pinned Grove converter does not convert it. |
| `HKCharacteristicTypeIdentifierWheelchairUse` | Not collected |  | [Trove #148](https://github.com/SchmiedmayerLab/Trove/issues/148) | A characteristic describes the account, not a sample; the pinned Grove converter does not convert it. |
| `HKClinicalTypeIdentifierAllergyRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierClinicalNoteRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierConditionRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierCoverageRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierImmunizationRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierLabResultRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierMedicationRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierProcedureRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKClinicalTypeIdentifierVitalSignRecord` | Full | `healthkit-clinical-record-document` |  |  |
| `HKCorrelationTypeIdentifierBloodPressure` | Full | `grove-mobile-blood-pressure` |  |  |
| `HKCorrelationTypeIdentifierFood` | Full | `healthkit-food-correlation` |  |  |
| `HKDataTypeIdentifierAudiogram` | Full | `healthkit-audiogram-panel` |  |  |
| `HKDataTypeIdentifierElectrocardiogram` | Full | `healthkit-ecg-observation` |  |  |
| `HKDataTypeIdentifierHeartbeatSeries` | Full | `healthkit-recording-document` |  |  |
| `HKDataTypeStateOfMind` | Full | `healthkit-state-of-mind` |  |  |
| `HKDataTypeUserAnnotatedMedicationConcept` | Blocked |  | [Grove #209](https://github.com/SchmiedmayerLab/Grove/issues/209) | The pinned Grove HealthKit converter has no conversion rule for this type. |
| `HKDocumentTypeIdentifierCDA` | Full | `healthkit-cda-document` |  |  |
| `HKMedicationDoseEventTypeIdentifierMedicationDoseEvent` | Blocked |  | [Grove #209](https://github.com/SchmiedmayerLab/Grove/issues/209) | The pinned Grove HealthKit converter has no conversion rule for this type. |
| `HKQuantityTypeIdentifierActiveEnergyBurned` | Full | `grove-mobile-active-energy` |  |  |
| `HKQuantityTypeIdentifierAppleExerciseTime` | Full | `healthkit-apple-exercise-time` |  |  |
| `HKQuantityTypeIdentifierAppleMoveTime` | Full | `healthkit-apple-move-time` |  |  |
| `HKQuantityTypeIdentifierAppleSleepingBreathingDisturbances` | Full | `healthkit-sleeping-breathing-disturbances` |  |  |
| `HKQuantityTypeIdentifierAppleSleepingWristTemperature` | Full | `grove-mobile-skin-temperature` |  |  |
| `HKQuantityTypeIdentifierAppleStandTime` | Full | `healthkit-apple-stand-time` |  |  |
| `HKQuantityTypeIdentifierAppleWalkingSteadiness` | Full | `healthkit-walking-steadiness` |  |  |
| `HKQuantityTypeIdentifierAtrialFibrillationBurden` | Full | `healthkit-atrial-fibrillation-burden` |  |  |
| `HKQuantityTypeIdentifierBasalBodyTemperature` | Full | `grove-mobile-basal-body-temperature` |  |  |
| `HKQuantityTypeIdentifierBasalEnergyBurned` | Full | `grove-mobile-basal-energy` |  |  |
| `HKQuantityTypeIdentifierBloodAlcoholContent` | Full | `healthkit-blood-alcohol-content` |  |  |
| `HKQuantityTypeIdentifierBloodGlucose` | Full | `grove-mobile-blood-glucose-unspecified-specimen` |  |  |
| `HKQuantityTypeIdentifierBloodPressureDiastolic` | Intentionally unsupported |  |  |  |
| `HKQuantityTypeIdentifierBloodPressureSystolic` | Intentionally unsupported |  |  |  |
| `HKQuantityTypeIdentifierBodyFatPercentage` | Full | `grove-mobile-body-fat-percentage` |  |  |
| `HKQuantityTypeIdentifierBodyMass` | Full | `grove-mobile-body-weight` |  |  |
| `HKQuantityTypeIdentifierBodyMassIndex` | Full | `bmi` |  |  |
| `HKQuantityTypeIdentifierBodyTemperature` | Full | `grove-mobile-body-temperature` |  |  |
| `HKQuantityTypeIdentifierCrossCountrySkiingSpeed` | Full | `grove-mobile-speed` |  |  |
| `HKQuantityTypeIdentifierCyclingCadence` | Full | `grove-mobile-cycling-cadence` |  |  |
| `HKQuantityTypeIdentifierCyclingFunctionalThresholdPower` | Full | `healthkit-cycling-functional-threshold-power` |  |  |
| `HKQuantityTypeIdentifierCyclingPower` | Full | `grove-mobile-power` |  |  |
| `HKQuantityTypeIdentifierCyclingSpeed` | Full | `grove-mobile-speed` |  |  |
| `HKQuantityTypeIdentifierDietaryBiotin` | Full | `grove-mobile-dietary-biotin` |  |  |
| `HKQuantityTypeIdentifierDietaryCaffeine` | Full | `grove-mobile-dietary-caffeine` |  |  |
| `HKQuantityTypeIdentifierDietaryCalcium` | Full | `grove-mobile-dietary-calcium` |  |  |
| `HKQuantityTypeIdentifierDietaryCarbohydrates` | Full | `grove-mobile-dietary-carbohydrates` |  |  |
| `HKQuantityTypeIdentifierDietaryChloride` | Full | `grove-mobile-dietary-chloride` |  |  |
| `HKQuantityTypeIdentifierDietaryCholesterol` | Full | `grove-mobile-dietary-cholesterol` |  |  |
| `HKQuantityTypeIdentifierDietaryChromium` | Full | `grove-mobile-dietary-chromium` |  |  |
| `HKQuantityTypeIdentifierDietaryCopper` | Full | `grove-mobile-dietary-copper` |  |  |
| `HKQuantityTypeIdentifierDietaryEnergyConsumed` | Full | `grove-mobile-dietary-energy` |  |  |
| `HKQuantityTypeIdentifierDietaryFatMonounsaturated` | Full | `grove-mobile-dietary-fat-monounsaturated` |  |  |
| `HKQuantityTypeIdentifierDietaryFatPolyunsaturated` | Full | `grove-mobile-dietary-fat-polyunsaturated` |  |  |
| `HKQuantityTypeIdentifierDietaryFatSaturated` | Full | `grove-mobile-dietary-fat-saturated` |  |  |
| `HKQuantityTypeIdentifierDietaryFatTotal` | Full | `grove-mobile-dietary-fat-total` |  |  |
| `HKQuantityTypeIdentifierDietaryFiber` | Full | `grove-mobile-dietary-fiber` |  |  |
| `HKQuantityTypeIdentifierDietaryFolate` | Full | `grove-mobile-dietary-folate` |  |  |
| `HKQuantityTypeIdentifierDietaryIodine` | Full | `grove-mobile-dietary-iodine` |  |  |
| `HKQuantityTypeIdentifierDietaryIron` | Full | `grove-mobile-dietary-iron` |  |  |
| `HKQuantityTypeIdentifierDietaryMagnesium` | Full | `grove-mobile-dietary-magnesium` |  |  |
| `HKQuantityTypeIdentifierDietaryManganese` | Full | `grove-mobile-dietary-manganese` |  |  |
| `HKQuantityTypeIdentifierDietaryMolybdenum` | Full | `grove-mobile-dietary-molybdenum` |  |  |
| `HKQuantityTypeIdentifierDietaryNiacin` | Full | `grove-mobile-dietary-niacin` |  |  |
| `HKQuantityTypeIdentifierDietaryPantothenicAcid` | Full | `grove-mobile-dietary-pantothenic-acid` |  |  |
| `HKQuantityTypeIdentifierDietaryPhosphorus` | Full | `grove-mobile-dietary-phosphorus` |  |  |
| `HKQuantityTypeIdentifierDietaryPotassium` | Full | `grove-mobile-dietary-potassium` |  |  |
| `HKQuantityTypeIdentifierDietaryProtein` | Full | `grove-mobile-dietary-protein` |  |  |
| `HKQuantityTypeIdentifierDietaryRiboflavin` | Full | `grove-mobile-dietary-riboflavin` |  |  |
| `HKQuantityTypeIdentifierDietarySelenium` | Full | `grove-mobile-dietary-selenium` |  |  |
| `HKQuantityTypeIdentifierDietarySodium` | Full | `grove-mobile-dietary-sodium` |  |  |
| `HKQuantityTypeIdentifierDietarySugar` | Full | `grove-mobile-dietary-sugar` |  |  |
| `HKQuantityTypeIdentifierDietaryThiamin` | Full | `grove-mobile-dietary-thiamin` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminA` | Full | `grove-mobile-dietary-vitamin-a` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminB12` | Full | `grove-mobile-dietary-vitamin-b12` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminB6` | Full | `grove-mobile-dietary-vitamin-b6` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminC` | Full | `grove-mobile-dietary-vitamin-c` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminD` | Full | `grove-mobile-dietary-vitamin-d` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminE` | Full | `grove-mobile-dietary-vitamin-e` |  |  |
| `HKQuantityTypeIdentifierDietaryVitaminK` | Full | `grove-mobile-dietary-vitamin-k` |  |  |
| `HKQuantityTypeIdentifierDietaryWater` | Full | `grove-mobile-fluid-intake` |  |  |
| `HKQuantityTypeIdentifierDietaryZinc` | Full | `grove-mobile-dietary-zinc` |  |  |
| `HKQuantityTypeIdentifierDistanceCrossCountrySkiing` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceCycling` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceDownhillSnowSports` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistancePaddleSports` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceRowing` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceSkatingSports` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceSwimming` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceWalkingRunning` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierDistanceWheelchair` | Full | `grove-mobile-distance` |  |  |
| `HKQuantityTypeIdentifierElectrodermalActivity` | Full | `grove-mobile-electrodermal-activity` |  |  |
| `HKQuantityTypeIdentifierEnvironmentalAudioExposure` | Full | `healthkit-environmental-audio-exposure` |  |  |
| `HKQuantityTypeIdentifierEnvironmentalSoundReduction` | Full | `healthkit-environmental-sound-reduction` |  |  |
| `HKQuantityTypeIdentifierEstimatedWorkoutEffortScore` | Full | `healthkit-workout-effort-score` |  |  |
| `HKQuantityTypeIdentifierFlightsClimbed` | Full | `grove-mobile-flights-climbed` |  |  |
| `HKQuantityTypeIdentifierForcedExpiratoryVolume1` | Full | `healthkit-forced-expiratory-volume-1` |  |  |
| `HKQuantityTypeIdentifierForcedVitalCapacity` | Full | `healthkit-forced-vital-capacity` |  |  |
| `HKQuantityTypeIdentifierHeadphoneAudioExposure` | Full | `healthkit-headphone-audio-exposure` |  |  |
| `HKQuantityTypeIdentifierHeartRate` | Full | `grove-mobile-heart-rate` |  |  |
| `HKQuantityTypeIdentifierHeartRateRecoveryOneMinute` | Full | `healthkit-heart-rate-recovery-one-minute` |  |  |
| `HKQuantityTypeIdentifierHeartRateVariabilityRMSSD` | Full | `grove-mobile-heart-rate-variability-rmssd` |  |  |
| `HKQuantityTypeIdentifierHeartRateVariabilitySDNN` | Full | `grove-mobile-heart-rate-variability-sdnn` |  |  |
| `HKQuantityTypeIdentifierHeight` | Full | `grove-mobile-body-height` |  |  |
| `HKQuantityTypeIdentifierInhalerUsage` | Full | `healthkit-inhaler-usage` |  |  |
| `HKQuantityTypeIdentifierInsulinDelivery` | Full | `healthkit-insulin-delivery` |  |  |
| `HKQuantityTypeIdentifierLeanBodyMass` | Full | `grove-mobile-lean-body-mass` |  |  |
| `HKQuantityTypeIdentifierNikeFuel` | Intentionally unsupported |  |  |  |
| `HKQuantityTypeIdentifierNumberOfAlcoholicBeverages` | Full | `healthkit-number-of-alcoholic-beverages` |  |  |
| `HKQuantityTypeIdentifierNumberOfTimesFallen` | Full | `healthkit-number-of-times-fallen` |  |  |
| `HKQuantityTypeIdentifierOxygenSaturation` | Full | `grove-mobile-oxygen-saturation` |  |  |
| `HKQuantityTypeIdentifierPaddleSportsSpeed` | Full | `grove-mobile-speed` |  |  |
| `HKQuantityTypeIdentifierPeakExpiratoryFlowRate` | Full | `healthkit-peak-expiratory-flow-rate` |  |  |
| `HKQuantityTypeIdentifierPeripheralPerfusionIndex` | Full | `healthkit-peripheral-perfusion-index` |  |  |
| `HKQuantityTypeIdentifierPhysicalEffort` | Full | `healthkit-physical-effort` |  |  |
| `HKQuantityTypeIdentifierPushCount` | Full | `grove-mobile-wheelchair-push-count` |  |  |
| `HKQuantityTypeIdentifierRespiratoryRate` | Full | `grove-mobile-respiratory-rate` |  |  |
| `HKQuantityTypeIdentifierRestingHeartRate` | Full | `grove-mobile-resting-heart-rate` |  |  |
| `HKQuantityTypeIdentifierRowingSpeed` | Full | `grove-mobile-speed` |  |  |
| `HKQuantityTypeIdentifierRunningGroundContactTime` | Full | `healthkit-running-ground-contact-time` |  |  |
| `HKQuantityTypeIdentifierRunningPower` | Full | `grove-mobile-power` |  |  |
| `HKQuantityTypeIdentifierRunningSpeed` | Full | `grove-mobile-speed` |  |  |
| `HKQuantityTypeIdentifierRunningStrideLength` | Full | `healthkit-running-stride-length` |  |  |
| `HKQuantityTypeIdentifierRunningVerticalOscillation` | Full | `healthkit-running-vertical-oscillation` |  |  |
| `HKQuantityTypeIdentifierSixMinuteWalkTestDistance` | Full | `healthkit-six-minute-walk-test-distance` |  |  |
| `HKQuantityTypeIdentifierStairAscentSpeed` | Full | `healthkit-stair-ascent-speed` |  |  |
| `HKQuantityTypeIdentifierStairDescentSpeed` | Full | `healthkit-stair-descent-speed` |  |  |
| `HKQuantityTypeIdentifierStepCount` | Full | `grove-mobile-step-count` |  |  |
| `HKQuantityTypeIdentifierSwimmingStrokeCount` | Full | `healthkit-swimming-stroke-count` |  |  |
| `HKQuantityTypeIdentifierTimeInDaylight` | Full | `healthkit-time-in-daylight` |  |  |
| `HKQuantityTypeIdentifierUVExposure` | Full | `healthkit-uv-exposure` |  |  |
| `HKQuantityTypeIdentifierUnderwaterDepth` | Full | `healthkit-underwater-depth` |  |  |
| `HKQuantityTypeIdentifierVO2Max` | Full | `grove-mobile-vo2-max` |  |  |
| `HKQuantityTypeIdentifierWaistCircumference` | Full | `healthkit-waist-circumference` |  |  |
| `HKQuantityTypeIdentifierWalkingAsymmetryPercentage` | Full | `healthkit-walking-asymmetry` |  |  |
| `HKQuantityTypeIdentifierWalkingDoubleSupportPercentage` | Full | `healthkit-walking-double-support` |  |  |
| `HKQuantityTypeIdentifierWalkingHeartRateAverage` | Full | `healthkit-walking-heart-rate-average` |  |  |
| `HKQuantityTypeIdentifierWalkingSpeed` | Full | `healthkit-walking-speed` |  |  |
| `HKQuantityTypeIdentifierWalkingStepLength` | Full | `healthkit-walking-step-length` |  |  |
| `HKQuantityTypeIdentifierWaterTemperature` | Full | `healthkit-water-temperature` |  |  |
| `HKQuantityTypeIdentifierWorkoutEffortScore` | Full | `healthkit-workout-effort-score` |  |  |
| `HKScoredAssessmentTypeIdentifierGAD7` | Full | `healthkit-gad7-assessment` |  |  |
| `HKScoredAssessmentTypeIdentifierPHQ9` | Full | `healthkit-phq9-assessment` |  |  |
| `HKVisionPrescriptionTypeIdentifier` | Blocked |  | [Grove #209](https://github.com/SchmiedmayerLab/Grove/issues/209) | The pinned Grove HealthKit converter has no conversion rule for this type. |
| `HKWorkoutRouteTypeIdentifier` | Full | `grove-mobile-workout` |  |  |
| `HKWorkoutTypeIdentifier` | Full | `grove-mobile-workout` |  |  |

## SensorKit

- **Acquisition:** The participant app fetches each accepted sensor with an anchored SensorKit fetch per sensor and device and converts the batches with the Grove SensorKit converter.
- **Permission:** SensorKit authorization for the sensor, which requires the SensorKit research entitlement.
- **Custody and export:** The server validates each record, stores it once and grants it to each study whose accepted requirement selects it. Researchers read records through study data pages and frozen exports, and original recordings and documents through recording downloads.
- **Known losses:** A batch the converter refuses stops the sensor's stream before the batch.
- **Evidence:** `SensorKitCollectionCapabilityTests`, `SensorKitHybridAcquisitionTests`, `SensorKitRecordingAcquisitionTests`, `SensorKitSliceSelectionTests`, `FHIRSensorKitObservationTests`, `FHIRSensorKitRecordingTests`.

| Source | Coverage | Collected outputs | Owner | Detail |
| --- | --- | --- | --- | --- |
| `SRSensor.accelerometer` | Full | `sensorkit-accelerometer-observation`, `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.acousticSettings` | Not admitted |  |  | SensorKit offers this sensor from iOS 26.0. |
| `SRSensor.ambientLightSensor` | Full | `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.ambientPressure` | Full | `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 15.4. |
| `SRSensor.deviceUsageReport` | Full | `sensorkit-device-usage-observation`, `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.electrocardiogram` | Full | `sensorkit-ecg-observation`, `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 17.4. |
| `SRSensor.faceMetrics` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 17.0. |
| `SRSensor.headphoneMotion` | Full | `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 27.0. |
| `SRSensor.headphoneSettings` | Full | `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 27.0. |
| `SRSensor.heartRate` | Full | `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 17.0. |
| `SRSensor.keyboardMetrics` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.mediaEvents` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 16.4. |
| `SRSensor.messagesUsageReport` | Partial | `sensorkit-messages-usage-observation` | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | Trove collects the structured observation but not the sensor recording document. SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.odometer` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 17.0. |
| `SRSensor.onWristState` | Partial | `sensorkit-on-wrist-observation` | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | Trove collects the structured observation but not the sensor recording document. SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.pedometerData` | Full | `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.phoneUsageReport` | Partial | `sensorkit-phone-usage-observation` | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | Trove collects the structured observation but not the sensor recording document. SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.photoplethysmogram` | Full | `sensorkit-ppg-observation`, `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 17.4. |
| `SRSensor.rotationRate` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.siriSpeechMetrics` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 15.0. |
| `SRSensor.sleepSessions` | Full | `sensorkit-sleep-session-observation` |  | SensorKit offers this sensor from iOS 26.0. |
| `SRSensor.telephonySpeechMetrics` | Not collected |  | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | SensorKit offers this sensor from iOS 15.0. |
| `SRSensor.visits` | Partial | `sensorkit-visit-observation` | [Trove #158](https://github.com/SchmiedmayerLab/Trove/issues/158) | Trove collects the structured observation but not the sensor recording document. SensorKit offers this sensor from iOS 14.0. |
| `SRSensor.wristTemperature` | Full | `sensorkit-wrist-temperature-observation`, `sensorkit-recording-document` |  | SensorKit offers this sensor from iOS 17.0. |

## Connected providers

- **Acquisition:** The server fetches the approved sources of each connected account with stored checkpoints, as [Provider Collection](Provider-Collection.md) describes.
- **Permission:** The participant's authorization of the provider account, limited to the registration's approved scopes and source tokens.
- **Custody and export:** The server validates each record, stores it once and grants it to each study whose accepted requirement selects it. Researchers read records through study data pages and frozen exports, and original recordings and documents through recording downloads.
- **Known losses:** A consented measure group the converter cannot carry is kept as an omission with Grove's reasons while the page continues.
- **Evidence:** `ProviderRegistrationTests`, `ProviderIngestionTests`, `ProviderWorkerTests`, `ProviderFixtureAdmissionTests`, `ProviderOmissionTests`.

| Source | Coverage | Collected outputs | Owner | Detail |
| --- | --- | --- | --- | --- |
| google-health-api `steps` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `distance` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `active-energy-burned` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `weight` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `body-fat` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `height` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `vo2-max` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `daily-oxygen-saturation` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `heart-rate-variability` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `daily-resting-heart-rate` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `daily-respiratory-rate` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `blood-glucose` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `core-body-temperature` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `floors` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `basal-energy-burned` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `sleep` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `exercise` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| google-health-api `heart-rate` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `daily_activity` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `sleep` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `daily_spo2` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `workout` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `vO2_max` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `daily_cardiovascular_age` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `daily_readiness` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| oura `heartrate` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getmeas:1` | Full | `grove-mobile-body-weight` |  | The server fetches this source for approved registrations. |
| withings `getmeas:4` | Full | `grove-mobile-body-height` |  | The server fetches this source for approved registrations. |
| withings `getmeas:6` | Full | `grove-mobile-body-fat-percentage` |  | The server fetches this source for approved registrations. |
| withings `getmeas:9` | Full | `grove-mobile-blood-pressure` |  | Collected only inside `getmeas:9+10`; the pinned Grove provider converter refuses this value alone. |
| withings `getmeas:10` | Full | `grove-mobile-blood-pressure` |  | Collected only inside `getmeas:9+10`; the pinned Grove provider converter refuses this value alone. |
| withings `getmeas:11` | Full | `grove-mobile-heart-rate` |  | The server fetches this source for approved registrations. |
| withings `getmeas:54` | Full | `grove-mobile-oxygen-saturation` |  | The server fetches this source for approved registrations. |
| withings `getmeas:71` | Full | `grove-mobile-body-temperature` |  | The server fetches this source for approved registrations. |
| withings `getmeas:123` | Full | `grove-mobile-vo2-max` |  | The server fetches this source for approved registrations. |
| withings `getmeas:155` | Full | `withings-vascular-age` |  | The server fetches this source for approved registrations. |
| withings `getactivity:steps` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getactivity:distance` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getactivity:calories` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getsummary:deepsleepduration` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getsummary:remsleepduration` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getsummary:lightsleepduration` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getsummary:wakeupduration` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getsummary:hr_average` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getsummary:rr_average` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getworkouts:interval` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `activityIntraday` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `sleepIntraday` | Not collected |  | [Trove #63](https://github.com/SchmiedmayerLab/Trove/issues/63) | Grove converts this source; the server has no acquisition client for it. |
| withings `getmeas:5` | Full | `grove-mobile-lean-body-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:8` | Full | `withings-body-fat-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:73` | Full | `grove-mobile-skin-temperature` |  | The server fetches this source for approved registrations. |
| withings `getmeas:76` | Full | `withings-muscle-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:77` | Full | `grove-mobile-body-water-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:88` | Full | `grove-mobile-bone-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:91` | Full | `withings-pulse-wave-velocity` |  | The server fetches this source for approved registrations. |
| withings `getmeas:130` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter requires source evidence that this row lacks. |
| withings `getmeas:135` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter requires source evidence that this row lacks. |
| withings `getmeas:136` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter requires source evidence that this row lacks. |
| withings `getmeas:137` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter requires source evidence that this row lacks. |
| withings `getmeas:138` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter requires source evidence that this row lacks. |
| withings `getmeas:139` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter requires source evidence that this row lacks. |
| withings `getmeas:167` | Full | `withings-nerve-health-score` |  | The server fetches this source for approved registrations. |
| withings `getmeas:168` | Full | `withings-extracellular-water-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:169` | Full | `withings-intracellular-water-mass` |  | The server fetches this source for approved registrations. |
| withings `getmeas:170` | Full | `withings-visceral-fat-index` |  | The server fetches this source for approved registrations. |
| withings `getmeas:174` | Intentionally unsupported |  |  | Guide status `intentionally-unsupported`. |
| withings `getmeas:175` | Intentionally unsupported |  |  | Guide status `intentionally-unsupported`. |
| withings `getmeas:196` | Blocked |  | [Grove #86](https://github.com/SchmiedmayerLab/Grove/issues/86) | The pinned Grove provider converter does not convert this source. |
| withings `getmeas:9+10` | Full | `grove-mobile-blood-pressure` |  | The server fetches this source for approved registrations. |
