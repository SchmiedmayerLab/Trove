//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SwiftUI
import TroveAPIClient


struct ParticipantTaskList: View {
    let study: TroveAPIModule.SavedTaskStudy

    @Environment(TroveAPIModule.self) private var api
    @State private var snapshot: TroveAPIModule.ParticipantTaskSnapshot?
    @State private var unsent: [Components.Schemas.ParticipantTaskOccurrence] = []
    @State private var isRefreshing = false
    @State private var refreshFailed = false

    var body: some View {
        List {
            if let items = snapshot?.items {
                if refreshFailed {
                    Text("Showing saved tasks. Pull to refresh when you reconnect.")
                        .foregroundStyle(.secondary)
                }
                if items.isEmpty {
                    ContentUnavailableView("No Tasks", systemImage: "checklist")
                }
                rows(items)
            } else if !unsent.isEmpty {
                Text("Collection for this study stopped. No receipt is saved for these responses.")
                    .foregroundStyle(.secondary)
                rows(unsent)
            } else if isRefreshing {
                ProgressView()
            } else {
                ContentUnavailableView("Tasks Unavailable", systemImage: "wifi.exclamationmark")
            }
        }
        .navigationTitle("Study Tasks")
        .task(id: api.sessionSnapshot) {
            snapshot = nil
            unsent = []
            refreshFailed = false
            await loadCachedTasks()
            await refresh()
        }
        .refreshable { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .participantTasksDidChange)) { _ in
            catchingTask { await loadCachedTasks() }
        }
    }

    private func rows(_ items: [Components.Schemas.ParticipantTaskOccurrence]) -> some View {
        ForEach(items, id: \.id) { assignment in
            NavigationLink {
                ParticipantQuestionnaireTask(assignment: assignment, study: study.study)
            } label: {
                VStack(alignment: .leading) {
                    Text("Questionnaire")
                    Text("Due \(assignment.dueAt, format: .dateTime)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func loadCachedTasks() async {
        guard let session = api.sessionSnapshot else {
            return
        }
        let cached = try? await api.cachedParticipantTasks(enrollment: study.enrollment, for: session)
        let notSent = cached == nil ? (try? await api.unsentParticipantTasks(enrollment: study.enrollment, for: session)) ?? [] : []
        if !Task.isCancelled, api.sessionSnapshot == session {
            snapshot = cached
            unsent = notSent
        }
    }

    private func refresh() async {
        guard !isRefreshing, let session = api.sessionSnapshot else {
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            try await api.refreshParticipantTasks(study: study, for: session)
            await loadCachedTasks()
            guard !Task.isCancelled, api.sessionSnapshot == session else {
                return
            }
            refreshFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, api.sessionSnapshot == session else {
                return
            }
            switch error {
            case DeliveryJournalError.sourceRevoked:
                await loadCachedTasks()
            case TroveAPIModule.ParticipantTasksError.rejected(401), TroveAPIModule.ParticipantTasksError.rejected(403),
                 TroveAPIModule.ParticipantTasksError.rejected(404):
                snapshot = nil
            default:
                break
            }
            refreshFailed = true
        }
    }
}
