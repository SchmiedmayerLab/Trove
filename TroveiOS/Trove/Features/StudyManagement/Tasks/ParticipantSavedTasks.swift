//
// This source file is part of the Trove open-source project
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import SwiftUI


struct ParticipantSavedTasks: View {
    private enum ReminderPermission { case unrequested, granted, denied }

    @Environment(TroveAPIModule.self) private var api
    @State private var studies: [TroveAPIModule.SavedTaskStudy] = []
    @State private var loaded = false
    @State private var unavailable = false
    @State private var reminderPermission = ReminderPermission.unrequested

    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    ProgressView()
                } else if unavailable {
                    ContentUnavailableView("Saved Tasks Unavailable", systemImage: "exclamationmark.circle")
                } else if studies.isEmpty {
                    ContentUnavailableView(
                        "No Saved Tasks",
                        systemImage: "checklist",
                        description: Text("Open Study Tasks from a study while connected to save them here.")
                    )
                } else {
                    ForEach(studies) { study in
                        NavigationLink(study.title) { ParticipantTaskList(study: study) }
                    }
                    reminderControl
                }
            }
            .navigationTitle("Study Tasks")
            .task(id: api.sessionSnapshot) {
                reminderPermission = .unrequested
                await load()
            }
            .refreshable { await load() }
            .onReceive(NotificationCenter.default.publisher(for: .participantTasksDidChange)) { _ in
                catchingTask { await load() }
            }
        }
    }

    @ViewBuilder private var reminderControl: some View {
        switch reminderPermission {
        case .unrequested:
            Button("Enable Task Reminders") {
                catchingTask {
                    guard let session = api.sessionSnapshot else {
                        return
                    }
                    reminderPermission = try await api.enableParticipantTaskReminders(for: session) ? .granted : .denied
                }
            }
        case .denied:
            Text("Allow Trove notifications in Settings to receive task reminders.")
                .foregroundStyle(.secondary)
        case .granted:
            EmptyView()
        }
    }

    private func load() async {
        guard let account = api.sessionSnapshot else {
            return
        }
        do {
            let saved = try await api.savedTaskStudies(for: account)
            guard !Task.isCancelled, api.sessionSnapshot == account else {
                return
            }
            studies = saved
            unavailable = false
        } catch {
            guard !Task.isCancelled, api.sessionSnapshot == account else {
                return
            }
            studies = []
            unavailable = true
        }
        loaded = true
    }
}
