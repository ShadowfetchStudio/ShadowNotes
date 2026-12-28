import XCTest
import ShadowNotesCore
import ShadowNotesAgentService

final class SettingsSnippetTests: XCTestCase {
    func testSettingsShowsOnlyKeychainCommandsAcrossCredentialChanges() {
        let token = "synthetic-connection-value"
        for preset in AgentPreset.allCases {
            let client = AgentClient(name: "Sample", preset: preset)
            for useKeychain in [false, true, false, true] {
                let snippets = AgentSetup.settingsSnippets(for: client, token: token, useKeychain: useKeychain,
                                                           helperPath: "/Fixture Folder/helper", socketPath: "/Fixture Folder/socket")
                XCTAssertFalse(snippets.isEmpty)
                let commands = snippets.filter { $0.language == "bash" }
                XCTAssertEqual(commands.isEmpty, !useKeychain || preset == .muse)
                for command in commands {
                    XCTAssertTrue(command.text.contains("--keychain " + client.id.uuidString))
                    XCTAssertFalse(command.text.contains(token))
                    XCTAssertFalse(command.text.contains("SHADOWNOTES_TOKEN"))
                }
                if useKeychain {
                    XCTAssertFalse(snippets.contains { $0.text.contains(token) || $0.text.contains("SHADOWNOTES_TOKEN") })
                }
                let configs = snippets.filter { ["toml", "json"].contains($0.language) }
                XCTAssertFalse(configs.isEmpty)
                for config in configs {
                    XCTAssertTrue(config.text.contains(useKeychain ? client.id.uuidString : token))
                    XCTAssertTrue(config.text.contains("SHADOWNOTES_SOCKET"))
                }
            }
        }
    }
}
