//
//  CompanionTests.swift
//  AidokuTests
//

@testable import Aidoku
import Foundation
import Testing

struct CompanionTests {
    @Test func configurationRequiresSecureTransport() {
        #expect(CompanionConfiguration(serverURL: "https://relay.example.com", token: "abc") != nil)
        #expect(CompanionConfiguration(serverURL: "http://127.0.0.1:8787", token: "abc") != nil)
        #expect(CompanionConfiguration(serverURL: "http://relay.example.com", token: "abc") == nil)
        #expect(CompanionConfiguration(serverURL: "https://relay.example.com", token: "  ") == nil)
        #expect(CompanionConfiguration(serverURL: "", token: "abc") == nil)
    }

    @Test func pairingLink() throws {
        let link = try #require(URL(string: "aidoku://companion?url=https%3A%2F%2Frelay.example.com%2Fbase&token=a-b_c"))
        let configuration = try #require(CompanionConfiguration(pairingLink: link))
        #expect(configuration.serverURL.absoluteString == "https://relay.example.com/base")
        #expect(configuration.token == "a-b_c")

        let other = try #require(URL(string: "aidoku://addSourceList?url=https%3A%2F%2Frelay.example.com&token=a"))
        #expect(CompanionConfiguration(pairingLink: other) == nil)
    }

    @Test func settingsStayOutOfBackups() {
        for key in AppSettings.companion.keys {
            #expect(!BackupManager.allowedSettingsPrefixes.contains { key.key.hasPrefix($0) })
        }
    }
}
