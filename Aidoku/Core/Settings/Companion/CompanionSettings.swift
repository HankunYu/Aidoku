//
//  CompanionSettings.swift
//  Aidoku
//

struct CompanionSettings: Sendable {
    var keys: [any SettingsDefault] {
        [
            enabled,
            serverURL,
            token
        ]
    }

    // the "Companion" prefix is not part of BackupManager.allowedSettingsPrefixes, so none of this ends up in backups
    let enabled = SettingsKey<Bool>("Companion.enabled", default: false)
    let serverURL = SettingsKey<String>("Companion.serverURL", default: "")
    let token = SettingsKey<String>("Companion.token", default: "")
}
