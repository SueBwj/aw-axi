// SPDX-License-Identifier: MPL-2.0
import Foundation

@main
struct SyntheticWatcher {
  static func main() async throws {
    let args = CommandLine.arguments
    baseurl = args[1]
    clientName = "aw-watcher-window"
    clientHostname = "fixture-mac"
    bucketName = "\(clientName)_\(clientHostname)"
    let scenario = args[2]
    let flags = ["--screen-activity-policy-v1", "--exclude-titles", "^FIXTURE_PRIVATE"]
    parseOptionalArguments(flags[...])
    precondition(screenActivityConfigurationSupported())
    excludeAppPatterns = [compileExcludePattern(#"\A\s*(?:loginwindow(?:\.app)?|com\.apple\.loginwindow)\s*\z"#)]
    precondition(screenActivityConfigurationSupported())
    excludeAppPatterns.append(compileExcludePattern("^Private App$"))
    precondition(!screenActivityConfigurationSupported())
    excludeAppPatterns.removeAll()

    // PERS-43: check each approved alias before title access, and fail closed on contradictory or missing identity.
    let shouldNotRead: () -> NetworkMessage? = { preconditionFailure("Read window context for an ineligible identity") }
    for alias in ["  LogInWiNdOw\t", "LOGINWINDOW.App", " COM.Apple.LoginWindow "] {
      precondition(screenActivityData(screenActivityIdentity(name: alias, bundleID: nil), shouldNotRead) == .classified(.exclude))
    }
    let excluded = screenActivityData(screenActivityIdentity(name: "System Session", bundleID: "COM.apple.loginwindow"), shouldNotRead)
    precondition(excluded == .classified(.exclude))
    precondition(screenActivityData(screenActivityIdentity(name: "loginwindow", bundleID: "com.example.editor"), shouldNotRead) == .classified(.unknown))
    precondition(screenActivityData(screenActivityIdentity(name: nil, bundleID: nil), shouldNotRead) == .classified(.unknown))
    precondition(screenActivityData(screenActivityIdentity(name: "Localized Window", bundleID: nil), shouldNotRead) == .classified(.unknown))
    precondition(screenActivityIdentity(name: "Editor", bundleID: "com.apple.loginwindow.extra") == .include)
    let permitted = screenActivityIdentity(name: "Fixture Editor", bundleID: "com.example.editor")
    precondition(screenActivityData(permitted) { nil } == .classified(.unknown))
    let editor = screenActivityData(permitted) {
      NetworkMessage(app: "Fixture Editor", title: "FIXTURE_PRIVATE_TITLE", url: "https://example.test/FIXTURE_PRIVATE_URL")
    }
    let ordinary = screenActivityData(screenActivityIdentity(name: "loginwindow-helper", bundleID: "com.example.helper")) {
      NetworkMessage(app: "loginwindow-helper", title: "loginwindow", url: "https://example.test/public")
    }
    precondition(ordinary.app == "loginwindow-helper" && ordinary.title == "loginwindow" && ordinary.url != nil)
    excludeTitle = true
    let globallyFiltered = screenActivityData(permitted) { ordinary }
    precondition(globallyFiltered.title == "excluded" && globallyFiltered.url == nil)
    excludeTitle = false
    let anonymous = screenActivityData(screenActivityIdentity(name: "Fixture Browser", bundleID: "com.example.browser")) {
      NetworkMessage(title: "FIXTURE_PRIVATE_INCOGNITO", url: "https://example.test/FIXTURE_PRIVATE_INCOGNITO_URL")
    }
    precondition(anonymous == .classified(.includeAnonymous))
    precondition(editor.title == "excluded" && editor.url == nil && editor.app == "Fixture Editor")

    let unknown = screenActivityData(.unknown, shouldNotRead)
    let midnight = formatter.date(from: "2026-11-15T16:00:00.000Z")!
    func enqueue(_ offset: Double, _ data: NetworkMessage) {
      sendHeartbeat(Heartbeat(timestamp: midnight.addingTimeInterval(offset), data: data))
    }
    enqueue(-1, editor)
    if scenario == "quick" {
      try await fixtureRequest("seen")
      enqueue(2, excluded)
      enqueue(2.25, editor)
      enqueue(4, excluded)
      enqueue(7, excluded)
      try await fixtureRequest("release")
    } else {
      let dispositions = ["exclude": excluded, "anonymous": anonymous, "unknown": unknown]
      guard let changed = dispositions[scenario] else { preconditionFailure("Unsupported fixture scenario") }
      enqueue(4, changed)
      enqueue(7, excluded)
    }
    await heartbeatSender.waitUntilIdle()
    print("Swift fixture passed: identity, title rules, privacy and \(scenario) heartbeat sequence")
  }

  static func fixtureRequest(_ action: String) async throws {
    let (_, response) = try await URLSession.shared.data(from: URL(string: "\(baseurl)/fixture/\(action)")!)
    precondition((response as? HTTPURLResponse)?.statusCode == 204)
  }
}
