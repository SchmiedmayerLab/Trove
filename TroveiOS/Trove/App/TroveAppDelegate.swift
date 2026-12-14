//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Grove
import GroveAccount
@_spi(Experimental) import GroveHealthKit
import GroveKeychainStorage
import GroveLocalStorage
import GroveNotifications
import GroveSensorKit
import HealthKit
import TroveAPIClient
import TroveHealthKit
import TroveSensorKit
import UIKit


actor TroveStandard: Standard {}


class TroveAppDelegate: GroveNotificationAppDelegate {
    private let healthKit = GroveHealthKit.HealthKit()
    private let healthData = HealthDataModel()
    private let sensorKit = GroveSensorKit.SensorKit()
    private var healthDataRuntime: HealthDataRuntime?
    private var sensorDataRuntime: SensorDataRuntime?
    private let api = TroveAPIModule()
    private let keychain = KeychainStorage()
    private let keycloak = KeycloakAccountService(
        configuration: KeycloakConfiguration(
            issuer: Config.keycloakIssuer,
            clientID: Config.keycloakClientID,
            redirectURI: Config.keycloakRedirectURI
        )
    )
    lazy var collectionRefresh = CollectionRefreshRuntime(
        model: healthData,
        devices: .init(
            requestToken: CollectionRefreshRuntime.Devices.requestSystemToken,
            upload: { [api] token, session in try await api.registerNotificationDevice(token: token, for: session) },
            connectivity: CollectionRefreshRuntime.Devices.systemConnectivity
        ),
        registrationOwner: .init(
            load: { [keycloak] in try keycloak.retainedRegistrationOwner() },
            save: { [keycloak] owner, session in try keycloak.confirmRegistrationOwner(owner, for: session) }
        ),
        restoration: { [keycloak] in keycloak.retainedSessionRestoration }
    )

    override var configuration: Configuration {
        Configuration(standard: TroveStandard()) {
            keychain
            LocalStorage()
            Notifications()
            api
            healthKit
            sensorKit
            healthData
            collectionRefresh
            ProviderConnectionsModel()
            AccountConfiguration(
                service: keycloak,
                storageProvider: TroveAccountStorage(),
                configuration: [
                    .requires(\.userId),
                    .requires(\.name),
                    .requires(\.genderIdentity),
                    .requires(\.dateOfBirth),
                    .requires(\.region),
                    .requires(\.language),
                    .requires(\.phoneNumber),
                    .supports(\.keycloakAccountConsole)
                ]
            )
            BrowseModel()
            EnrollmentModel()
            ConsentModel()
            RevisionOfferModel()
        }
    }

    func application(
        _ application: UIApplication,
        // UIApplicationDelegate defines the optional dictionary.
        // swiftlint:disable:next discouraged_optional_collection
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        startHealthKitRuntime()
        let sensors = SensorDataRuntime(model: healthData, isRestoringSession: { [keycloak] in
            keycloak.retainedSessionRestoration == .pending
        }) {
            GroveSensorKit.SensorKit.isAvailable
                && SensorDataConfiguration.sources.contains { $0.sensor?.authorizationStatus == .authorized }
        }
        sensorDataRuntime = sensors
        sensors.start()
        collectionRefresh.start()
        return true
    }

    override func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping @Sendable (UIBackgroundFetchResult) -> Void
    ) {
        let receipt = collectionRefresh.notificationReceipt(for: userInfo)
        CollectionRefreshRuntime.$receivedNotification.withValue(receipt) {
            super.application(application, didReceiveRemoteNotification: userInfo, fetchCompletionHandler: completionHandler)
        }
    }

    override func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
        collectionRefresh.deviceTokenRegistrationFailed()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        collectionRefresh.registrationOpportunity()
    }

    private func startHealthKitRuntime() {
        guard HKHealthStore.isHealthDataAvailable() else {
            return
        }
        let store = healthKit.healthStore
        let runtime = HealthDataRuntime(model: healthData) { update in
            let types = Set(HealthKitQueryDefinition.Stream.allCases.compactMap { try? HealthKitAcquisition.sampleType(for: $0) })
            return store.startBackgroundObservation(for: types, updateHandler: { _ in await update() }) {
                let lifetime = AsyncStream<Void>.makeStream()
                defer { lifetime.continuation.finish() }
                for await _ in lifetime.stream { }
            }
        }
        healthDataRuntime = runtime
        runtime.start()
    }
}
