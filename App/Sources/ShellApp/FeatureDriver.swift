#if DEBUG && os(macOS)
import CodeActions
import ComponentKit
import Foundation
import ShellDatabaseEngines
import ShellKit
import ShellMonitoring

/// `--feature-test <folder>` with `--screenshot-demo`: opens one of everything (a server's terminal with `--ssh-host`, a
/// page with `--feature-test-web <url>`, a database with `--database-link`, a note, the run of an action with
/// `--action`, the smart action's folder), then turns each feature off and on again and writes what is left to
/// `<folder>/report.txt`. It waits for `<folder>/go` after each step, so that a script can take a picture and read the
/// menus meanwhile.
@MainActor
enum FeatureDriver {
  /// The sidebar's gauges, to see whether they measure.
  static weak var statsMonitor: SystemStatsMonitor?

  static var folder: URL? { ScreenshotDemo.value("--feature-test").map { URL(fileURLWithPath: $0, isDirectory: true) } }

  static func run(_ model: AppModel) async {
    guard let folder, ScreenshotDemo.isOn else { return }
    let report = folder.appendingPathComponent("report.txt"), go = folder.appendingPathComponent("go")
    var lines: [String] = []
    func settle(_ seconds: Double = 2.5) async { try? await Task.sleep(for: .seconds(seconds)) }
    func write(_ step: String) async {
      let measured = statsMonitor?.updatesCount ?? 0
      await settle(3)
      lines.append("## \(step)\n\(state(of: model))\nmeasured in 3 s: \((statsMonitor?.updatesCount ?? 0) - measured)")
      try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8)
      while !FileManager.default.fileExists(atPath: go.path) { try? await Task.sleep(for: .milliseconds(100)) }
      try? FileManager.default.removeItem(at: go)
    }

    let features = KitFeatures<FeatureID>.shared
    let terminal = model.sessions.first
    if let host = model.connections.first(where: { $0.name == "Test host" }) {
      model.selection = .ssh(host.id)
      await settle(5)
    }
    if let address = ScreenshotDemo.value("--feature-test-web") {
      model.openWebSession(WebSession(url: address))
      await settle()
    }
    if let connection = model.databaseConnections.last {
      model.selection = .database(connection.id)
      await settle(4)
    }
    if ScreenshotDemo.flag("--persistent-sessions") {
      model.createScreenSession(offersInstall: false)
      await settle(5)
    }
    if let action = model.actions.all.first { model.runAction(action) }
    if let folder = ScreenshotDemo.value("--feature-test-project"), let terminal {
      terminal.send("cd '\(folder)'\r")
      model.selection = .session(terminal.id)
      await settle(8)
      if let scheme = model.smartActionSchemes.first, let directory = model.smartActionDirectory {
        model.runSmartAction(.run, scheme: scheme, in: directory)
        await settle()
      }
    }
    await write("everything on")

    for feature in FeatureID.listed {
      // What belongs to the feature is on screen as it goes.
      switch feature {
      case .notes: if let note = model.notes.notes.first { model.selection = .note(note.id) }
      case .ssh: select(model) { if case .ssh = $0 { true } else { false } }
      case .web: select(model) { if case .web = $0 { true } else { false } }
      case .screen: select(model) { if case .screen = $0 { true } else { false } }
      case .database: select(model) { if case .database = $0 { true } else { false } }
      case .actions: select(model) { if case .action = $0 { true } else { false } }
      default: if let terminal { model.selection = .session(terminal.id) }
      }
      await settle(1.5)
      features.set(false, for: feature)
      await settle()
      await write("\(feature.rawValue) off")
      features.set(true, for: feature)
      await settle()
      await write("\(feature.rawValue) on again")
    }
    lines.append("## done")
    try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8)
  }

  private static func select(_ model: AppModel, _ isOne: (ConnectionKind) -> Bool) {
    if let session = model.sessions.last(where: { isOne(model.kind(of: $0)) }) { model.selection = .session(session.id) }
  }

  private static func state(of model: AppModel) -> String {
    let sessions = model.sessions.map { session in
      let name = switch model.kind(of: session) {
      case .local: "local"
      case .ssh: "ssh"
      case .screen: "screen"
      case .web: "web"
      case .database: "database"
      case .action(let spec): spec.isSmart ? "smart run" : "run"
      }
      return "\(name) \(session.connectionState)\(model.isShown(session) ? "" : " HIDDEN")"
    }
    let selection = switch model.selection {
    case .session(let id): model.session(id).map { "session \(model.kind(of: $0).sshConfig?.name ?? "\(model.featuresNeeded(by: .session($0.id)))")" } ?? "gone session"
    case nil: "none"
    case let other?: "\(other)".prefix(24).description
    }
    var lines = [
      "sessions: \(sessions.joined(separator: ", "))",
      "selection: \(selection)",
      "web runtimes: \(model.webSessionRuntimes.count), databases live: \(model.databases.live.count), notes: \(model.notes.notes.count)",
      "kept: hosts \(model.connections.count), pages \(model.webSessions.all.count), databases \(model.databaseConnections.count), actions \(model.actions.all.count)",
    ]
    #if os(macOS)
    lines.append(
      "smart actions: \(model.smartActionDirectory == nil ? "no folder" : "folder"), open with \(model.openWithKinds.count), persistent sessions: \(model.screenMonitor.sessions.count), history captures: \(model.historyCaptures)")
    #endif
    return lines.joined(separator: "\n")
  }
}
#endif
