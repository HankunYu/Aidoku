//
//  AppDelegate+Companion.swift
//  Aidoku
//

import UIKit

extension AppDelegate {
    /// Asks before pairing, since any app or website can open a link.
    func handleCompanionPairing(url: URL) {
        Task {
            // when the link launches the app, there is nothing to present on yet
            for _ in 0..<20 where topViewController?.viewIfLoaded?.window == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            presentCompanionPairing(url: url)
        }
    }

    private func presentCompanionPairing(url: URL) {
        guard let configuration = CompanionConfiguration(pairingLink: url) else {
            presentAlert(title: CompanionManager.CompanionError.notConfigured.localizedDescription)
            return
        }
        presentAlert(
            title: String(localized: "Pair with this server?", table: "Companion"),
            message: String(
                format: String(
                    localized: "%@ will receive your library and reading history, and can change your library.",
                    table: "Companion"
                ),
                configuration.serverURL.absoluteString
            ),
            actions: [
                UIAlertAction(title: NSLocalizedString("CANCEL"), style: .cancel),
                UIAlertAction(title: String(localized: "Pair", table: "Companion"), style: .default) { _ in
                    configuration.save()
                    Task {
                        do {
                            try await CompanionManager.shared.sync()
                        } catch {
                            LogManager.logger.error("CompanionManager.sync: \(error.localizedDescription)")
                        }
                    }
                }
            ]
        )
    }
}
