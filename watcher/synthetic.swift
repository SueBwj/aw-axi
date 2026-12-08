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
    let shouldNotRead: () -> PolicyIdentityContext? = { preconditionFailure("Read window context for an ineligible identity") }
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
    let raw = chromiumWindowData(normal, original, visibility: chromiumVisibility(normal))
    let editor = screenActivityData(permitted) { PolicyIdentityContext(displayName: raw.app, chromium: .normal) }
    precondition(normal.tabReads == 1 && raw.title == "FIXTURE_PRIVATE_TITLE")
    let missingMode = chromiumVisibility(nil)
    let unavailableBrowser = NetworkMessage(app: "Fixture Browser", title: "FIXTURE_PRIVATE_AX_TITLE")
    let fallback = chromiumWindowData(nil, unavailableBrowser, visibility: missingMode)
    precondition(fallback == NetworkMessage(app: unavailableBrowser.app, title: ""))
    let legacyEditor = applyTitlePrivacy(raw)
    precondition(legacyEditor == NetworkMessage(app: "Fixture Editor", title: "excluded"))
    let ordinary = NetworkMessage(app: "loginwindow-helper", title: "loginwindow", url: "https://example.test/public")
    precondition(screenActivityIdentity(name: ordinary.app, bundleID: "com.example.helper") == .include)
    precondition(applyTitlePrivacy(ordinary) == ordinary)
    excludeTitle = true
    precondition(applyTitlePrivacy(ordinary) == NetworkMessage(app: ordinary.app, title: "excluded"))
    excludeTitle = false
    let privateWindow = FixtureKnownWindow(mode: "incognito")
    let context = NetworkMessage(app: "Fixture Editor", title: "FIXTURE_PRIVATE_INCOGNITO")
    let identity = screenActivityIdentity(name: context.app, bundleID: "com.example.browser")
    let privateMode = chromiumVisibility(privateWindow)
    let privateLegacy = chromiumWindowData(privateWindow, context, visibility: privateMode)
    let anonymous = screenActivityData(identity) { PolicyIdentityContext(displayName: context.app, chromium: privateMode) }
    precondition(anonymous == ClassifiedWindow(.includeAnonymous) && privateWindow.tabReads == 0)
    precondition(privateLegacy == NetworkMessage(app: "", title: ""))
    let unidentifiedWindow = FixtureWindow()
    let unidentifiedMode = chromiumVisibility(unidentifiedWindow)
    let unidentifiedLegacy = chromiumWindowData(unidentifiedWindow, context, visibility: unidentifiedMode)
    let hidden = screenActivityData(identity) { PolicyIdentityContext(displayName: context.app, chromium: unidentifiedMode) }
    precondition(hidden == ClassifiedWindow(.includeAnonymous) && unidentifiedWindow.tabReads == 0)
    precondition(unidentifiedLegacy == NetworkMessage(app: "Fixture Editor", title: ""))
    let unknown = screenActivityData(.unknown, shouldNotRead)
    let unnamedBundle = "com.example.automation"
    let unnamedLegacy = NetworkMessage(app: legacyWindowName(nil, unnamedBundle), title: "")
    let unnamedIdentity = screenActivityIdentity(name: nil, bundleID: unnamedBundle)
    let emptyOnStart = scenario == "empty" || scenario == "first-unknown"
    let dispositions = ["exclude": excluded, "anonymous": anonymous, "mode-unavailable": hidden, "unknown": unknown]
    let continuous = scenario.hasPrefix("long-")
    let largeWriteStarted = DispatchSemaphore(value: 0)
    let releaseLargeWrite = DispatchSemaphore(value: 0)
    var pausedLargeWrite = false
    let store = openScreenActivityStore(directory, host: clientHostname, maxObservationGap: continuous ? 7 * 3600 : 20) { size in
      if scenario == "io-pressure", size > 7 * 1024 * 1024 && !pausedLargeWrite {
        pausedLargeWrite = true
        largeWriteStarted.signal()
        precondition(releaseLargeWrite.wait(timeout: .now() + 8) == .success)
      }
    }
    let midnight = formatter.date(from: "2026-11-15T16:00:00.000Z")!
    func dated(_ seconds: Double) -> Date { midnight.addingTimeInterval(seconds) }
    func sample(_ seconds: Double, _ value: ClassifiedWindow) { store.observe(value, at: dated(seconds)) }
    if continuous {
      let value = dispositions[String(scenario.dropFirst(5))]!
      for hours in stride(from: -59, through: -5, by: 6) { sample(Double(hours * 3600), value) }
      sample(7, value)
    } else if !emptyOnStart {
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
      case "failure", "failure-expiry":
        sample(1, editor)
        await store.waitForWrites()
        precondition(FileManager.default.createFile(atPath: directory + "/next", contents: Data(), attributes: [.posixPermissions: 0o600]))
        sample(4, editor)
        if scenario == "failure-expiry" { sample(48 * 3600, unknown) }
      case "io-pressure":
        sample(1, ClassifiedWindow(.include, app: String(repeating: "X", count: 7 * 1024 * 1024 + 32)))
        sample(4, excluded)
      case "partial":
        sample(1, editor)
      case "on-read":
        sample(4, excluded)
      case "no-chromium-window", "no-display-name":
        break
      default:
        sample(4, dispositions[scenario] ?? excluded)
        sample(7, excluded)
      }
    }

    if scenario == "io-pressure" {
      let waiting = await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: largeWriteStarted.wait(timeout: .now() + 8) == .success) }
      }
      precondition(waiting)
      sample(4.25, editor)
      sample(7, editor)
    }
    let old = scenario == "mode-unavailable" ? unidentifiedLegacy : legacyEditor
    sendHeartbeat(Heartbeat(timestamp: dated(-1), data: old))
    if scenario == "quick" { try await fixtureRequest("seen") }
    switch scenario {
    case "anonymous":
      sendHeartbeat(Heartbeat(timestamp: dated(4), data: privateLegacy))
      sendHeartbeat(Heartbeat(timestamp: dated(7), data: privateLegacy))
    case "no-chromium-window":
      let browser = screenActivityIdentity(name: unavailableBrowser.app, bundleID: "com.example.browser")
      sendWindowHeartbeat(fallback, at: dated(4), store: store, identity: browser,
                          displayName: unavailableBrowser.app, chromium: missingMode)
      sendHeartbeat(Heartbeat(timestamp: dated(7), data: fallback))
    case "no-display-name":
      sendWindowHeartbeat(unnamedLegacy, at: dated(4), store: store, identity: unnamedIdentity,
                          displayName: nil, chromium: nil)
      sendHeartbeat(Heartbeat(timestamp: dated(7), data: unnamedLegacy))
    default:
      sendHeartbeat(Heartbeat(timestamp: dated(7), data: old))
    }
    if scenario == "quick" { try await fixtureRequest("release") }
    await heartbeatSender.waitUntilIdle()
    if scenario == "io-pressure" { releaseLargeWrite.signal(); print("Legacy sender finished during blocked private write") }
    await store.waitForWrites()

    var readCount = 0
    try store.serve(refresh: {
      readCount += 1
      switch scenario {
      case "on-read", "no-chromium-window":
        let expectedName = scenario == "on-read" ? context.app : unavailableBrowser.app
        let input = ScreenActivityInput(name: expectedName, bundleID: "com.example.browser") { app in
          precondition(app == expectedName)
          return chromiumVisibility(scenario == "on-read" ? unidentifiedWindow : nil)
        }
        collectScreenActivity(store, at: dated(readCount == 1 ? 7 : 8), input: input)
        precondition(unidentifiedWindow.tabReads == 0)
      case "no-display-name":
        let input = ScreenActivityInput(name: nil, bundleID: unnamedBundle) { _ in nil }
        collectScreenActivity(store, at: dated(readCount == 1 ? 7 : 8), input: input)
      case "empty", "first-unknown":
        let input = ScreenActivityInput(name: context.app, bundleID: "com.example.editor") { _ in nil }
        let beginsAtMidnight = scenario == "first-unknown"
        let first = beginsAtMidnight ? 0.0 : 4.0
        collectScreenActivity(store, at: dated(readCount == 1 ? first : first + 1),
                              input: beginsAtMidnight && readCount == 1 ? nil : input)
      default:
        break
      }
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
