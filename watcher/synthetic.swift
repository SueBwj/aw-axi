// SPDX-License-Identifier: MPL-2.0
import Foundation

final class FixtureTab: NSObject, ChromeTab {
  @objc let URL = "https://example.test/FIXTURE_PRIVATE_URL"
  @objc let title = "FIXTURE_PRIVATE_TITLE"
}

class FixtureWindow: NSObject, ChromeWindow {
  private(set) var tabReads = 0

  @objc var activeTab: ChromeTab {
    tabReads += 1
    return FixtureTab()
  }
}

final class FixtureKnownWindow: FixtureWindow {
  @objc let mode: String
  init(mode: String) { self.mode = mode }
}

@main
struct SyntheticWatcher {
  @MainActor
  static func main() async throws {
    let args = CommandLine.arguments
    baseurl = args[1]
    clientName = "aw-watcher-window"
    clientHostname = "fixture-mac"
    bucketName = "\(clientName)_\(clientHostname)"
    let scenario = args[2]
    let directory = args[3]
    let flags = ["--screen-activity-policy-v1", "--screen-activity-store", directory, "--exclude-titles", "^FIXTURE_PRIVATE"]
    parseOptionalArguments(flags[...])
    precondition(screenActivityConfigurationSupported())
    excludeAppPatterns = [compileExcludePattern(#"\A\s*(?:loginwindow(?:\.app)?|com\.apple\.loginwindow)\s*\z"#)]
    precondition(screenActivityConfigurationSupported())
    excludeAppPatterns.append(compileExcludePattern("^Private App$"))
    precondition(!screenActivityConfigurationSupported())
    excludeAppPatterns.removeAll()

    // PERS-43: qualification precedes sensitive context; confirmed private Chromium never requests its tab.
    let shouldNotRead: () -> NetworkMessage? = { preconditionFailure("Read window context for an ineligible identity") }
    for alias in ["  LogInWiNdOw\t", "LOGINWINDOW.App", " COM.Apple.LoginWindow "] {
      precondition(screenActivityData(screenActivityIdentity(name: alias, bundleID: nil), shouldNotRead) == ClassifiedWindow(.exclude))
    }
    let excluded = screenActivityData(screenActivityIdentity(name: "System Session", bundleID: "COM.apple.loginwindow"), shouldNotRead)
    precondition(excluded == ClassifiedWindow(.exclude))
    precondition(screenActivityData(screenActivityIdentity(name: "loginwindow", bundleID: "com.example.editor"), shouldNotRead) == ClassifiedWindow(.unknown))
    precondition(screenActivityData(screenActivityIdentity(name: nil, bundleID: nil), shouldNotRead) == ClassifiedWindow(.unknown))
    precondition(screenActivityData(screenActivityIdentity(name: "Localized Window", bundleID: nil), shouldNotRead) == ClassifiedWindow(.unknown))
    precondition(screenActivityIdentity(name: "Editor", bundleID: "com.apple.loginwindow.extra") == .include)
    let permitted = screenActivityIdentity(name: "Fixture Editor", bundleID: "com.example.editor")
    let normal = FixtureKnownWindow(mode: "normal")
    let original = NetworkMessage(app: "Fixture Editor", title: "FIXTURE_PRIVATE_AX_TITLE")
    let raw = chromiumWindowData(normal, original)
    let editor = screenActivityData(permitted) { raw }
    precondition(normal.tabReads == 1 && raw.title == "FIXTURE_PRIVATE_TITLE")
    let fallback = chromiumWindowData(nil, original)
    precondition(fallback == NetworkMessage(app: "Fixture Editor", title: ""))
    let legacyEditor = applyTitlePrivacy(raw)
    precondition(legacyEditor == NetworkMessage(app: "Fixture Editor", title: "excluded"))
    let ordinary = NetworkMessage(app: "loginwindow-helper", title: "loginwindow", url: "https://example.test/public")
    precondition(screenActivityIdentity(name: ordinary.app, bundleID: "com.example.helper") == .include)
    precondition(applyTitlePrivacy(ordinary) == ordinary)
    excludeTitle = true
    precondition(applyTitlePrivacy(ordinary) == NetworkMessage(app: ordinary.app, title: "excluded"))
    excludeTitle = false
    let privateWindow = FixtureKnownWindow(mode: "incognito")
    let context = NetworkMessage(app: "Fixture Browser", title: "FIXTURE_PRIVATE_INCOGNITO")
    let identity = screenActivityIdentity(name: context.app, bundleID: "com.example.browser")
    let privateLegacy = chromiumWindowData(privateWindow, context)
    let anonymous = screenActivityData(identity) { privateLegacy }
    precondition(anonymous == ClassifiedWindow(.includeAnonymous) && privateWindow.tabReads == 0)
    let unidentifiedWindow = FixtureWindow()
    let hidden = screenActivityData(identity) { chromiumWindowData(unidentifiedWindow, context) }
    precondition(hidden == ClassifiedWindow(.includeAnonymous) && unidentifiedWindow.tabReads == 0)
    let unknown = screenActivityData(.unknown, shouldNotRead)
    let dispositions = ["exclude": excluded, "anonymous": anonymous, "unknown": unknown]
    let continuous = scenario.hasPrefix("long-")
    let store = try ScreenActivityStore(directory: directory, host: clientHostname, maxObservationGap: continuous ? 7 * 3600 : 20)
    let midnight = formatter.date(from: "2026-11-15T16:00:00.000Z")!
    func dated(_ seconds: Double) -> Date { midnight.addingTimeInterval(seconds) }
    func sample(_ seconds: Double, _ value: ClassifiedWindow) { store.observe(value, at: dated(seconds)) }
    if continuous {
      let value = dispositions[String(scenario.dropFirst(5))]!
      for hours in stride(from: -59, through: -5, by: 6) { sample(Double(hours * 3600), value) }
      sample(7, value)
    } else {
      sample(-1, editor)
      switch scenario {
      case "quick":
        sample(2, excluded)
        sample(2.25, editor)
        sample(4, excluded)
        sample(7, excluded)
      case "gap":
        sample(1, editor)
        sample(35, editor)
        sample(40, editor)
        sample(70, unknown)
        sample(72, excluded)
      case "capacity":
        sample(1, ClassifiedWindow(.include, app: String(repeating: "X", count: 9 * 1024 * 1024)))
        sample(4, editor)
      case "failure":
        sample(1, editor)
        precondition(FileManager.default.createFile(atPath: directory + "/next", contents: Data(), attributes: [.posixPermissions: 0o600]))
        sample(4, editor)
      case "partial":
        sample(1, editor)
      case "on-read":
        sample(4, excluded)
      default:
        sample(4, dispositions[scenario] ?? excluded)
        sample(7, excluded)
      }
    }

    sendHeartbeat(Heartbeat(timestamp: dated(-1), data: legacyEditor))
    if scenario == "quick" { try await fixtureRequest("seen") }
    sendHeartbeat(Heartbeat(timestamp: dated(7), data: legacyEditor))
    if scenario == "anonymous" { sendHeartbeat(Heartbeat(timestamp: dated(8), data: privateLegacy)) }
    if scenario == "quick" { try await fixtureRequest("release") }
    await heartbeatSender.waitUntilIdle()

    try store.serve(refresh: {
      if scenario == "on-read" { sample(7, excluded) }
    }, ready: { print("READY"); fflush(stdout) })
    await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
      FileHandle.standardInput.readabilityHandler = { input in
        _ = input.availableData
        input.readabilityHandler = nil
        waiting.resume()
      }
    }
    withExtendedLifetime(store) {}
  }

  static func fixtureRequest(_ action: String) async throws {
    let (_, response) = try await URLSession.shared.data(from: URL(string: "\(baseurl)/fixture/\(action)")!)
    precondition((response as? HTTPURLResponse)?.statusCode == 204)
  }
}
