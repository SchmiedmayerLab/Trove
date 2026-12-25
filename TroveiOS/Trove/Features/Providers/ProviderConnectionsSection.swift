//
// This source file is part of the Trove open-source project
//
// SPDX-FileCopyrightText: 2026 Schmiedmayer Lab and the project authors (see CONTRIBUTORS.md)
//
// SPDX-License-Identifier: MIT
//

import _AuthenticationServices_SwiftUI
import AuthenticationServices
import SwiftUI
import TroveAPIClient


struct ProviderConnectionsSection: View {
    private enum Action: Hashable { case connect(String), disconnect(String), refresh }
    private struct Selection: Hashable {
        let session: KeycloakSessionSnapshot
        let action: Action
    }

    @Environment(ProviderConnectionsModel.self) private var model
    @Environment(\.webAuthenticationSession) private var authentication
    @State private var selection: Selection?
    @State private var disconnecting: Components.Schemas.ProviderConnection?

    var body: some View {
        if model.offersWearableServices {
            section
        }
    }

    private var section: some View {
        Section {
            if model.isBusy { ProgressView("Updating wearable connections…") }
            ForEach(model.connections, id: \.id) { connection in
                connectionRow(connection)
            }
            ForEach(model.registrations, id: \.id) { registration in
                if model.offersConnection(to: registration) {
                    VStack(alignment: .leading) {
                        Button {
                            select(.connect(registration.id))
                        } label: {
                            Text("Connect \(registration.displayName)")
                        }
                        .disabled(redirect(for: registration) == nil)
                        Text("\(registration.controller) · \(registration.region)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !model.registrations.isEmpty, !model.registrations.contains(where: { redirect(for: $0) != nil }) {
                Text("Connecting a wearable service is not configured in this installation. Contact your study team.")
                    .foregroundStyle(.secondary)
            }
            if model.hasFailed {
                Text("Wearable connections could not be updated. Refresh to check their current status.")
                    .foregroundStyle(.secondary)
            }
            Button("Refresh Connections") { select(.refresh) }
        } header: {
            Text("Wearable Services")
        } footer: {
            Text("""
                Connecting a service does not enroll you in a study. Your account stays connected until you disconnect it. Trove only \
                reads data for studies you take part in. After your enrollment ends, it still reads measurements covered by your study \
                settings until the study closes its data collection. A later study can use the connection after you agree to it.
                """)
        }
        .disabled(model.isBusy || model.sessionSnapshot == nil)
        .task(id: model.sessionSnapshot) {
            selection = nil
            disconnecting = nil
        }
        .task(id: selection) {
            guard let selection, selection.session == model.sessionSnapshot else {
                return
            }
            switch selection.action {
            case .refresh: await model.refresh()
            case .disconnect(let id):
                if let connection = model.connections.first(where: { $0.id == id }) { await model.disconnect(connection) }
            case .connect(let id):
                if let registration = model.registrations.first(where: { $0.id == id }), let redirect = redirect(for: registration) {
                    await model.connect(registration: registration, redirect: redirect) { authorization, callback in
                        let components = try ProviderAuthorizationCallback.redirectComponents(callback)
                        guard let host = components.host else { throw ProviderAuthorizationCallback.Failure.invalidRedirect }
                        do {
                            return try await authentication.authenticate(
                                using: authorization, callback: .https(host: host, path: components.path), additionalHeaderFields: [:]
                            )
                        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                            throw CancellationError()
                        }
                    }
                }
            }
            if self.selection == selection { self.selection = nil }
        }
        .confirmationDialog(
            "Disconnect this wearable service?",
            isPresented: Binding(get: { disconnecting != nil }, set: { if !$0 { disconnecting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive) {
                if let connection = disconnecting { select(.disconnect(connection.id)) }
                disconnecting = nil
            }
            Button("Cancel", role: .cancel) { disconnecting = nil }
        } message: {
            Text("""
                New data collection from this connection will stop. If you connect again before the study closes its data collection, \
                measurements from the time in between are also collected. Previously accepted study data follows the study retention settings.
                """)
        }
    }

    private func connectionRow(_ connection: Components.Schemas.ProviderConnection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.registrations.first { $0.id == connection.registrationId }?.displayName ?? String(localized: "Previously Connected Service"))
                .font(.headline)
            switch connection.state {
            case .active where !connection.requiresReauthorization: Text("Connected")
            case .disconnected: Text("Disconnected")
            case .active, .reauthorizationRequired: Text("Authorization needs to be renewed.")
            }
            if let successful = connection.lastSuccessfulFetch { LabeledContent("Last successful check", value: successful, format: .dateTime) }
            if let accepted = connection.acceptedThrough { LabeledContent("Data accepted through", value: accepted, format: .dateTime) }
            if let history = connection.history { historyState(history) }
            if connection.state == .active, let attempt = connection.connectionAttempt { connectionAttempt(attempt) }
            if connection.state != .disconnected {
                Button("Disconnect", role: .destructive) { disconnecting = connection }
            }
        }
    }

    @ViewBuilder
    private func historyState(_ history: Components.Schemas.ProviderHistoryState) -> some View {
        switch history {
        case .loading: Text("Earlier data is still loading.")
        case .failing: Text("Some earlier data could not be loaded. Collection will retry.")
        case .complete: Text("Earlier data is complete.")
        }
    }

    private func connectionAttempt(_ attempt: Components.Schemas.ProviderConnectionAttempt) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Latest collection attempt").font(.subheadline)
            switch attempt.outcome {
            case .waiting: Text("Collection is waiting for its next opportunity.")
            case .accepted: Text("Data from this attempt was accepted.")
            case .noCurrentDemand: Text("No current study collection is requested for this connection.")
            case .transientFailure: Text("The service could not be reached. Collection will retry.")
            case .capacityExceeded: Text("A capacity limit was reached. Collection will retry. Contact the study team if this continues.")
            case .sourceFailure:
                Text("Data from this service could not be processed. Collection will retry. Contact the study team if this continues.")
            case .authorizationChanged: Text("Collection permissions changed. Refresh to review the connection.")
            }
            if attempt.outcome != .noCurrentDemand { LabeledContent("Next check", value: attempt.nextAttempt, format: .dateTime) }
        }
    }

    private func redirect(for registration: Components.Schemas.ProviderRegistration) -> Components.Schemas.ProviderRedirect? {
        guard let configured = Config.providerRedirectURI else {
            return nil
        }
        return registration.redirects.first { URL(string: $0.uri) == configured }
    }

    private func select(_ action: Action) {
        guard let session = model.sessionSnapshot else {
            return
        }
        selection = .init(session: session, action: action)
    }
}
