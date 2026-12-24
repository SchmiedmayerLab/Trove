//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import Foundation
import GroveNotifications
import TroveAPIClient
import UserNotifications


/// Use one instance across account transitions to serialize changes to the app's notification requests.
@MainActor
final class ParticipantTaskReminders {
    struct Reminder: Equatable, Sendable {
        let identifier: String
        let date: Date
    }

    struct PendingRequest {
        let identifier: String
        let date: Date?
    }

    @MainActor
    protocol NotificationCenter {
        func authorizationStatus() async -> UNAuthorizationStatus
        func requestAuthorization() async throws -> Bool
        func pendingRequests() async -> [PendingRequest]
        func deliveredIdentifiers() async -> [String]
        func removePending(_ identifiers: [String])
        func removeDelivered(_ identifiers: [String])
        func add(_ reminder: Reminder) async throws
    }

    private struct SystemNotificationCenter: NotificationCenter {
        let notifications: Notifications

        func authorizationStatus() async -> UNAuthorizationStatus {
            await notifications.notificationSettings().authorizationStatus
        }

        func requestAuthorization() async throws -> Bool {
            try await notifications.requestNotificationAuthorization(options: [.alert, .sound])
        }

        func pendingRequests() async -> [PendingRequest] {
            await notifications.pendingNotificationRequests().map {
                .init(identifier: $0.identifier, date: ($0.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate())
            }
        }

        func deliveredIdentifiers() async -> [String] {
            await notifications.deliveredNotifications().map(\.request.identifier)
        }

        func removePending(_ identifiers: [String]) {
            guard !identifiers.isEmpty else {
                return
            }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        }

        func removeDelivered(_ identifiers: [String]) {
            guard !identifiers.isEmpty else {
                return
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
        }

        func add(_ reminder: Reminder) async throws {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Trove Reminder")
            content.body = String(localized: "Open Trove to check your tasks.")
            content.threadIdentifier = "trove.tasks"
            content.sound = .default
            // UTC preserves the resolved instant through device time-zone changes and repeated local hours.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let parts = calendar.dateComponents([.timeZone, .year, .month, .day, .hour, .minute, .second], from: reminder.date)
            let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            try await notifications.add(request: UNNotificationRequest(identifier: reminder.identifier, content: content, trigger: trigger))
        }
    }


    nonisolated static let identifierPrefix = "trove.task."
    nonisolated static let maximumScheduled = 48
    private static let systemLimit = Notifications.pendingNotificationsLimit

    private let center: any NotificationCenter
    private let now: () -> Date
    private let gate = JournalGate()
    private var session: KeycloakSessionSnapshot?

    init(center: any NotificationCenter, now: @escaping () -> Date = { .now }) {
        self.center = center
        self.now = now
    }

    convenience init(notifications: Notifications) {
        self.init(center: SystemNotificationCenter(notifications: notifications))
    }

    nonisolated static func plan(
        _ occurrences: [Components.Schemas.ParticipantTaskOccurrence],
        now: Date,
        excluding excludedIDs: Set<String> = []
    ) -> [Reminder] {
        let ordered = candidates(occurrences, excluding: excludedIDs)
            .filter { $0.date > now }
            .sorted { ($0.date, $0.identifier) < ($1.date, $1.identifier) }
        var seen = Set<String>()
        return Array(ordered.filter { seen.insert($0.identifier).inserted }.prefix(maximumScheduled))
    }

    nonisolated private static func isTaskReminder(_ identifier: String) -> Bool {
        identifier.hasPrefix(identifierPrefix)
    }

    nonisolated private static func candidates(
        _ occurrences: [Components.Schemas.ParticipantTaskOccurrence], excluding excludedIDs: Set<String>
    ) -> [Reminder] {
        occurrences.compactMap { occurrence in
            guard occurrence.state == .assigned, occurrence.notification, !excludedIDs.contains(occurrence.id),
                  let date = deliveryDate(for: occurrence), date >= occurrence.opensAt,
                  occurrence.cutoffAt.map({ date < $0 }) ?? true else {
                return nil
            }
            return Reminder(identifier: identifierPrefix + occurrence.id, date: date)
        }
    }

    nonisolated private static func deliveryDate(for occurrence: Components.Schemas.ParticipantTaskOccurrence) -> Date? {
        guard let time = occurrence.reminderTime else {
            // Calendar triggers have whole-second precision.
            return Date(timeIntervalSince1970: occurrence.dueAt.timeIntervalSince1970.rounded(.up))
        }
        let minute = time.minute ?? 0
        let second = time.second ?? 0
        guard let zone = TimeZone(identifier: occurrence.timeZone), (0..<24).contains(time.hour),
              (0..<60).contains(minute), (0..<60).contains(second) else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        // Match the server's occurrence rules at daylight-saving transitions.
        guard let date = calendar.date(
            bySettingHour: time.hour,
            minute: minute,
            second: second,
            of: occurrence.dueAt,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        ), calendar.isDate(date, inSameDayAs: occurrence.dueAt) else {
            return nil
        }
        return date
    }

    /// Reconciles a complete projection for the current account. Exclude locally staged outcomes, and omit
    /// assignments the participant can no longer use. The session callback must validate the initiating session.
    func reconcile(
        _ occurrences: [Components.Schemas.ParticipantTaskOccurrence],
        excluding excludedIDs: Set<String> = [],
        isCurrent: @MainActor () -> Bool
    ) async throws {
        try await gate.withAccess {
            try await reconcileCurrent(occurrences, excluding: excludedIDs, isCurrent: isCurrent)
        }
    }

    /// Clear the outgoing account even if the delivery journal is occupied or the caller was cancelled.
    func synchronizeSession(_ next: KeycloakSessionSnapshot?, isCurrent: @escaping @MainActor () -> Bool) async {
        await Task { @MainActor in
            try? await gate.withAccess {
                guard isCurrent(), session != next || next == nil else {
                    return
                }
                await removeTaskRequests()
                if isCurrent() { session = next }
            }
        }.value
    }

    func removeAll() async {
        await Task { @MainActor in
            try? await gate.withAccess { await removeTaskRequests() }
        }.value
    }

    private func removeTaskRequests() async {
        let pending = await center.pendingRequests()
        center.removePending(pending.map(\.identifier).filter(Self.isTaskReminder))
        let delivered = await center.deliveredIdentifiers()
        center.removeDelivered(delivered.filter(Self.isTaskReminder))
    }

    /// Call from the permission flow. Reconcile again after permission is granted.
    func requestAuthorization(isCurrent: @MainActor () -> Bool) async throws -> Bool {
        guard !Task.isCancelled, isCurrent() else {
            return false
        }
        let status = await center.authorizationStatus()
        guard !Task.isCancelled, isCurrent() else {
            return false
        }
        guard status == .notDetermined else {
            return status == .authorized || status == .provisional
        }
        let granted = try await center.requestAuthorization()
        return granted && !Task.isCancelled && isCurrent()
    }

    private func reconcileCurrent(
        _ occurrences: [Components.Schemas.ParticipantTaskOccurrence],
        excluding excludedIDs: Set<String>,
        isCurrent: @MainActor () -> Bool
    ) async throws {
        guard !Task.isCancelled, isCurrent() else {
            return
        }
        let authorization = await center.authorizationStatus()
        guard !Task.isCancelled, isCurrent() else {
            return
        }
        let pending = await center.pendingRequests()
        guard !Task.isCancelled, isCurrent() else {
            return
        }

        let maySchedule = authorization == .authorized || authorization == .provisional
        let otherCount = pending.count { !Self.isTaskReminder($0.identifier) }
        let capacity = max(0, Self.systemLimit - otherCount)
        let planned = maySchedule ? Array(Self.plan(occurrences, now: now(), excluding: excludedIDs).prefix(capacity)) : []
        let desired = Dictionary(uniqueKeysWithValues: planned.map { ($0.identifier, $0.date) })
        var retained = Set<String>()
        let taskRequests = pending.filter { Self.isTaskReminder($0.identifier) }
        let stale = taskRequests.filter { request in
            if let date = desired[request.identifier], request.date == date {
                retained.insert(request.identifier)
                return false
            }
            return true
        }
        center.removePending(stale.map(\.identifier))

        let delivered = await center.deliveredIdentifiers()
        guard !Task.isCancelled, isCurrent() else {
            return
        }
        let deliveryCheckTime = now()
        let stillActionable = occurrences.filter { $0.cutoffAt.map { deliveryCheckTime < $0 } ?? true }
        let relevant = maySchedule ? Set(Self.candidates(stillActionable, excluding: excludedIDs)
            .filter { $0.date <= deliveryCheckTime }
            .map(\.identifier)) : []
        center.removeDelivered(delivered.filter { Self.isTaskReminder($0) && !relevant.contains($0) })

        var added = [String]()
        defer {
            if Task.isCancelled || !isCurrent() {
                center.removePending(added)
                center.removeDelivered(added)
            }
        }
        for reminder in planned where !retained.contains(reminder.identifier) && reminder.date > now() {
            guard !Task.isCancelled, isCurrent() else {
                return
            }
            added.append(reminder.identifier)
            try await center.add(reminder)
        }
    }
}
