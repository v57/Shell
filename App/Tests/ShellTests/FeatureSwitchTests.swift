import ComponentKit
import Foundation
import ShellKit
import Testing
@testable import ShellApp

/// What turning a feature off means: which ones go together, what closes, what isn't read, and that a list stored
/// before the new settings is read as it was.
@MainActor struct FeatureSwitchTests {
  private final class Suite {
    let name = "ShellFeatureSwitchTests-\(UUID().uuidString)"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
    @MainActor var features: KitFeatures<FeatureID> { KitFeatures(offKey: FirstLaunch.key, defaults: defaults) }
  }

  // MARK: What is stored

  /// Only raw values are stored: they never change.
  @Test func rawValuesStay() {
    #expect(FirstLaunch.key == "featureFlags.disabled")
    #expect(Set(FeatureID.allCases.map(\.rawValue)) == [
      "animations", "recent", "sessions", "screen", "ssh", "notes", "history", "actions", "smartActions", "monitoring",
      "files", "authorizedKeys", "web", "database",
    ])
    #expect(FeatureID.allCases.allSatisfy { $0.isOnByDefault })
  }

  @Test func theListFromBeforeIsReadAsItWas() {
    let suite = Suite()
    suite.defaults.set(["animations", "notes", "somethingLater"], forKey: FirstLaunch.key)
    let features = suite.features
    #expect(!features.isOn(.notes))
    #expect(!features.isOn(.animations))
    #expect(FeatureID.allCases.filter { $0 != .notes && $0 != .animations }.allSatisfy { features.isOn($0) })

    // And written back so that the version before would read it: what it doesn't know stays.
    features.set(true, for: .notes)
    features.set(false, for: .web)
    #expect(Set(suite.defaults.stringArray(forKey: FirstLaunch.key) ?? []) == ["animations", "web", "somethingLater"])
    #expect(!suite.features.isOn(.web))
    #expect(suite.features.isOn(.notes))
  }

  @Test func theFirstLaunchAsksOnce() {
    let fresh = Suite()
    var launch = FirstLaunch()
    launch.defaults = fresh.defaults
    _ = fresh.features
    #expect(launch.needsSelection)
    launch.markConfigured()
    #expect(!launch.needsSelection)
    #expect(FeatureID.allCases.allSatisfy { fresh.features.isOn($0) })

    // A switch is a choice too, and Continue doesn't undo it.
    let chosen = Suite()
    launch.defaults = chosen.defaults
    chosen.features.set(false, for: .recent)
    #expect(!launch.needsSelection)
    launch.markConfigured()
    #expect(!chosen.features.isOn(.recent))
  }

  @Test func everyFeatureSaysWhatItIs() {
    #expect(!FeatureID.listed.contains(.animations))
    #if os(macOS)
    #expect(FeatureID.listed.count == 13)
    #else
    #expect(FeatureID.listed.count == 8 && !FeatureID.listed.contains(.sessions))
    #endif
    for feature in FeatureID.allCases {
      #expect(!feature.title.isEmpty && !feature.help.isEmpty && !feature.offHelp.isEmpty)
    }
  }

  // MARK: What goes together

  @Test func whatIsShownInTheTerminalsIsOffWithThem() {
    let suite = Suite()
    let features = suite.features
    features.set(false, for: .sessions)
    for feature in [FeatureID.monitoring, .history, .smartActions] {
      #expect(!features.isOn(feature))
      #expect(features.isChosen(feature), "its own choice is kept")
    }
    #expect(features.isOn(.screen) && features.isOn(.actions) && features.isOn(.files))
    features.set(true, for: .sessions)
    #expect(features.isOn(.monitoring) && features.isOn(.history) && features.isOn(.smartActions))
  }

  // MARK: What closes

  private let host = SSHConfig(name: "web", host: "example.com", user: "me")

  @Test func aTerminalGoesOnWithoutSessions() {
    #expect(AppModel.featuresNeeded(by: ConnectionKind.local) == [.sessions])
    #expect(!AppModel.closes(.local, turnedOff: Set(FeatureID.allCases)))
  }

  @Test func aServersTerminalClosesWithRemote() {
    #expect(AppModel.closes(.ssh(host), turnedOff: [.ssh]))
    #expect(!AppModel.closes(.ssh(host), turnedOff: [.sessions, .screen, .web, .database, .actions]))
  }

  @Test func aRunEndsWithItsOwnFeature() {
    let action = Action(name: "Build", category: "", commands: "make")
    let saved = ConnectionKind.action(ActionSpec(action: action, config: nil))
    let smart = ConnectionKind.action(ActionSpec(action: action, config: nil, isSmart: true))
    #expect(AppModel.closes(saved, turnedOff: [.actions]))
    #expect(!AppModel.closes(saved, turnedOff: [.smartActions]))
    #expect(AppModel.closes(smart, turnedOff: [.smartActions]))
    #expect(!AppModel.closes(smart, turnedOff: [.actions]))
  }

  @Test func aPageClosesWithWeb() {
    let page = ConnectionKind.web(WebSession(url: "https://example.com"))
    #expect(AppModel.closes(page, turnedOff: [.web]))
    #expect(!AppModel.closes(page, turnedOff: [.ssh]))
  }

  // MARK: What isn't read

  @Test func historyIsNotReadUntilItIsOn() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).shellhistory")
    defer { try? FileManager.default.removeItem(at: file) }
    // Something no version can read: looked at, it is an error.
    try Data("not a history".utf8).write(to: file)
    let store = HistoryStore(fileURL: file, loads: false)
    #expect(store.sessions.isEmpty && store.storageError == nil)
    // Nor written over.
    store.flush()
    let kept = try Data(contentsOf: file)
    #expect(kept == Data("not a history".utf8))
  }

  #if os(macOS)
  @Test func persistentSessionsAreNotListedWhileOff() {
    let suite = Suite()
    let features = suite.features
    features.set(false, for: .screen)
    let monitor = ScreenSessionsMonitor(features: features)
    monitor.start()
    #expect(monitor.sessions.isEmpty)
    let scanner = RemoteScreenSessionsScanner(features: features)
    scanner.stop()
    #expect(scanner.sessions.isEmpty)
  }
  #endif
}
