//
//  SettingsCompanionView.swift
//  Aidoku
//

import SwiftUI

struct SettingsCompanionView: View {
    @State private var enabled = AppSettings.companion.enabled.get()
    @State private var serverURL = AppSettings.companion.serverURL.get()
    @State private var token = AppSettings.companion.token.get()

    @State private var syncing = false
    @State private var status: String?

    var body: some View {
        List {
            Section {
                Toggle(String(localized: "Enable Sync", table: "Companion"), isOn: $enabled)
            } footer: {
                Text(
                    "Uploads your library, reading history and source list to your own relay server when the app is opened, and applies the changes queued there. Enable this on one device only.",
                    tableName: "Companion"
                )
            }

            Section {
                TextField("https://", text: $serverURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(String(localized: "Token", table: "Companion"), text: $token)
            } header: {
                Text("Server", tableName: "Companion")
            } footer: {
                Text("Run “aidokuctl pair” and scan the code with the camera to fill this in.", tableName: "Companion")
            }

            Section {
                Button {
                    Task {
                        await sync()
                    }
                } label: {
                    HStack {
                        Text("Sync Now", tableName: "Companion")
                        Spacer()
                        if syncing {
                            ProgressView()
                        }
                    }
                }
                .disabled(syncing || !enabled || CompanionConfiguration(serverURL: serverURL, token: token) == nil)
            } footer: {
                if let status {
                    Text(status)
                }
            }
        }
        .listStyle(.insetGrouped)
        .onChange(of: enabled) { AppSettings.companion.enabled.set($0) }
        .onChange(of: serverURL) { AppSettings.companion.serverURL.set($0) }
        .onChange(of: token) { AppSettings.companion.token.set($0) }
    }

    private func sync() async {
        syncing = true
        defer { syncing = false }
        do {
            let summary = try await CompanionManager.shared.sync()
            status = String(
                format: String(localized: "Synced. Changes applied: %lld, failed: %lld", table: "Companion"),
                summary.completed,
                summary.failed
            )
        } catch {
            status = error.localizedDescription
        }
    }
}
