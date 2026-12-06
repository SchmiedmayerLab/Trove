//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Crypto
import Foundation
import GroveFHIRContract
import GroveProviderFHIR
import Testing
@testable import TroveServer


/// Every advertised structured provider source, converted by the pinned Grove converters under a non-example
/// identity root and admitted by the pinned validator before projection.
struct ProviderFixtureAdmissionTests {
    private static let date = Date(timeIntervalSince1970: 1_700_000_000)
    private static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["TROVE_TEST_VALIDATOR_ASSETS"] != nil, "Requires the isolated pinned full validator"))
    func officiallyValidatedStructuredProviderFixturesPassReceiverAdmission() async throws {
        try #require(Self.environment["FHIR_VALIDATOR_URL"] != nil && Self.environment["FHIR_VALIDATOR_IDENTITY"] != nil)
        let converted: [ProviderCapabilities.Provider: [ProviderConversionResult]] = try [
            .withings: Self.withings(Self.context(account: true)),
            .oura: Self.oura(Self.context(account: false)),
            .googleHealthAPI: Self.googleHealth(Self.context(account: true))
        ]
        try await TestApp.withApp { app, _ in
            let validator = try FHIRValidationClient(application: app)
            for provider in ProviderCapabilities.Provider.allCases {
                let advertised = ProviderCapabilities.sources(for: provider).filter { $0.conversionSupport == .structured }
                let results = try #require(converted[provider])
                #expect(!advertised.isEmpty)
                #expect(results.map(\.sourceToken).sorted() == advertised.map(\.token).sorted())
                for result in results {
                    try #require(result.omissions.isEmpty)
                    let bytes = try #require(result.record?.json)
                    let identity = try await validator.validate(bytes)
                    #expect(identity == Self.environment["FHIR_VALIDATOR_IDENTITY"], "\(provider.rawValue) \(result.sourceToken)")
                    let event = try FHIRPointProjection.project(validatedBytes: bytes, validatorIdentity: identity)
                    #expect(!event.outputs.isEmpty)
                    #expect(event.outputs.allSatisfy { $0.sourceTypeIdentifier == result.sourceToken })
                    #expect(event.outputs.allSatisfy { $0.sourceRepositoryKind?.rawValue == provider.rawValue })
                }
            }
        }
    }
}


extension ProviderFixtureAdmissionTests {
    /// The provider worker's identity shape under a synthetic, non-example root; example domains fail official validation.
    /// Withings and Google Health records are scoped to a provider account, Oura records to the global provider scope.
    private static func context(account: Bool) throws -> ProviderConversionContext {
        let producer = try ExchangeProducer(
            identityScope: .init(
                root: IdentifierSystem("https://study.trove.test/identity"),
                keyID: "provider-fixture",
                epoch: KeyEpoch(1),
                key: SymmetricKey(data: Data(repeating: 0x43, count: 32))
            ),
            subject: .logical(.init(system: IdentifierSystem("https://study.trove.test/participant"), value: "one")),
            application: .init(name: "Trove", bundleIdentifier: "org.example.Trove", version: "1"),
            host: .init(operatingSystemName: "Linux", operatingSystemVersion: "6")
        )
        let scope: ProviderConversionContext.Scope = try account
            ? .account(.init(system: IdentifierSystem("https://study.trove.test/provider-account"), value: "account-one"))
            : .global(.init(system: IdentifierSystem("https://study.trove.test/provider-global"), value: "global"))
        return try .init(
            producer: producer,
            scope: scope,
            instant: date.addingTimeInterval(60),
            sourceTimeZone: #require(TimeZone(secondsFromGMT: 0))
        )
    }

    private static func timestamp(_ date: Date) throws -> ProviderTimestamp {
        try ProviderTimestamp(date.formatted(.iso8601))
    }

    private static func interval(hours: Double) throws -> ProviderInterval {
        try ProviderInterval(start: timestamp(date.addingTimeInterval(-hours * 3_600)), end: timestamp(date))
    }

    private static func day(_ context: ProviderConversionContext) throws -> ProviderCivilDay {
        try ProviderCivilDay(year: 2023, month: 11, day: 13, timeZone: context.sourceTimeZone)
    }

    private static func withings(_ context: ProviderConversionContext) throws -> [ProviderConversionResult] {
        let types = [1, 4, 5, 6, 8, 11, 54, 71, 73, 76, 77, 88, 91, 123, 155, 167, 168, 169, 170]
        let measures = types.map { WithingsMeasureGroup.Measure(type: $0, value: 50, unit: 0) }
            + [.init(type: 9, value: 80, unit: 0), .init(type: 10, value: 120, unit: 0)]
        var results = try ProviderFHIRConverter.convert(WithingsMeasureGroup(id: "group", date: date, measures: measures), context: context)
        var activity = WithingsSummary.Activity()
        activity.steps = 1_000
        activity.distance = 750
        activity.calories = 100
        results += try ProviderFHIRConverter.convert(WithingsSummary.activity(id: "activity", day: day(context), values: activity), context: context)
        var sleep = WithingsSummary.Sleep()
        sleep.deepSleepDuration = 3_600
        sleep.remSleepDuration = 7_200
        sleep.lightSleepDuration = 14_400
        sleep.wakeupDuration = 3_600
        sleep.averageHeartRate = 60
        sleep.averageRespiratoryRate = 15
        let night = DateInterval(start: date.addingTimeInterval(-28_800), end: date)
        results += try ProviderFHIRConverter.convert(WithingsSummary.sleep(id: "sleep", interval: night, values: sleep), context: context)
        results += try ProviderFHIRConverter.convert(
            WithingsSummary.workout(id: "workout", interval: night, activity: #require(.init(rawValue: "walking"))), context: context
        )
        return results
    }

    private static func oura(_ context: ProviderConversionContext) throws -> [ProviderConversionResult] {
        var activity = OuraActivityRecord(id: "activity", day: try day(context))
        activity.steps = 1_000
        activity.activeCalories = 100
        activity.equivalentWalkingDistance = 750
        var sleep = OuraSleepRecord(id: "sleep", bedtime: try interval(hours: 8))
        sleep.totalSleepDuration = 25_200
        sleep.deepSleepDuration = 3_600
        sleep.remSleepDuration = 7_200
        sleep.lightSleepDuration = 14_400
        sleep.awakeTime = 3_600
        sleep.lowestHeartRate = 50
        sleep.averageBreath = 15
        let records: [OuraRecord] = [
            .dailyActivity(activity),
            .sleep(sleep),
            .dailyOxygenSaturation(id: "oxygen", day: try day(context), average: 97),
            .workout(id: "workout", interval: try interval(hours: 1), activity: try #require(.init(rawValue: "walking"))),
            .vo2Max(id: "vo2", timestamp: try timestamp(date), value: 50),
            .cardiovascularAge(id: "age", day: try day(context), years: 40),
            .readiness(id: "readiness", day: try day(context), score: 80)
        ]
        return try records.map { try ProviderFHIRConverter.convert($0, context: context) }
    }

    private static func googleHealth(_ context: ProviderConversionContext) throws -> [ProviderConversionResult] {
        let instant = try timestamp(date)
        let night = try interval(hours: 8)
        let day = try day(context)
        var sleep = GoogleHealthDataPoint.SleepSummary()
        sleep.minutesAsleep = 420
        sleep.deepMinutes = 60
        sleep.remMinutes = 120
        sleep.lightMinutes = 240
        sleep.awakeMinutes = 60
        let values: [GoogleHealthDataPoint.Value] = [
            .steps(count: 100, interval: night),
            .distance(millimeters: 1_250, interval: night),
            .activeEnergy(kilocalories: 25, interval: night),
            .weight(grams: 72_500, timestamp: instant),
            .bodyFat(percentage: 25, timestamp: instant),
            .height(millimeters: 1_750, timestamp: instant),
            .vo2Max(value: 50, timestamp: instant),
            .dailyOxygenSaturation(averagePercentage: 97, day: day),
            .heartRateVariability(timestamp: instant, rmssdMilliseconds: 30, sdnnMilliseconds: 25),
            .dailyRestingHeartRate(beatsPerMinute: 65, day: day),
            .dailyRespiratoryRate(breathsPerMinute: 15, day: day),
            .bloodGlucose(milligramsPerDeciliter: 95, timestamp: instant),
            .coreBodyTemperature(celsius: 37, timestamp: instant),
            .floors(count: 3, interval: night),
            .basalEnergy(kilocalories: 500, interval: night),
            .sleep(interval: night, summary: sleep),
            .exercise(interval: night, activity: try #require(.init(rawValue: "walking")))
        ]
        return try values.map { try ProviderFHIRConverter.convert(GoogleHealthDataPoint(id: "native-one", value: $0), context: context) }
    }
}
