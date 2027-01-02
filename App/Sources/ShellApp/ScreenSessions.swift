import ComponentKit
import Foundation
import ShellKit
import ShellIntegrations

/// Error surfaced for create/rename actions, shown as an alert.
struct ScreenActionError: Identifiable, Equatable {
  let id = UUID()
  let title: String
  let message: String
}

#if os(macOS) || os(Windows) || os(Linux)
/// Lists the local multiplexers (`tmux ls`, `screen -ls`, `session list`) and
/// publishes the merged list of persistent sessions. When tmux is installed,
/// tmux is the preferred backend for creating/renaming; screen sessions
/// created by the older backend still appear and keep working. Listing is
/// event-driven (start / attach / close / create / rename / explicit refresh)
/// — the 5s auto-poll was removed (2026-09-10), see `start()`.
///
/// macOS only: persistent local sessions (screen/tmux) need local process
/// management; the iOS app ships SSH + notes only.
@MainActor
@Observable
final class ScreenSessionsMonitor {
  /// The multiplexer backend to use for new sessions. session-tool is the
  /// new backend: when installed, it wins so ⌘⇧N creates a reattachable
  /// `session`-tool session. tmux wins over screen otherwise, and screen
  /// (which macOS ships with) is the last resort. Rows from all backends
  /// keep working side-by-side.
  static var preferredKind: PersistentSessionKind {
    sessionPath() != nil ? .session : (tmuxInstalled() ? .tmux : .screen)
  }
  
  /// Resolves the tmux executable, checking common install locations and
  /// then PATH. Returns nil when tmux is not installed.
  nonisolated static func tmuxInstalled() -> Bool {
    tmuxPath() != nil
  }
  
  /// Resolves the tmux executable (delegates to the Terminal library's
  /// preset resolver: common install locations, then PATH).
  nonisolated static func tmuxPath() -> String? {
    LocalPTYTransport.tmuxExecutablePath()
  }

  /// Resolves the `session` binary (the session-tool multiplexer), delegating
  /// to the Terminal library's resolver: common install locations, then PATH.
  /// Returns nil when it isn't installed or isn't executable, in which case
  /// the local scanner simply contributes no `session` rows.
  nonisolated static func sessionPath() -> String? {
    LocalPTYTransport.sessionExecutablePath()
  }
  
  private(set) var sessions: [ScreenSessionInfo] = [] {
    didSet { onListed?() }
  }
  /// Called with each new listing.
  @ObservationIgnored var onListed: (() -> Void)?
  /// Where the sessions without a name of their own were at the last refresh, by `ScreenSessionInfo.id`.
  private(set) var directories: [String: String] = [:]
  private(set) var errorMessage: String?
  /// Set when a create/rename action fails; cleared by the UI on dismiss.
  var actionError: ScreenActionError?
  
  private let queue = DispatchQueue(label: "ScreenSessionsMonitor.list")
  /// Names `createSession` handed out that no listing has shown yet (a
  /// `session` session only appears once its terminal attaches). Touched only
  /// on `queue`.
  @ObservationIgnored private nonisolated(unsafe) var claimedNames: Set<String> = []
  /// The feature-flag source of truth. Injected so tests can gate on a
  /// hermetic store; production uses the shared store.
  private let features: KitFeatures<FeatureID>

  /// `features == nil` falls back to the app-wide shared store.
  init(features: KitFeatures<FeatureID>? = nil) {
    self.features = features ?? .shared
  }

  /// The Screen feature must be enabled for any subprocess work.
  private var featureEnabled: Bool {
    features.isOn(.screen)
  }

  /// Starts the monitor: an immediate one-shot refresh, then nothing. The
  /// historical 5s auto-poll is DISABLED (2026-09-10) — the persistent-session
  /// lists now update on explicit refresh (the SSH config context menu's
  /// "Refresh Sessions"), on attach/close events, and on create/rename, so no
  /// hidden subprocess churn races the session daemon or keeps the scanner
  /// alive after the feature is turned off. Idempotent; no-op when the Screen
  /// feature is disabled.
  func start() {
    guard featureEnabled else { return }
    refresh()
  }

  /// Stops the monitor and clears the published rows. Idempotent.
  func stop() {
    sessions = []
    errorMessage = nil
  }

  func refresh() {
    guard featureEnabled else { return }
    queue.async { [weak self] in
      let (sessions, message) = Self.runList()
      var directories: [String: String] = [:]
      for info in sessions where ScreenSessionsParser.isGeneratedName(info.shortName) {
        directories[info.id] = Self.workingDirectory(of: info)
      }
      DispatchQueue.main.async {
        // Turned off while it listed: nothing is published.
        guard let self, self.featureEnabled else { return }
        if let message {
          self.errorMessage = message
        } else {
          self.sessions = sessions
          self.directories = directories
          self.errorMessage = nil
        }
      }
    }
  }
  
  /// Lists sessions from every available multiplexer and merges them.
  /// With neither tmux nor screen installed, reports the reason.
  private nonisolated static func runList() -> ([ScreenSessionInfo], String?) {
    var sessions: [ScreenSessionInfo] = []
    var messages: [String] = []
    if let tmux = tmuxPath() {
      let (tmuxSessions, tmuxError) = runTmuxList(tmux: tmux)
      sessions.append(contentsOf: tmuxSessions)
      if let tmuxError { messages.append(tmuxError) }
    }
    // screen is bundled with macOS; only skip it when tmux already covered
    // the "no multiplexer" case.
    if !(tmuxPath() == nil) || sessions.isEmpty {
      let (screenSessions, screenError) = runScreenList()
      sessions.append(contentsOf: screenSessions)
      if let screenError { messages.append(screenError) }
    }
    // session-tool is the new backend; list it alongside tmux and screen so
    // reattachable local session rows render without removing either. A
    // non-running daemon resolves to no rows (runSessionList returns `[]` silently).
    if let session = sessionPath() {
      let (sessionSessions, sessionError) = runSessionList(session: session)
      sessions.append(contentsOf: sessionSessions)
      if let sessionError { messages.append(sessionError) }
    }
    if sessions.isEmpty, !messages.isEmpty {
      return ([], messages.joined(separator: "\n"))
    }
    return (sessions, nil)
  }
  
  /// Creates a new detached persistent session running an interactive zsh,
  /// started in `directory` (nil = the home directory).
  /// Uses tmux when installed (`tmux new-session -d`), else screen
  /// (`screen -dmS <name>`). Updates the list and calls `onCreated` with
  /// the new session's info so the caller can immediately open a terminal
  /// attached to it. The name comes from a fresh listing plus the names this
  /// run handed out, so two quick creates never share one.
  func createSession(in directory: String? = nil, onCreated: ((ScreenSessionInfo) -> Void)? = nil) {
    guard featureEnabled else { return }
    let kind = Self.preferredKind
    queue.async { [weak self] in
      guard let self else { return }
      #if os(macOS)
      if kind == .session { SessionAgentModel.prepareDaemon() }
      #endif
      let (current, _) = Self.runList()
      let live = Set(current.map(\.shortName))
      self.claimedNames.subtract(live)
      let name = ScreenSessionsParser.nextSessionName(existing: live.union(self.claimedNames))
      self.claimedNames.insert(name)
      // session-tool has no detached create: `session <name>` is create-or-
      // attach, and the daemon auto-starts + creates the session when a
      // terminal attaches via `.session(name, in:)`. So instead of running a
      // detached create then re-listing (as tmux/screen need), hand the fresh
      // name straight back — the caller's attach(toScreen:) opens the
      // create-or-attach terminal, which makes the session appear in
      // `session list`.
      if kind == .session, Self.sessionPath() != nil {
        DispatchQueue.main.async {
          onCreated?(ScreenSessionInfo(name: name, pid: 0, state: "detached", kind: .session))
        }
        return
      }
      let message: String?
      if kind == .tmux, let tmux = Self.tmuxPath() {
        message = Self.runTmuxCreate(tmux: tmux, name: name, directory: directory)
      } else {
        message = Self.runCreate(name: name, directory: directory)
      }
      // Re-list right away so the new session's state is known.
      // `screen -dm` (and tmux new-session) can return a hair before the
      // socket is listed, so retry briefly instead of handing back a
      // guessed identity.
      var created: ScreenSessionInfo?
      var listSessions: [ScreenSessionInfo] = []
      var listMessage: String?
      if message == nil {
        for _ in 0..<10 {
          (listSessions, listMessage) = Self.runList()
          if let found = listSessions.first(where: { $0.shortName == name }) {
            created = found
            break
          }
          Thread.sleep(forTimeInterval: 0.1)
        }
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        if let message {
          self.actionError = ScreenActionError(
            title: String(localized: "Could not create persistent session"),
            message: message
          )
          self.refresh()
          return
        }
        self.sessions = listSessions
        self.errorMessage = listMessage
        if let created {
          onCreated?(created)
        } else {
          // Didn't show up yet; the 5s poller will pick it up.
          self.refresh()
        }
      }
    }
  }

  /// Kills a persistent session: `screen -S <name> -X quit` for screen
  /// sessions, `tmux kill-session -t <name>` for tmux sessions. This
  /// terminates the session and every client attached to it (including
  /// our own), then refreshes the list.
  func quit(_ info: ScreenSessionInfo) {
    guard featureEnabled else { return }
    let name = info.name
    let kind = info.kind
    queue.async { [weak self] in
      let message: String?
      if kind == .tmux, let tmux = Self.tmuxPath() {
        message = Self.runTmuxQuit(tmux: tmux, name: name)
      } else if kind == .session, let session = Self.sessionPath() {
        // session-tool sessions are keyed by their caller-supplied name, so
        // `session kill <name>` terminates one (and its clients).
        message = Self.runSessionKill(session: session, name: name)
      } else {
        message = Self.runQuit(name: name)
      }
      DispatchQueue.main.async {
        guard let self else { return }
        if let message {
          self.actionError = ScreenActionError(
            title: String(localized: "Could not close persistent session"),
            message: message
          )
        }
        self.refresh()
      }
    }
  }
  
  // MARK: - screen -dmS
  
  private nonisolated static func runCreate(name: String, directory: String?) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/screen")
    // screen starts the window in ITS cwd, and the app's cwd is "/"
    // when launched via Finder — cd explicitly inside the shell (the
    // directory is sh's $1, so it needs no quoting).
    let directory = directory ?? FileManager.default.homeDirectoryForCurrentUser.path
    process.arguments = ["-dmS", name, "/bin/sh", "-c", "cd \"$1\"; exec \(LocalPTYTransport.loginShell) -l -i", "sh", directory]
    let err = Pipe()
    process.standardOutput = Pipe()
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "screen not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Failed to create session (exit \(process.terminationStatus))")
    return message
  }
  
  /// Renames a session via `screen -S <name> -X sessionname <new>` or
  /// `tmux rename-session -t <name> <new>`. Sets `actionError` on
  /// failure, calls `onRenamed` on success, then refreshes the list.
  func rename(_ info: ScreenSessionInfo, to newName: String,
              onRenamed: @escaping (ScreenSessionInfo) -> Void = { _ in }) {
    guard featureEnabled else { return }
    let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      actionError = ScreenActionError(
        title: String(localized: "Could not rename persistent session"),
        message: String(localized: "Name must not be empty.")
      )
      return
    }
    guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
      actionError = ScreenActionError(
        title: String(localized: "Could not rename persistent session"),
        message: String(localized: "Session names can't contain spaces.")
      )
      return
    }
    // screen -S prefix-matches (and tmux -t exact-matches), so a duplicate
    // name would make later attach/rename commands ambiguous (and break
    // sidebar row identity).
    guard !sessions.contains(where: { $0.id != info.id && $0.shortName == trimmed }) else {
      actionError = ScreenActionError(
        title: String(localized: "Could not rename persistent session"),
        message: String(localized: "A session named '\(trimmed)' already exists.")
      )
      return
    }
    let oldName = info.name
    let kind = info.kind
    queue.async { [weak self] in
      let message: String?
      switch kind {
      case .tmux:
        if let tmux = Self.tmuxPath() {
          message = Self.runTmuxRename(tmux: tmux, oldName: oldName, newName: trimmed)
        } else {
          message = "tmux not available"
        }
      case .session:
        if let session = Self.sessionPath() {
          message = Self.runSessionRename(session: session, oldName: oldName, newName: trimmed)
        } else {
          message = "session not available"
        }
      case .screen:
        message = Self.runRename(oldName: oldName, newName: trimmed)
      }
      DispatchQueue.main.async {
        guard let self else { return }
        if let message {
          self.actionError = ScreenActionError(
            title: String(localized: "Could not rename persistent session"),
            message: message
          )
        } else {
          onRenamed(info.renamed(to: trimmed))
        }
        self.refresh()
      }
    }
  }
  
  // MARK: - Working directory

  /// The working directory of a local persistent session, nil when it can't be
  /// read: a protected `session` needs its password, which only the terminal
  /// attached to it can ask for. Runs a process, so never on the main thread.
  nonisolated static func workingDirectory(of info: ScreenSessionInfo) -> String? {
    switch info.kind {
    case .session:
      guard !info.isProtected, let session = sessionPath() else { return nil }
      return outputLine(of: session, ["-d", info.name])
    case .tmux:
      guard let tmux = tmuxPath() else { return nil }
      return outputLine(of: tmux, ["display-message", "-p", "-t", info.name, "#{pane_current_path}"])
    case .screen:
      return outputLine(of: "/bin/sh", ["-c", info.directoryCommand])
    }
  }

  /// The first line a command prints, nil when it fails or prints nothing.
  private nonisolated static func outputLine(of executable: String, _ arguments: [String]) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return nil
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    let line = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first
    return line.map(String.init)
  }

  // MARK: - tmux commands

  /// Creates a detached tmux session running an interactive zsh. The
  /// session starts in its own cwd; the shell is exec'd so the tmux
  /// process tree holds one shell per window.
  private nonisolated static func runTmuxCreate(tmux: String, name: String, directory: String?) -> String? {
    let directory = directory ?? FileManager.default.homeDirectoryForCurrentUser.path
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tmux)
    process.arguments = ["new-session", "-d", "-s", name, "-c", directory, "exec \(LocalPTYTransport.loginShell) -l -i"]
    let err = Pipe()
    process.standardOutput = Pipe()
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "tmux not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Failed to create session (exit \(process.terminationStatus))")
    return message
  }
  
  private nonisolated static func runTmuxRename(tmux: String, oldName: String, newName: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tmux)
    process.arguments = ["rename-session", "-t", oldName, newName]
    process.standardOutput = Pipe()
    let err = Pipe()
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "tmux not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Rename failed (exit \(process.terminationStatus))")
    return message
  }
  
  private nonisolated static func runTmuxQuit(tmux: String, name: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tmux)
    process.arguments = ["kill-session", "-t", name]
    process.standardOutput = Pipe()
    let err = Pipe()
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "tmux not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Failed to close session (exit \(process.terminationStatus))")
    // Closing is idempotent from the UI's perspective. A stale row may be
    // acted on after the shell already ended and took down the tmux server.
    if isTmuxMissingTarget(message) { return nil }
    return message
  }

  /// `session kill <name>` — terminate a session-tool session by its
  /// caller-supplied name. Exits 0 on success (the daemon acks via an
  /// informational Error{"killed <name>"} frame, which is success; see the
  /// CLI's kill-all handling), 1 on failure.
  private nonisolated static func runSessionKill(session: String, name: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: session)
    process.arguments = ["kill", name]
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "session not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Failed to close session (exit \(process.terminationStatus))")
    return message
  }

  /// `session rename <old> <new>` — rename a session-tool session. The daemon
  /// moves the registry key (and the session's stored id) and refuses when the
  /// source is unknown, the target name is taken, or the session has attached
  /// clients — its reason is printed on stderr and exit is 1. Exit 0 means the
  /// session now lives under the new name (the list refresh picks it up).
  private nonisolated static func runSessionRename(session: String, oldName: String, newName: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: session)
    process.arguments = ["rename", oldName, newName]
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "session not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return message ?? stdout ?? String(localized: "Rename failed (exit \(process.terminationStatus))")
  }

  /// `tmux ls -F '#{session_name} #{session_attached}'` — one line per
  /// session: name, then 0 (detached) or 1 (attached). The command exits
  /// 1 with "no server running" when no sessions exist.
  private nonisolated static func runTmuxList(tmux: String) -> ([ScreenSessionInfo], String?) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tmux)
    process.arguments = ["ls", "-F", "#{session_name} #{session_attached}"]
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do {
      try process.run()
    } catch {
      return ([], "tmux not available: \(error.localizedDescription)")
    }
    process.waitUntilExit()
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: outData, encoding: .utf8) ?? ""
    guard !text.isEmpty else {
      let rawMessage = String(data: errData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      // `tmux ls` uses exit 1 for the normal empty state. Returning success
      // here is essential: refresh replaces the old rows with an empty list.
      if isTmuxEmptyState(rawMessage) { return ([], nil) }
      let message = rawMessage.isEmpty ? "tmux ls failed" : rawMessage
      return ([], message)
    }
    return (ScreenSessionsParser.parseTmuxOutput(text), nil)
  }

  nonisolated static func isTmuxEmptyState(_ message: String) -> Bool {
    let normalized = message.lowercased()
    return normalized.contains("no server running")
      || normalized.contains("no sessions")
  }

  nonisolated static func isTmuxMissingTarget(_ message: String) -> Bool {
    let normalized = message.lowercased()
    return isTmuxEmptyState(normalized)
      || normalized.contains("can't find session")
      || normalized.contains("cannot find session")
      || normalized.contains("session not found")
  }
  
  // MARK: - screen -X sessionname
  
  private nonisolated static func runRename(oldName: String, newName: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/screen")
    process.arguments = ["-S", oldName, "-X", "sessionname", newName]
    process.standardOutput = Pipe()
    let err = Pipe()
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "screen not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Rename failed (exit \(process.terminationStatus))")
    return message
  }
  
  // MARK: - screen -S <name> -X quit

  private nonisolated static func runQuit(name: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/screen")
    process.arguments = ["-S", name, "-X", "quit"]
    process.standardOutput = Pipe()
    let err = Pipe()
    process.standardError = err
    do {
      try process.run()
    } catch {
      return "screen not available: \(error.localizedDescription)"
    }
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? String(localized: "Failed to close session (exit \(process.terminationStatus))")
    return message
  }

  // MARK: - screen -ls
  
  private nonisolated static func runScreenList() -> ([ScreenSessionInfo], String?) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/screen")
    process.arguments = ["-ls"]
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do {
      try process.run()
    } catch {
      return ([], "screen not available: \(error.localizedDescription)")
    }
    process.waitUntilExit()
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    let errData = err.fileHandleForReading.readDataToEndOfFile()
    // `screen -ls` exits 1 even when sessions exist (and prints "No
    // Sockets found" to stdout when there are none), so the exit code
    // is useless: parse stdout whenever it has any content.
    guard !outData.isEmpty else {
      let message = String(data: errData, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "screen -ls failed"
      return ([], message)
    }
    let text = String(data: outData, encoding: .utf8) ?? ""
    return (ScreenSessionsParser.parseScreenOutput(text), nil)
  }

  // MARK: - session list

  /// `session list` — JSON listing of live reattachable sessions. The daemon
  /// prints `[]` (or nothing, when its socket isn't reachable) when nothing is
  /// live; both resolve to "no sessions" so a non-running daemon never blanks
  /// the whole Local section. Only stdout is consumed; stderr details are
  /// dropped because a down daemon isn't an error worth surfacing here.
  private nonisolated static func runSessionList(session: String) -> ([ScreenSessionInfo], String?) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: session)
    process.arguments = ["list"]
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do {
      try process.run()
    } catch {
      return ([], "session not available: " + error.localizedDescription)
    }
    process.waitUntilExit()
    let outData = out.fileHandleForReading.readDataToEndOfFile()
    let text = String(data: outData, encoding: .utf8) ?? ""
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return ([], nil)
    }
    return (ScreenSessionsParser.parseSessionOutput(text), nil)
  }
}

// MARK: - Remote persistent session scanner

/// Scans GNU screen/tmux sessions on the currently-connected SSH connections
/// and publishes them as `ScreenSessionInfo` rows tagged with each session's
/// remote origin (its SSH config id + display label).
///
/// The scan only touches hosts that already have a connected SSH terminal
/// (`AppModel.connectedSSHSessions`) and reuses that session's
/// live exec channel — it never dials a throwaway SSH connection just to list
/// a host (confirmed scope decision 3). A host without tmux or screen simply
/// contributes nothing; a per-host failure is swallowed to an empty list
/// rather than folded into an error that blanks the whole remote section.
///
/// tmux/screen are macOS-only concern (the iOS app ships SSH + notes only).
@MainActor
@Observable
final class RemoteScreenSessionsScanner {
  /// The latest remote persistent session list. The sidebar renders these
  /// rows under their host in the Remote section; empty until the first scan.
  private(set) var sessions: [ScreenSessionInfo] = []
  /// The newest scan: an older one that ends later doesn't replace its list.
  @ObservationIgnored private var scanCount = 0
  /// The feature-flag source of truth. Injected so tests can gate on a
  /// hermetic store; production uses the shared store.
  private let features: KitFeatures<FeatureID>

  /// `features == nil` falls back to the app-wide shared store.
  init(features: KitFeatures<FeatureID>? = nil) {
    self.features = features ?? .shared
  }

  /// The remote list commands are the package's canonical strings (the tmux
  /// format matches the local poller, so both reuse `ScreenSessionsParser`).

  /// Lists screen/tmux sessions on every currently-connected SSH connection.
  /// Safe to call on the main thread: each remote exec is scheduled on the
  /// connection's NIO event loop (a background queue), so the main thread is
  /// never blocked waiting on a host. The @Sendable completions only stash
  /// raw stdout; all ScreenSessionInfo construction happens back on the main
  /// actor, which is the only safe place to touch these MainActor-default
  /// types.
  func scan(using model: AppModel) {
    // A scan dials the connected SSH transports — that is background work.
    // Never run it while the Screen feature is disabled.
    guard features.isOn(.screen) else { return }
    // One connection per host is enough.
    var hosts = Set<UUID>()
    let hostEntries: [(transport: SSHSession, origin: ScreenRemoteOrigin)] =
      model.connectedSSHSessions.compactMap { session in
        guard let config = model.kind(of: session).sshConfig, let transport = session.sshTransport,
              hosts.insert(config.id).inserted
        else { return nil }
        return (transport, ScreenRemoteOrigin(sshConfigID: config.id, displayName: config.displayName))
      }

    scanCount += 1
    let scan = scanCount
    let commands = Self.listCommands
    Task { @MainActor [weak self] in
      guard let self else { return }
      var collected: [ScreenSessionInfo] = []
      var seen = Set<String>()
      for (transport, origin) in hostEntries {
        for command in commands {
          let output = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            // No terminal: the listing's standard output alone. With one, an error went into the output
            // ("zsh:1: command not found: tmux" on a host without tmux) and the parser took it for a session.
            transport.runCommand(command, terminal: false) { result in
              // A failed tmux or session listing lists nothing. `screen -ls` exits 1 even when it lists sessions,
              // so its output always counts.
              if case .success(let r) = result, r.exitStatus == 0 || command == ScreenSessionsParser.screenListCommand {
                cont.resume(returning: r.stdout)
              } else {
                cont.resume(returning: nil)
              }
            }
          }
          guard let output else { continue }
          for info in ScreenSessionsParser.parse(command: command, text: output, origin: origin)
          where seen.insert(info.id).inserted {
            collected.append(info)
          }
        }
      }
      guard scan == self.scanCount else { return }
      self.sessions = collected
    }
  }

  /// Forgets the list, and what a scan under way finds: the feature went off.
  func stop() {
    scanCount += 1
    if !sessions.isEmpty { sessions = [] }
  }

  static var listCommands: [String] { [ScreenSessionsParser.tmuxListCommand, ScreenSessionsParser.screenListCommand, ScreenSessionsParser.sessionListCommand] }
}
#endif // os(macOS)
