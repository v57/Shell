#if os(macOS) || os(Windows) || os(Linux)
#if os(macOS)
import AppKit
#endif
#elseif os(iOS)
import UIKit
#endif
import ComponentKit
#if canImport(CoreData)
import CoreData
#endif
import CryptoKit
import Foundation
import Observation
import SwiftData
import SwiftUI
import ShellDatabaseEngines
import ShellKit
import ShellIntegrations
import VaultKit

/// Application-wide state: the list of terminal sessions, the sidebar
/// selection, and the persisted SSH connection store.
@MainActor
@Observable
final class AppModel {
  static let shared = AppModel()

  /// What the sidebar has focused: the KIND of row plus its id.
  ///
  /// The kind is the point. A bare `UUID?` forced every accessor to search
  /// `sessions`, then `notes`, then `history`, then `openedFiles` before it
  /// could tell what was selected, and the content area could only find the
  /// view to present by chaining one getter per collection
  /// (`mainSelectedSession` → `mainSelectedNote` → …). Naming the kind makes
  /// each lookup a single pass over ONE collection and lets the content area
  /// switch straight to the pane it presents.
  ///
  /// `.ssh`, `.screen`, `.web` and `.database` are ACTIVATION selections:
  /// those rows don't back a live session yet, so `activate(_:)` turns them
  /// into the session they open (or focuses the open one) and the content
  /// area presents nothing for them. Every other case is the resting state
  /// of an open item.
  nonisolated enum Selection: Hashable, Sendable {
    /// A live terminal session — the resting state of every open item: local
    /// and SSH shells, action runs, attached persistent sessions, open web
    /// pages and open database browsers.
    case session(UUID)
    /// A saved SSH connection row: activating it connects.
    case ssh(UUID)
    /// A persistent (screen/tmux) session row, keyed by its deterministic
    /// `ScreenSessionInfo.tagID` (stable across monitor refreshes):
    /// activating it attaches a terminal, or focuses the attached one.
    case screen(UUID)
    /// A saved web page row: activating it opens the page, or focuses the
    /// already-open one.
    case web(UUID)
    /// A saved database connection row: activating it opens the browser, or
    /// focuses the already-open one.
    case database(UUID)
    /// A row of an open database connection's tree (a table, a collection, a
    /// saved query, a query tab): the detail pane shows it in Database's
    /// interface (`databaseWindow`).
    case databaseItem(SidebarItem)
    /// A note in the main window's editor.
    case note(UUID)
    /// An archived history session in the history viewer.
    case history(UUID)
    /// A transient opened text file (macOS only).
    case openedFile(UUID)

    /// The id this selection carries. Every case carries exactly one, so this
    /// is the key the detached-window scene (`WindowGroup` id "detach", which
    /// presents by item id) and the detach badge work with.
    var itemID: UUID {
      switch self {
      case .session(let id), .ssh(let id), .screen(let id), .web(let id),
           .database(let id), .note(let id), .history(let id), .openedFile(let id):
        return id
      case .databaseItem(let item):
        return item.connectionID
      }
    }
  }
  
  /// Which features are on. Background surfaces and probes read `isOn(_:)`
  /// from here so a disabled feature never spawns work.
  private var features: KitFeatures<FeatureID> { .shared }
  /// The features that were on at the last look, to act on what changed (`followFeatures`).
  @ObservationIgnored private var featuresOn: Set<FeatureID> = []
  /// What was selected as its feature went off: selected again when it's back, if nothing else is.
  @ObservationIgnored private var selectionBeforeOff: Selection?
  
  var sessions: [TerminalSession] = []
  var selection: Selection? {
    didSet {
      let database = databaseSelection(for: selection)
      if database != databaseSelection { databaseSelection = database }
      // A note that's still empty as you leave it was never written: it doesn't stay as an "Untitled" row.
      guard case .note(let id) = oldValue, selection != oldValue, !isDetached(id), notes.isEmptyNote(id) else { return }
      notes.deleteNote(id)
    }
  }
  /// The selection as the Databases section sees it: a saved connection's row, an open database's session, or the
  /// connection of a row in its tree (`.database` of its id); nil for anything else. Set only when it changes, so
  /// switching terminals, notes or tables doesn't run that section again (it groups and sorts every connection).
  private(set) var databaseSelection: Selection?
  /// The directory browser (Files panel) model, driven by the selected
  /// session. Shared so both ContentView and ShellCommands can drive it.
  let directoryBrowser = DirectoryBrowserModel()
  var showingNewConnection = false
  /// The web session being edited in the sheet (nil = creating a new one).
  var editingWebSession: WebSession?
  var publicKeyError: String?
  
  #if os(macOS) || os(Windows) || os(Linux)
  /// Polls `screen -ls` for the sidebar's Screen section.
  var screenMonitor = ScreenSessionsMonitor()
  /// Local terminals running a `session` client, shown as that session.
  private var adoptedSessionClients: Set<UUID> = []
  /// Scans persistent sessions on the currently-connected SSH hosts and
  /// publishes them (tagged with their remote origin) so the sidebar can show
  /// them under their host.
  var remoteScreenScanner = RemoteScreenSessionsScanner()
  /// A new persistent session waiting for the answer to "Install session?" (`SessionInstallSheet`).
  var sessionInstallOffer: SessionInstallOffer?
  #endif
  #if os(macOS)
  /// The `session` daemon's LaunchAgent, which lets persistent sessions
  /// outlive Shell.
  let sessionAgent = SessionAgentModel()
  #endif

  /// The sidebar's encrypted Notes list (SwiftData-backed, lazy decryption).
  var notes: NotesStore

  #if os(macOS)
  /// Files dropped on a session, the terminal or Notes, waiting for the user to pick what to do with them (the
  /// drop dialog in ContentView; see FileDropActions.swift).
  var fileDropRequest: FileDropRequest?
  /// Why a drop could not be carried out (shown as an alert).
  var fileDropError: String?

  /// Transient, scratch opened-file documents (the sidebar "Text Files"
  /// section), edited in the content area. NOT persisted — cleared on app
  /// restart and when a file is closed via ⌘W — except files LINKED by a drop
  /// on Notes (`linkFile`), which reopen at launch. Kept entirely separate from
  /// `NotesStore` (an opened file is a scratch view, not a Notes item). See
  /// `OpenFilePane.swift`.
  private(set) var openedFiles: [OpenedFile] = []
  /// Monotonic guard so a stale off-main load can never overwrite newer
  /// content (bumped on every `openFile` call, including clears).
  private var openFileGeneration = 0
  /// Autosave bookkeeping: a deduped, debounced (5s, matching the Notes
  /// editor) write-through task per opened-file id. `updateOpenedFileText`
  /// schedules one; any pending write is flushed on close, scene-change, and
  /// app quit so the last keystrokes land on disk.
  private var openedFileSaveTasks: [UUID: Task<Void, Never>] = [:]
  /// The same debounce the Notes editor uses, so a file auto-saves 5s after
  /// the last keystroke (autosave, written through to the file — not a manual
  /// Save). Replaces the pane's original explicit Save (⌘S) UI.
  private static let openedFileSaveDelay: Duration = .seconds(5)
  #endif

  /// The sidebar's saved Actions (UserDefaults-backed).
  var actions = ActionsStore(defaults: ScreenshotDemo.isOn ? ScreenshotDemo.defaults : .standard)
  /// The sidebar's saved web sessions (UserDefaults-backed).
  var webSessions = WebSessionStore(defaults: ScreenshotDemo.isOn ? ScreenshotDemo.defaults : .standard)
  /// The live SSH-tunnel runtimes for OPEN ssh-owned web sessions, keyed by
  /// web session id. Created on connect (openWebSession), stopped and removed
  /// on teardown (removeSession). Plain web sessions have no entry.
  private(set) var webSessionRuntimes: [UUID: WebSessionRuntime] = [:]
  /// Encrypted local-session history. Active captures remain in memory until
  /// their terminal closes or the app terminates.
  var history = HistoryStore(
    fileURL: ScreenshotDemo.isOn ? ScreenshotDemo.historyFile : nil, loads: KitFeatures<FeatureID>.shared.isOn(.history))
  var historyMode = false
  /// The actions overlay (⌘R) and the New Action sheet.
  var showingActions = false
  var showingNewAction = false
  /// The Settings overlay (opened like the Actions overlay, not a separate
  /// window or sheet — see SettingsOverlayView).
  var showingSettings = false
  /// The ⌘E "insert into terminal" overlay.
  var showingCommandInsert = false
  /// The action being edited in the sheet (nil = creating a new one).
  var editingAction: Action?
  /// A new action the sheet starts from (a smart action added to Your
  /// actions); nil = a blank form.
  var newActionDraft: Action?
  var newActionCommands = ""
  var newActionTargetSSHConnectionID: UUID?

  // MARK: - Theme settings (persisted)

  /// UserDefaults keys for the theme settings (non-sensitive UI prefs).
  private static let appearanceModeKey = "appearanceMode"
  private static let disableTerminalBackgroundsKey = "disableTerminalBackgrounds"
  private static let terminalFontSizeKey = "terminalFontSize"
  private static let alwaysPersistentSessionsKey = "alwaysPersistentSessions"

  /// Forced color scheme for the whole window (see `appearanceMode.colorScheme`).
  var appearanceMode: AppearanceMode {
    didSet { UserDefaults.standard.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey) }
  }

  /// The terminals' text size, in points.
  var terminalFontSize: CGFloat {
    didSet { UserDefaults.standard.set(Double(terminalFontSize), forKey: Self.terminalFontSizeKey) }
  }

  /// When true, terminals stop drawing character backgrounds and replace
  /// low-contrast foreground colors with the default text color.
  var disableTerminalBackgrounds: Bool {
    didSet { UserDefaults.standard.set(disableTerminalBackgrounds, forKey: Self.disableTerminalBackgroundsKey) }
  }

  /// When true, new local terminals (⌘N, ⌘T, New Terminal, the launch
  /// terminal) open as persistent sessions (`session`, else tmux, else
  /// screen) that keep running after their terminal closes. Needs the Screen
  /// feature; without it terminals stay plain.
  var alwaysPersistentSessions: Bool {
    didSet { UserDefaults.standard.set(alwaysPersistentSessions, forKey: Self.alwaysPersistentSessionsKey) }
  }

  /// Ids of sessions and notes currently presented in their own detached
  /// window/scene (macOS `WindowGroup` id "detach", or a separate iPad scene).
  /// Mutated by detach/reattach and published via @Observable, so
  /// ContentView/SidebarView re-render when an item is detached or returned.
  var detachedIDs: Set<UUID> = []
  /// Those whose session closed as its feature went off: their windows close too.
  private(set) var closedDetachedIDs: Set<UUID> = []

  #if os(macOS)
  /// The app's primary window (the one hosting ContentView). The ⌘W key
  /// monitor uses it to route Window-close to session-close on the main window
  /// while letting detached-item windows close normally. Captured in
  /// ContentView.onAppear; nil until the main window has appeared.
  weak var mainWindow: NSWindow?
  #endif

  /// App-side kind per session id (the library session is transport-based
  /// and kind-agnostic). Written when a session is created, removed on
  /// removal — every session in `sessions` has an entry.
  private var sessionKinds: [UUID: ConnectionKind] = [:]
  /// Connections whose outcome has been heard.
  @ObservationIgnored private var saidConnections: Set<UUID> = []
  private var sessionCommands: [UUID: [SubmittedCommand]] = [:]
  private var localHistoryDrafts: [UUID: LocalHistoryDraft] = [:]
  private var selectionBeforeHistory: Selection?

  #if os(macOS) || os(Windows) || os(Linux)
  /// Project detection over the active directory with Code's CodeActions,
  /// driving the toolbar's smart-action Run/Stop controls. Per-directory
  /// results are encrypted-cached.
  let smartActions = SmartActionsCoordinator(cacheStore: SmartActionsStore())
  /// The schemes in the active directory, each with its actions (refreshed
  /// on directory change).
  private(set) var smartActionSchemes: [ActionScheme] = []
  /// The directory `smartActionSchemes` was computed for (nil = none active).
  private(set) var smartActionDirectory: URL?
  /// The "Open With" apps offered for the active directory (empty = none,
  /// e.g. no local terminal selected). Computed alongside the smart actions.
  private(set) var openWithKinds: [OpenWithKind] = []
  /// Monotonic counter bumped on every `refreshSmartActions` call (including
  /// clears) so an in-flight background scan from a previous directory is
  /// discarded as stale instead of overwriting newer results.
  private var smartActionsGeneration = 0
  /// In-memory display state per canonical directory path, published
  /// synchronously when a session switch revisits the directory — avoids
  /// waiting on the encrypted cache read (Secure Enclave round-trip) that
  /// makes the toolbar actions pop in late. Every background refresh
  /// revalidates (and replaces) the memoized result.
  private var smartActionResultMemo: [String: SmartActionResult] = [:]
  /// The currently running smart action per canonical directory path.
  /// One per directory — a new Run replaces it (stop first), Stop kills it.
  private var currentSmartActionByDirectory: [String: RunningSmartAction] = [:]
  /// A smart action's session, and which scheme and action it runs.
  private struct RunningSmartAction {
    let session: TerminalSession
    let schemeID: String
    let kind: ActionKind
  }
  /// Memoized smart-action display state for one directory (schemes plus the
  /// matching "Open With" apps).
  private struct SmartActionResult {
    let schemes: [ActionScheme]
    let openKinds: [OpenWithKind]
  }
  /// The Notarization sheet: shown by the first Export (or from the
  /// Distribute menu) until a Developer ID and a working notary profile are set.
  var notarizationSetup: NotarizationSetupRequest?
  private static let notaryProfileKey = "notarization.profile"
  /// The notarytool keychain profile Export passes as `NOTARY_PROFILE`; set by
  /// the Notarization sheet once it validated it. nil = not set up yet.
  var notaryProfile: String? = UserDefaults.standard.string(forKey: notaryProfileKey) {
    didSet { UserDefaults.standard.set(notaryProfile, forKey: Self.notaryProfileKey) }
  }
  #endif

  private struct LocalHistoryDraft {
    var commands: [SubmittedCommand] = []
    var capture: TerminalHistoryCapture
  }

  /// Opens Settings › Terminal (Shell menu: Appearance… ⌘⇧H).
  func showAppearanceSettings() {
    UserDefaults.standard.set(SettingsView.terminalPane, forKey: SettingsView.paneKey)
    showingSettings = true
  }

  /// Opens the create-action sheet (fresh form).
  func createAction(commands: String = "", from targetSession: TerminalSession? = nil) {
    editingAction = nil
    newActionDraft = nil
    newActionCommands = commands
    let session = targetSession ?? selectedSession
    if let session {
      switch kind(of: session) {
      case .ssh(let config):
        newActionTargetSSHConnectionID = config.id
      case .action(let spec):
        newActionTargetSSHConnectionID = spec.config?.id
      case .web(let web):
        newActionTargetSSHConnectionID = web.sshConfigID
      case .database(let connection):
        // A database session has no shell/SSH to run an action in.
        newActionTargetSSHConnectionID = connection.sshConfigID
      case .local, .screen:
        newActionTargetSSHConnectionID = nil
      }
    } else {
      newActionTargetSSHConnectionID = nil
    }
    showingNewAction = true
  }

  /// Opens the create-action sheet pre-filled with `action`.
  func editAction(_ action: Action) {
    editingAction = action
    newActionDraft = nil
    newActionCommands = ""
    newActionTargetSSHConnectionID = nil
    showingNewAction = true
  }
  
  private var connectionStore: SSHConfigStore
  /// Observable source of truth for saved SSH rows. Computed from the
  /// store so saves/reloads (including iCloud sync refreshes) flow through
  /// Observation automatically.
  var connections: [SSHConfig] { connectionStore.all }
  /// The device name of a saved connection that is a device on the user's Hub (see `SSHConfigStore.hubRoute`).
  func hubDeviceName(for config: SSHConfig) -> String? { connectionStore.hubDeviceName(for: config.id) }
  #if DEBUG
  /// Saves a demo host as a device on the user's Hub (`ScreenshotDemo`).
  func saveDemoHubDevice(_ config: SSHConfig) { connectionStore.saveDemoHubDevice(config) }
  #endif

  /// Persists the sidebar's saved database connections (SwiftData, shared
  /// container, encrypted — mirrors SSHConfigStore). Cheap `@Observable`
  /// accessor so SidebarView re-renders on save/reload.
  private var databaseStore: DatabaseConnectionStore
  var databaseConnections: [DatabaseConnection] { databaseStore.all }
  /// Database's interface for those connections (DatabaseUI): the live
  /// connections and their trees, browsers and query tabs, saved queries and
  /// the connection sheets. Their SSH tunnels go through Shell's own logins
  /// (`DatabaseTunnels`).
  private(set) var databases: DatabaseModel
  /// The main window's database navigation: the connection, table or query
  /// its detail pane shows (`Selection.databaseItem`), its sheets and its
  /// inspector.
  private(set) var databaseWindow: WindowModel
  /// Personal's database model, which makes the accounts' (`DatabaseModel.model(for:)`: shared folder, imported SSH
  /// keys and host keys).
  private let personalDatabases: DatabaseModel

  /// The account the main window shows (`VaultAccountScope`, ../Ideas/Accounts.md): its SSH hosts, database
  /// connections, notes and their passwords. Shell has one main window, so the window's account is the model's;
  /// `show(_:)` switches it. Device keys and accepted host keys stay Personal's: they describe this device and the
  /// servers, whoever works on them. Terminals, actions and web pages are the device's.
  private(set) var vault: Vault = .shared
  /// The stores of the accounts shown before, kept while Shell runs, so switching back finds their open databases.
  private var accountStores: [String: AccountStores] = [:]
  private struct AccountStores {
    let connections: SSHConfigStore
    let databaseConnections: DatabaseConnectionStore
    let notes: NotesStore
    let databases: DatabaseModel
    let databaseWindow: WindowModel
  }

  /// The iCloud registry of every device's public key (this device
  /// publishes on launch; other devices' keys power the authorized-keys
  /// panel).
  var deviceKeys: DeviceKeyStore
  /// The authorized-keys panel (key.2.on.ring button in the sidebar).
  var showingAuthorizedKeys = false
  var authorizedKeysTarget: AuthorizedKeysManager.Target?
  /// Message when the panel can't be opened (e.g. no SSH connections).
  var authorizedKeysError: String?

  private init() {
    appearanceMode = AppearanceMode(rawValue: UserDefaults.standard.string(forKey: Self.appearanceModeKey) ?? "") ?? .system
    disableTerminalBackgrounds = UserDefaults.standard.bool(forKey: Self.disableTerminalBackgroundsKey)
    terminalFontSize = (UserDefaults.standard.object(forKey: Self.terminalFontSizeKey) as? Double)
      .map { CGFloat($0) } ?? TerminalScreenView.defaultFontSize
    alwaysPersistentSessions = UserDefaults.standard.bool(forKey: Self.alwaysPersistentSessionsKey)
    // SSH hosts, database connections and device keys are the ones the v57 apps share through the vault
    // (../Vault), synced through iCloud and live across apps.
    connectionStore = SSHConfigStore()
    deviceKeys = DeviceKeyStore()
    databaseStore = DatabaseConnectionStore()
    // Saved queries and the optional DuckDB library live with Shell's data.
    let databases = DatabaseModel(
      folder: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Shell", isDirectory: true)
        .appendingPathComponent("Database", isDirectory: true),
      vault: .shared)
    self.databases = databases
    personalDatabases = databases
    databaseWindow = WindowModel(app: databases)
    DatabaseUI.accent = .accentColor
    // Notes are the ones the v57 apps share (Markdown keeps them as files).
    notes = NotesStore()
    // Hosts and connections saved by builds before the vault move into it once (never into the
    // screenshot demo's store).
    if !ScreenshotDemo.isOn, !ReviewRecording.isOn { LegacyImport.run(configs: connectionStore, databases: databaseStore) }
    configureDatabases()
    // Publish this device's identity key to iCloud (no-op when the Secure
    // Enclave key is unreachable, e.g. locked screen — retried when the
    // authorized-keys panel opens). Part of the Authorized Keys feature.
    if features.isOn(.authorizedKeys), !ScreenshotDemo.isOn, !ReviewRecording.isOn {
      deviceKeys.publishThisDevice()
    }
    featuresOn = Set(FeatureID.allCases.filter(features.isOn))
    #if os(macOS) || os(Windows) || os(Linux)
    // Start (or leave stopped) the persistent sessions' lists to match.
    configurePersistentSessions()
    // Start with a local terminal so the window is never empty, unless
    // Sessions is off (no shell may be spawned then). iOS has no local
    // terminals — it starts with just the sidebar (SSH + notes).
    if features.isOn(.sessions) {
      // Not the user's click, so it asks nothing.
      newTerminal(offersInstall: false)
    }
    #if os(macOS)
    // Files linked by a drop on Notes stay in the Text Files section.
    if !ScreenshotDemo.isOn { reopenLinkedFiles() }
    #endif
    #endif
    followFeatures()
  }

  #if os(macOS) || os(Windows) || os(Linux)
  #if DEBUG
  /// How many sessions are captured for the history now (`FeatureDriver`).
  var historyCaptures: Int { localHistoryDrafts.count }
  #endif

  /// Starts the persistent sessions' lists while their feature is on, stops them while it's off. Idempotent.
  private func configurePersistentSessions() {
    // The monitor lists the Mac's real screen/tmux sessions: never in the screenshot demo.
    if features.isOn(.screen), !ScreenshotDemo.isOn || ScreenshotDemo.flag("--persistent-sessions") {
      screenMonitor.onListed = { [weak self] in self?.adoptSessionClients() }
      screenMonitor.start()
      #if os(macOS)
      sessionAgent.refresh()
      #endif
    } else {
      screenMonitor.stop()
      remoteScreenScanner.stop()
    }
  }
  #endif

  // MARK: - Features

  /// Calls `featuresChanged` whenever a feature comes on or goes off, by whatever turned it: the settings' switches,
  /// their Undo, or a feature it needs.
  private func followFeatures() {
    let now = withObservationTracking {
      Set(FeatureID.allCases.filter(features.isOn))
    } onChange: { [weak self] in
      Task { @MainActor [weak self] in self?.followFeatures() }
    }
    guard now != featuresOn else { return }
    let before = featuresOn
    featuresOn = now
    featuresChanged(off: before.subtracting(now), on: now.subtracting(before))
  }

  /// The one owner of what a feature's switch does besides hiding it: what was open closes, its background work stops,
  /// and both start again when it's back. Its data is never touched.
  private func featuresChanged(off: Set<FeatureID>, on: Set<FeatureID>) {
    // The terminals themselves go on while Sessions is off; what is on screen is let go below.
    if off.contains(.history) {
      historyMode = false
      selectionBeforeHistory = nil
      localHistoryDrafts = [:]
    }
    #if os(macOS) || os(Windows) || os(Linux)
    if off.contains(.screen) {
      sessionInstallOffer = nil
      // A terminal `session` was started in is a plain terminal again.
      for id in adoptedSessionClients where sessionKinds[id] != nil { sessionKinds[id] = .local }
      adoptedSessionClients = []
      configurePersistentSessions()
    }
    if off.contains(.smartActions) {
      notarizationSetup = nil
      currentSmartActionByDirectory = [:]
    }
    #endif
    if off.contains(.ssh) { showingNewConnection = false }
    if off.contains(.web) { editingWebSession = nil }
    if off.contains(.actions) {
      showingActions = false
      showingNewAction = false
    }
    if off.contains(.authorizedKeys) { showingAuthorizedKeys = false }
    if off.contains(.notes) { notes.flush() }

    let shown = selection
    if let shown, featuresNeeded(by: shown).contains(where: off.contains) { selection = nil }
    for session in sessions where Self.closes(kind(of: session), turnedOff: off) {
      if isDetached(session.id) { closedDetachedIDs.insert(session.id) }
      removeSession(session.id)
    }
    if off.contains(.database) {
      databaseWindow.showsNewConnection = false
      databaseWindow.editingProfileID = nil
      databaseWindow.selection = nil
      // Those of the accounts shown before, too.
      for model in [databases] + accountStores.values.map(\.databases) {
        Task { @MainActor in await model.disconnectAll() }
      }
    }
    // A closed session hands the selection to the last one: not when that is out of the list as well.
    if let shown = selection, featuresNeeded(by: shown).contains(where: { !features.isOn($0) }) { selection = nil }
    if selection == nil, let shown, !off.isEmpty { selectionBeforeOff = shown }

    if on.contains(.history) {
      history.loadIfNeeded()
      for session in sessions where Self.isArchived(kind(of: session)) { startHistoryDraft(of: session) }
    }
    #if os(macOS) || os(Windows) || os(Linux)
    if on.contains(.screen) {
      configurePersistentSessions()
      refreshRemoteScreenSessions()
    }
    if off.contains(.smartActions) || on.contains(.smartActions) { refreshSmartActions(for: smartActionDirectory) }
    #endif
    if on.contains(.notes) { notes.refreshOnActivation() }
    if on.contains(.database) { databaseStore.refreshOnActivation() }
    if on.contains(.authorizedKeys), !ScreenshotDemo.isOn, !ReviewRecording.isOn { deviceKeys.publishThisDevice() }
    if !on.isEmpty, let hidden = selectionBeforeOff, featuresNeeded(by: hidden).allSatisfy(features.isOn) {
      selectionBeforeOff = nil
      if selection == nil, isThere(hidden) { selection = hidden }
    }
  }

  /// The features an item of the sidebar needs: with one of them off it isn't shown.
  func featuresNeeded(by selection: Selection) -> [FeatureID] {
    switch selection {
    case .session(let id): session(id).map { Self.featuresNeeded(by: kind(of: $0)) } ?? []
    case .ssh: [.ssh]
    case .screen: [.screen]
    case .web: [.web]
    case .database, .databaseItem: [.database]
    case .note: [.notes]
    case .history: [.history]
    case .openedFile: []
    }
  }

  static func featuresNeeded(by kind: ConnectionKind) -> [FeatureID] {
    switch kind {
    case .local: [.sessions]
    case .screen(let info): info.isRemote ? [.screen, .ssh] : [.screen]
    case .ssh: [.ssh]
    case .action(let spec): [spec.isSmart ? .smartActions : .actions]
    case .web: [.web]
    case .database: [.database]
    }
  }

  /// Whether a session ends as its feature goes off. A local terminal doesn't: what runs in it goes on, out of the
  /// list. A persistent session's terminal does, and the session itself keeps running.
  static func closes(_ kind: ConnectionKind, turnedOff off: Set<FeatureID>) -> Bool {
    kind != .local && featuresNeeded(by: kind).contains(where: off.contains)
  }

  /// The sessions whose work would end if `feature` (and what needs it) went off: connected servers and runs under
  /// way. The settings ask first.
  func sessionsEnding(with feature: FeatureID) -> [TerminalSession] {
    let off = Set(FeatureID.allCases.filter { $0 == feature || $0.needs.contains(feature) })
    return sessions.filter { session in
      let kind = kind(of: session)
      guard Self.closes(kind, turnedOff: off) else { return false }
      switch kind {
      case .ssh: return session.connectionState == .connected
      case .action: return session.isActionRunning
      // A persistent session goes on without its terminal; a page and a database are opened again.
      case .local, .screen, .web, .database: return false
      }
    }
  }

  /// Whether a selection still names something.
  private func isThere(_ selection: Selection) -> Bool {
    switch selection {
    case .session(let id): session(id) != nil
    case .note(let id): note(id) != nil
    case .history(let id): historySession(id) != nil
    // The others open what they name, and a table needs its connection.
    case .ssh, .screen, .web, .database, .databaseItem, .openedFile: false
    }
  }

  /// The live session with `id`, if it is open — one pass over `sessions`
  /// (the only collection that can hold it).
  func session(_ id: UUID) -> TerminalSession? {
    sessions.first { $0.id == id }
  }

  /// The note summary with `id`, if it exists (notes are decrypted lazily, so
  /// the summary — not the text — is what the sidebar and the editor's title
  /// need).
  func note(_ id: UUID) -> NotesStore.NoteSummary? {
    notes.notes.first { $0.id == id }
  }

  /// The archived history session with `id`, if it still exists.
  func historySession(_ id: UUID) -> HistorySession? {
    history.sessions.first { $0.id == id }
  }

  #if os(macOS)
  /// The transient opened text file with `id`, if it is still open.
  func openedFile(_ id: UUID) -> OpenedFile? {
    openedFiles.first { $0.id == id }
  }
  #endif

  /// The live terminal session behind the selection, if it points at one —
  /// the ONE selection→session resolution, used by the menus, the ⌘W/⌘N
  /// navigation and the action runner. Answers from the selection's case
  /// instead of scanning every collection for the id.
  var selectedSession: TerminalSession? {
    switch selection {
    case .session(let id):
      return session(id)
    case .databaseItem(let item):
      // A table or query of an open database is part of its session (⌘W
      // closes the connection, ⌘N opens it).
      return sessions.first { session in
        if case .database(let open) = kind(of: session) { return open.id == item.connectionID }
        return false
      }
    default:
      return nil
    }
  }

  /// The note currently focused in the main view, if any.
  var selectedNote: NotesStore.NoteSummary? {
    guard case .note(let id) = selection else { return nil }
    return note(id)
  }

  /// Routes a sidebar selection to the item it names. The sidebar's `List`
  /// writes the clicked row's `Selection` and nothing else: a saved SSH host
  /// connects, a persistent-session row attaches (or focuses) its terminal, a
  /// saved page or database row opens (or focuses) its browser. A selection
  /// that already names an open item is a no-op — it IS the presented pane.
  /// (This used to be the sidebar's job, and it had to look the raw id up in
  /// the connection store, the web store, the database store and the two
  /// screen lists in turn to discover which kind of row had been clicked.)
  func activate(_ selection: Selection) {
    switch selection {
    case .session(let id):
      // An open database shows its connection's overview.
      if let session = session(id), case .database(let connection) = kind(of: session) {
        showDatabaseItem(.connection(connection.id))
      }
    case .databaseItem(let item):
      showDatabaseItem(item)
    case .note, .history, .openedFile:
      break
    case .ssh(let id):
      if let config = connections.first(where: { $0.id == id }) {
        connect(to: config)
      }
    case .web(let id):
      if let web = webSessions.all.first(where: { $0.id == id }) {
        openOrFocusWebSession(web)
      }
    case .database(let id):
      if let connection = databaseConnections.first(where: { $0.id == id }) {
        openOrFocusDatabaseConnection(connection)
      }
    case .screen(let tagID):
      #if os(macOS) || os(Windows) || os(Linux)
      if let info = screenMonitor.sessions.first(where: { $0.tagID == tagID }) {
        attachOrFocus(info)
      } else if let info = remoteScreenSessions.first(where: { $0.tagID == tagID }),
                let config = connections.first(where: { $0.id == info.remoteOrigin?.sshConfigID }) {
        attachOrFocus(info, on: config)
      }
      #else
      // iOS renders no persistent-session rows (no local multiplexer, no
      // remote scanner), so a `.screen` selection can't occur there.
      _ = tagID
      #endif
    }
  }

  /// The selection a saved web page's sidebar row tags with: the OPEN page's
  /// session when there is one (so the row highlights while its WebView is
  /// up), else the page's own id — an activation selection that opens it.
  func rowSelection(for web: WebSession) -> Selection {
    if let live = liveWebSession(for: web) { return .session(live.id) }
    return .web(web.id)
  }

  /// The selection a saved database connection's sidebar row tags with: the
  /// open browser's session when there is one, else the connection's own id
  /// (activating that opens the browser). Same convention as the web rows.
  func rowSelection(for connection: DatabaseConnection) -> Selection {
    if let live = liveDatabaseSession(for: connection) { return .session(live.id) }
    return .database(connection.id)
  }

  #if os(macOS) || os(Windows) || os(Linux)
  /// The selection a persistent session's sidebar row tags
  /// with: the attached terminal's session when one is open (so the row
  /// highlights while its terminal is up), else the row's stable `tagID` —
  /// an activation selection that attaches (or focuses) a terminal.
  func rowSelection(forScreen info: ScreenSessionInfo) -> Selection {
    if let attached = attachedSession(toScreen: info) { return .session(attached.id) }
    return .screen(info.tagID)
  }
  #endif

  #if os(macOS) || os(Windows) || os(Linux)
  /// Focuses the open terminal attached to `info`, or attaches a new one.
  /// Focusing (rather than multi-attaching) keeps the persistent session's
  /// state honest — a second client would leave it "Attached" after either
  /// one closes. A remote row is identified by its origin host.
  private func attachOrFocus(_ info: ScreenSessionInfo, on config: SSHConfig? = nil) {
    if let existing = attachedSession(toScreen: info) {
      selection = .session(existing.id)
    } else if let config {
      attach(toRemoteScreen: info, on: config)
    } else {
      attach(toScreen: info)
    }
  }
  #endif

  /// The selection that focuses the item with `id` — its kind is not known to
  /// the caller (a detached window or the detach badge reports a bare id), so
  /// resolve it against the two detachable collections (sessions, notes).
  private func selection(forItemID id: UUID) -> Selection {
    note(id) == nil ? .session(id) : .note(id)
  }

  /// The selection that can be detached (a session or a note), nil when
  /// nothing detachable is selected. Drives the "Detach Session/Note" menu
  /// command: its enabled state and which item the ⌘⇧D toggle acts on. An
  /// item stays detachable while detached, so ⌘⇧D again returns it.
  var selectedDetachable: Selection? {
    switch selection {
    case .session, .note:
      return selection
    default:
      return nil
    }
  }

  // MARK: - Detached windows (macOS + iPad)

  /// Whether `id` is currently presented in its own detached window/scene.
  func isDetached(_ id: UUID) -> Bool { detachedIDs.contains(id) }

  /// Marks `id` as detached (presented in its own window/scene) and republishes.
  func markDetached(_ id: UUID) { detachedIDs.insert(id) }

  /// Returns `id` to the main window (removes it from the detached set).
  func markAttached(_ id: UUID) { detachedIDs.remove(id) }

  /// Flips the detached state for `id`.
  func toggleDetached(_ id: UUID) {
    if detachedIDs.contains(id) { detachedIDs.remove(id) } else { detachedIDs.insert(id) }
  }

  /// Called when a detached window/scene is closed via its own close button
  /// (not the ⌘⇧D toggle or the sidebar return badge). Closing the window
  /// destroys the scene but previously left the id in `detachedIDs`, so the
  /// main window treated the item as still detached while it had no window —
  /// the content area presented nothing and the item was stuck. This returns
  /// it to the main window: remove from `detachedIDs` and select it so it
  /// reappears and is focusable. An empty note is deleted (mirrors the ⌘W
  /// close behavior).
  func handleDetachedWindowClosed(_ id: UUID) {
    guard detachedIDs.contains(id) else { return }
    markAttached(id)
    // A detached empty note is deleted just like an empty note closed with
    // ⌘W — look it up by id (not by the current selection, which may have
    // moved on while the detached window was up).
    if note(id) != nil, notes.isEmptyNote(id) {
      deleteNote(id)
      return
    }
    let item = selection(forItemID: id)
    // Its feature went off, which closed the window.
    if featuresNeeded(by: item).allSatisfy(features.isOn), isThere(item) { selection = item }
  }
  
  /// The app-side kind of a session. Registered at creation, dropped on
  /// removal — never nil for a live session (fallback .local keeps the
  /// switches exhaustive).
  func kind(of session: TerminalSession) -> ConnectionKind {
    sessionKinds[session.id] ?? .local
  }

  /// The action spec behind an action session, nil for other kinds.
  func actionSpec(for session: TerminalSession) -> ActionSpec? {
    if case .action(let spec) = kind(of: session) { return spec }
    return nil
  }
  
  /// The name shown in the window title and sidebar: the user-given name
  /// if set, else a kind-based default (numbered for multiple SSH
  /// connections to the same server).
  func displayName(for session: TerminalSession) -> String {
    if let customName = session.customName {
      return customName
    }
    switch kind(of: session) {
    case .local:
      return defaultLocalName(for: session)
    case .screen(let info):
      let name = displayName(forScreen: info)
      return name == info.shortName ? info.name : name
    case .action(let spec):
      return spec.action.name
    case .ssh(let config):
      let number = (shellSessions(for: config).firstIndex { $0.id == session.id } ?? 0) + 1
      return "\(config.displayName) #\(number)"
    case .web(let web):
      return webDisplayName(for: web)
    case .database(let connection):
      return connection.displayName
    }
  }

  /// The name shown for a web page (window title and sidebar row): the saved
  /// name, else the page's URL, else a generic label while the address field is
  /// still empty (a page started from a host's "Web Session" item has neither
  /// until the first load). The STORE is the source of truth rather than the
  /// open session's `.web` snapshot: an auto-name derived from the page's HTML
  /// `<title>` (`autoNameWebSession`) lands in the store after load, while the
  /// snapshot was captured at open time.
  func webDisplayName(for web: WebSession) -> String {
    let saved = webSessions.all.first { $0.id == web.id } ?? web
    if !saved.name.isEmpty { return saved.name }
    return saved.url.isEmpty ? String(localized: "Web Session") : saved.url
  }

  /// Names a web page from the loaded page's HTML `<title>` — the naming hook
  /// for a page that was opened with no name prompt. Only a SAVED page with a
  /// URL and no name yet is named, and a user-given name (the Edit… sheet) is
  /// never overwritten, so renaming a page stops the auto-naming for it.
  func autoNameWebSession(_ web: WebSession, pageTitle: String) {
    let title = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty else { return }
    guard let saved = webSessions.all.first(where: { $0.id == web.id }),
          !saved.url.isEmpty, saved.name.isEmpty
    else { return }
    var updated = saved
    updated.name = title
    webSessions.save(updated)
  }

  /// Whether a saved web page is still blank — no URL and no name, i.e. it was
  /// started from a host's "Web Session" item and never used.
  func isBlankWebSession(_ web: WebSession) -> Bool {
    guard let saved = webSessions.all.first(where: { $0.id == web.id }) else { return false }
    return saved.url.isEmpty && saved.name.isEmpty
  }

  /// Default name for a local terminal: the basename of the directory the
  /// shell currently sits in (follows `cd`, like the window subtitle),
  /// so a terminal opened in a project reads as its folder. Falls back
  /// to "Local" while no child/cwd is available (starting, closed,
  /// unmounted root) — the pre-existing label.
  /// A persistent session's name: the one the user gave it, else its directory's. An attached terminal knows the
  /// live directory; the monitor knows the rest, up to its last refresh.
  func displayName(forScreen info: ScreenSessionInfo) -> String {
    let attached = attachedSession(toScreen: info)?.remoteCurrentDirectory?.path
    #if os(macOS) || os(Windows) || os(Linux)
    return info.displayName(inDirectory: attached ?? screenMonitor.directories[info.id])
    #else
    return info.displayName(inDirectory: attached)
    #endif
  }

  private func defaultLocalName(for session: TerminalSession) -> String {
    guard
      let directory = session.currentDirectory,
      directory.path != "/"
    else { return String(localized: "Local") }
    return directory.lastPathComponent
  }
  
  // MARK: - Insert into terminal (⌘E)

  /// Sends `text` into `session`'s output stream (written to the child's
  /// input, echoed to stdout). With `sendAsSeparateCommands` (default
  /// true), newlines are translated to carriage returns so a multi-line
  /// paste runs each line in the shell. With it false, newlines go through
  /// as literal `\n` — the text is pasted verbatim.
  func insertCommandText(_ text: String, into session: TerminalSession, sendAsSeparateCommands: Bool = true) {
    guard !text.isEmpty else { return }
    let translated = sendAsSeparateCommands
      ? text.replacingOccurrences(of: "\n", with: "\r")
      : text
    session.send(translated)
  }

  // MARK: - Sessions
  
  #if os(macOS) || os(Windows) || os(Linux)
  /// A new terminal the user asked for: a persistent session when
  /// `alwaysPersistentSessions` is on (and the Screen feature is), else a
  /// plain local terminal. `directory` starts its shell there.
  /// `offersInstall`: see `createScreenSession`.
  func newTerminal(in directory: String? = nil, offersInstall: Bool = true) {
    guard features.isOn(.sessions) else { return }
    if alwaysPersistentSessions && features.isOn(.screen) {
      createScreenSession(in: directory, offersInstall: offersInstall)
    } else {
      addLocalTerminal(in: directory)
    }
  }

  @discardableResult
  func addLocalTerminal(in directory: String? = nil) -> TerminalSession {
    if historyMode {
      historyMode = false
      selectionBeforeHistory = nil
    }
    // `directory` (⌘T) starts the shell there instead of in the home
    // directory; nil keeps the default home-dir launch.
    let session = TerminalSession(session: .zsh(in: directory, startSize: TerminalSession.lastLaidOutGridSize))
    sessionKinds[session.id] = .local
    registerCapture(for: session, archiveLocally: true)
    sessions.append(session)
    selection = .session(session.id)
    return session
  }
  #endif

  #if os(macOS) || os(Windows) || os(Linux)
  /// ⌘T: opens a new terminal (`newTerminal`) whose shell starts in the SAME
  /// directory as the selected session's current working directory.
  /// Falls back to the home directory when the selected session has no
  /// local cwd (SSH/action/screen, or still starting).
  func openTerminalInSameDirectoryAsSelected() {
    newTerminal(in: selectedSession?.currentDirectory?.path)
  }
  #endif

  @discardableResult
  func connect(to config: SSHConfig) -> TerminalSession {
    connectionStore.save(config)
    // A dropped link (host rebooting, network gone) is dialed again with a
    // fresh SSHSession until the host answers; the terminal keeps its
    // scrollback. A shell the user ends (`exit`) just closes.
    let session = TerminalSession(
      transport: SSHSession(config: config, startSize: TerminalSession.lastLaidOutGridSize),
      startupMessage: "Connecting to \(ScreenshotDemo.shownHost(of: config))…",
      reconnect: { SSHSession(config: config, unattended: true) }
    )
    sessionKinds[session.id] = .ssh(config)
    registerCapture(for: session, archiveLocally: false)
    sessions.append(session)
    selection = .session(session.id)
    sayConnection(of: session)
    #if os(macOS) || os(Windows) || os(Linux)
    scanWhenConnected(session)
    #endif
    return session
  }

  /// Opens a saved web session: a live TerminalSession whose CONTENT is a
  /// SwiftUI WebView (ContentView branches on the `.web` kind). The transport
  /// is inert — it only reports `.connected` so the sidebar/toolbar treat the
  /// session as live — and the WebView loads the stored URL. For an ssh-owned
  /// session the port-forward utility (a sibling task) later redirects the
  /// WebView at the host's localhost via a local tunnel. Web sessions never
  /// register a terminal capture, so they don't land in local history.
  @discardableResult
  func openWebSession(_ web: WebSession) -> TerminalSession {
    if historyMode {
      historyMode = false
      selectionBeforeHistory = nil
    }
    // An ssh-owned web page is reachable only through a local port-forward to
    // the SSH host's localhost. Create + start the runtime here (the connect
    // path) so the tunnel lifecycle is tied to the session's connect/disconnect
    // behavior; removeSession stops it. A plain web page needs no runtime, and
    // neither does an ssh-owned page with no URL yet — there is nothing to
    // tunnel to, so the runtime starts on the first URL commit (the reconnect
    // in `updateWebSessionURL` routes back through here).
    if web.sshConfigID != nil, !web.url.isEmpty {
      let config = connections.first { $0.id == web.sshConfigID }
      let runtime = WebSessionRuntime(web: web, config: config)
      webSessionRuntimes[web.id] = runtime
      runtime.start()
    }
    let session = TerminalSession(transport: WebSessionTransport())
    sessionKinds[session.id] = .web(web)
    sessions.append(session)
    selection = .session(session.id)
    return session
  }

  /// Opens a blank local web session with no URL configured: creates an empty
  /// `WebSession`, opens it like any saved page (so it is selected), and leaves
  /// the address bar empty for the user to type into. Unlike a host-bound page
  /// this does NOT persist a saved session up front — the user types a URL and
  /// presses Return to navigate, and `updateWebSessionURL` persists on the first
  /// commit (which is also what names the row, from the page's title). Used by
  /// the Local section's "Web Session" menu item.
  @discardableResult
  func openEmptyWebSession() -> TerminalSession {
    openWebSession(WebSession())
  }

  /// Opens a NEW ssh-owned web page immediately — no setup sheet: saves a blank
  /// `WebSession` bound to `config` (so its row appears under that host straight
  /// away) and opens it, focused, with the URL field still empty. The user types
  /// the page's address into the toolbar's URL field; committing it persists the
  /// URL and starts the SSH local port-forward, and the loaded page then names
  /// the row from its HTML `<title>` (`autoNameWebSession`). Used by the SSH
  /// config row's "Web Session" menu items.
  @discardableResult
  func openNewWebSession(on config: SSHConfig) -> TerminalSession {
    let web = WebSession(sshConfigID: config.id)
    webSessions.save(web)
    return openWebSession(web)
  }

  /// The live SSH-tunnel runtime for `web`, if the page is open and ssh-owned.
  /// Feeds the WebSessionDetailView's tunneled URL / error state.
  func webSessionRuntime(for web: WebSession) -> WebSessionRuntime? {
    webSessionRuntimes[web.id]
  }

  /// The live terminal session currently rendering `web`, if any — lets the
  /// sidebar row show an open dot and makes Open focus the existing page
  /// instead of launching a duplicate (same convention as the screen rows).
  func liveWebSession(for web: WebSession) -> TerminalSession? {
    sessions.first { session in
      if case .web(let open) = kind(of: session) { return open.id == web.id }
      return false
    }
  }

  /// Opens a saved web session, or focuses the one already open.
  func openOrFocusWebSession(_ web: WebSession) {
    if let live = liveWebSession(for: web) {
      selection = .session(live.id)
    } else {
      openWebSession(web)
    }
  }

  /// Reopens a web session: closes any open page and starts a fresh one.
  /// The WebView cannot be reloaded in place from here, so the open session
  /// is dropped and a new one opened at the same URL.
  func reconnectWebSession(_ web: WebSession) {
    if let live = liveWebSession(for: web) { removeSession(live.id) }
    openWebSession(web)
  }

  /// Changes which SSH host an open (or saved) web session is tunnelled
  /// through, or clears the tunnel entirely ("None (open directly)"). Persists
  /// the new `sshConfigID` via `webSessions.save`, and if the page is currently
  /// open tears the live runtime down and reopens it so the local port-forward
  /// targets the newly selected host (or the plain no-ssh path when nil).
  func updateWebSessionSSH(_ web: WebSession, to sshConfigID: UUID?) {
    guard web.sshConfigID != sshConfigID else { return }
    var updated = web
    updated.sshConfigID = sshConfigID
    webSessions.save(updated)
    // Reconnect only if the page is open; a saved-but-closed session just
    // persists the new binding for the next open (openWebSession reads it).
    if liveWebSession(for: web) != nil {
      reconnectWebSession(updated)
    }
  }

  /// Updates a web session's URL in place and, if the page is open, reloads
  /// it at the new address. A reconnect rebuilds the WebView (and, for an
  /// ssh-owned session, retargets the local port-forward at the new host URL)
  /// so the loaded page matches the address bar. A saved-but-closed session
  /// only persists the new URL for the next open.
  func updateWebSessionURL(_ web: WebSession, to newURL: String) {
    let trimmed = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, web.url != trimmed else { return }
    var updated = web
    updated.url = trimmed
    webSessions.save(updated)
    if liveWebSession(for: web) != nil {
      reconnectWebSession(updated)
    }
  }

  /// Deletes a saved web session and closes any open page bound to it.
  func deleteWebSession(_ web: WebSession) {
    if let live = liveWebSession(for: web) { removeSession(live.id) }
    webSessions.remove(web.id)
  }

  #if os(macOS) || os(Windows) || os(Linux)
  /// The terminals with a live connection to a host: its shells first, then
  /// the ones attached to a persistent session there. This is the ONLY set the
  /// remote persistent-session scanner iterates — it never dials a connection
  /// from a saved (possibly disconnected) config (confirmed scope decision 3).
  var connectedSSHSessions: [TerminalSession] {
    let connected = sessions.filter { $0.connectionState == .connected }
    let shells = connected.filter { kind(of: $0).shellConfigID != nil }
    let attached = connected.filter { session in
      guard case .screen(let info) = kind(of: session) else { return false }
      return info.isRemote
    }
    return shells + attached
  }

  /// Lists the host's persistent sessions once `session` has connected to it.
  private func scanWhenConnected(_ session: TerminalSession) {
    let state = withObservationTracking {
      session.connectionState
    } onChange: { [weak self, weak session] in
      Task { @MainActor in
        if let self, let session { self.scanWhenConnected(session) }
      }
    }
    // Also after a dropped link is back: the host may have restarted.
    if state == .connected { refreshRemoteScreenSessions() }
  }

  /// The remote persistent session rows scanned from currently-connected SSH
  /// connections (empty until a scan). The sidebar renders these under their
  /// host (`persistentSessions(on:)`).
  var remoteScreenSessions: [ScreenSessionInfo] {
    // A disabled Screen feature never scans, so publish an empty list.
    guard features.isOn(.screen) else { return [] }
    return remoteScreenScanner.sessions
  }

  /// The persistent sessions on a host, or on this computer (nil), in the order their rows show: the listed ones, then
  /// those open in a terminal here that no listing has yet (a new `session` starts after the listing its terminal
  /// asks for), or that none can have any more (the host's other terminals are closed).
  func persistentSessions(on config: SSHConfig?) -> [ScreenSessionInfo] {
    guard features.isOn(.screen) else { return [] }
    var shown =
      config == nil ? screenMonitor.sessions : remoteScreenSessions.filter { $0.remoteOrigin?.sshConfigID == config?.id }
    for session in sessions {
      guard case .screen(let info) = kind(of: session), info.remoteOrigin?.sshConfigID == config?.id,
        !shown.contains(where: { $0.id == info.id })
      else { continue }
      shown.append(info)
    }
    return shown
  }

  /// Re-scans the connected SSH hosts for persistent sessions. Called when a
  /// connection opens and by the sidebar's remote-refresh control. Safe on the
  /// main thread — each remote exec is scheduled on its connection's NIO
  /// event loop, so the main thread is never blocked.
  func refreshRemoteScreenSessions() {
    // A remote scan dials every connected SSH host — background work that
    // must not run while the Screen feature is disabled.
    guard features.isOn(.screen) else { return }
    remoteScreenScanner.scan(using: self)
  }
  #endif
  #if os(macOS) || os(Windows) || os(Linux)
  /// Opens a local terminal attached to an existing persistent session
  /// (`screen -x` for screen, `tmux attach` for tmux).
  /// `directory` starts a `session` session that doesn't exist yet there.
  @discardableResult
  func attach(toScreen info: ScreenSessionInfo, startingIn directory: String? = nil) -> TerminalSession {
    // tmux attach when tmux is installed; otherwise screen -x (screen
    // ships with macOS). LocalPTYTransport.tmux is nil without tmux.
    let session: TerminalSession
    if info.kind == .session, let transport = LocalPTYTransport.session(info.name, in: directory, startSize: TerminalSession.lastLaidOutGridSize) {
      // session-tool: `session <name>` is create-or-attach, so attaching
      // here both (re)attaches to a live session and creates a missing one.
      session = TerminalSession(session: transport)
    } else if info.kind == .tmux, let transport = LocalPTYTransport.tmux(info.name) {
      session = TerminalSession(session: transport)
    } else {
      session = TerminalSession(session: .screen(info.name))
    }
    session.exitHandler = { [weak self, weak session] _ in
      guard let id = session?.id else { return }
      // The client can exit because the shell ended (`exit`) or because it
      // detached. In both cases the app-side attachment is finished; the
      // monitor refresh decides whether the persistent backend row remains.
      self?.removeSession(id)
      self?.screenMonitor.refresh()
    }
    sessionKinds[session.id] = .screen(info)
    registerCapture(for: session, archiveLocally: false)
    sessions.append(session)
    selection = .session(session.id)
    screenMonitor.refresh()  // the session just flipped to Attached
    return session
  }

  /// Opens a terminal attached to a persistent session running on
  /// a connected SSH host. The transport is a NEW `SSHSession` whose exec
  /// command is the remote attach (`ScreenSessionInfo.attachCommand`), exactly like a remote action session — PTY + exec over the
  /// authenticated connection. Mirrors local `attach(toScreen:)`: the kind is
  /// `.screen` (carrying the remote origin) and the exit handler reconciles by
  /// removing the app-side client and re-scanning the remote persistent list.
  @discardableResult
  func attach(toRemoteScreen info: ScreenSessionInfo, on config: SSHConfig) -> TerminalSession {
    let session = TerminalSession(
      transport: SSHSession(config: config, execCommand: info.attachCommand, startSize: TerminalSession.lastLaidOutGridSize),
      startupMessage: "Attaching to \(config.displayName)…"
    )
    session.exitHandler = { [weak self, weak session] _ in
      guard let id = session?.id else { return }
      // The client detached or its shell ended; the app-side attachment is
      // finished. The remote scan decides whether the persistent backend row
      // remains (it does — the session keeps running on the host).
      self?.removeSession(id)
      self?.refreshRemoteScreenSessions()
    }
    sessionKinds[session.id] = .screen(info)
    registerCapture(for: session, archiveLocally: false)
    sessions.append(session)
    selection = .session(session.id)
    scanWhenConnected(session)  // the session just flipped to Attached
    return session
  }

  /// The live SSH transport for `config`, if one of its terminals is
  /// connected. One-shot execs (remote persistent create/close) reuse this
  /// authenticated channel — the scanner never dials a throwaway connection.
  private func liveSSHTransport(for config: SSHConfig) -> SSHSession? {
    connectedSSHSessions
      .first { $0.sshTransport?.config.id == config.id }?
      .sshTransport
  }

  /// True when `config` has a live, connected SSH terminal whose exec channel
  /// can run one-shot commands. Gates the context menu's Persistent Session
  /// item (a remote create must run on an already-connected host).
  func hasLiveSSHConnection(to config: SSHConfig) -> Bool {
    liveSSHTransport(for: config) != nil
  }

  /// Manual refresh of every persistent-session list: the local multiplexers
  /// AND the connected SSH hosts' screen/tmux sessions. With the 5s auto-poll
  /// disabled this is the sidebar's "Refresh Sessions" action; attach/close
  /// events still refresh their own lists on top of this.
  func refreshPersistentSessions() {
    guard features.isOn(.screen) else { return }
    screenMonitor.refresh()
    refreshRemoteScreenSessions()
  }

  /// Creates a NEW persistent session on a connected SSH host and opens a
  /// terminal attached to it — the remote analogue of `createScreenSession()`:
  /// with the host's `session` tool when it has one, else (once
  /// `sessionInstallOffer` was answered) with tmux or screen.
  func createRemoteScreenSession(on config: SSHConfig, offersInstall: Bool = true) {
    guard features.isOn(.screen),
          let transport = liveSSHTransport(for: config) else { return }
    transport.runCommand(ScreenSessionsParser.sessionListCommand, terminal: false) { [weak self] result in
      Task { @MainActor [weak self] in
        guard let self else { return }
        // A failed connection falls through: the tmux create reports it.
        let run = try? result.get()
        if let run, run.exitStatus == 0 {
          // `session <name>` creates or attaches, so the name must be a new one: the listing is from just now.
          let listed = ScreenSessionsParser.parseSessionOutput(run.stdout).map(\.shortName)
          let name = ScreenSessionsParser.nextSessionName(
            existing: Set(listed + self.persistentSessions(on: config).map(\.shortName)))
          let origin = ScreenRemoteOrigin(sshConfigID: config.id, displayName: config.displayName)
          self.attach(
            toRemoteScreen: ScreenSessionInfo(name: name, pid: 0, state: "attached", kind: .session, remoteOrigin: origin),
            on: config)
        } else if offersInstall, run?.exitStatus == 127, SessionInstallOffer.Place.host(config).isOffered {
          self.sessionInstallOffer = SessionInstallOffer(place: .host(config))
        } else {
          self.createRemoteMultiplexerSession(on: config)
        }
      }
    }
  }

  /// Creates a persistent session on a host without `session`. The create runs
  /// as one-shot execs over the live connection (never a
  /// throwaway dial): tmux when the host has it, falling back to screen when
  /// tmux is absent (exec exit 127). The name is auto-generated from the
  /// sessions last scanned on that host; failures surface as a screen-action
  /// alert.
  private func createRemoteMultiplexerSession(on config: SSHConfig) {
    guard let transport = liveSSHTransport(for: config) else { return }
    let origin = ScreenRemoteOrigin(sshConfigID: config.id, displayName: config.displayName)
    let name = ScreenSessionsParser.nextSessionName(existing: Set(persistentSessions(on: config).map(\.shortName)))
    // tmux first; exit 127 = command not found -> screen fallback below.
    transport.runCommand("tmux new-session -d -s \(name)") { [weak self] result in
      Task { @MainActor [weak self] in
        guard let self else { return }
        switch result {
        case .failure(let error):
          self.screenSessionActionError("tmux new-session failed: \(error.localizedDescription)")
        case .success(let run):
          if run.exitStatus == 0 {
            self.attachAfterRemoteCreate(name: name, kind: .tmux, config: config, origin: origin)
          } else if run.exitStatus == 127, let transport = self.liveSSHTransport(for: config) {
            transport.runCommand("screen -dmS \(name)") { [weak self] result in
              Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .failure(let error):
                  self.screenSessionActionError("screen -dm failed: \(error.localizedDescription)")
                case .success(let run):
                  if run.exitStatus == 0 {
                    self.attachAfterRemoteCreate(name: name, kind: .screen, config: config, origin: origin)
                  } else {
                    self.screenSessionActionError(
                      "tmux is not installed on \(config.displayName) and screen exited \(run.exitStatus)."
                    )
                  }
                }
              }
            }
          } else {
            self.screenSessionActionError(
              "Creating a persistent session on \(config.displayName) failed: tmux exited \(run.exitStatus)."
            )
          }
        }
      }
    }
  }

  /// Refreshes the remote list and attaches to the just-created session. The
  /// scanner can lag the create by a beat (exec + re-list round-trips), so
  /// poll briefly; once the window is exhausted the attach runs against a
  /// constructed row (by then the host's screen/tmux socket is up).
  private func attachAfterRemoteCreate(
    name: String,
    kind: PersistentSessionKind,
    config: SSHConfig,
    origin: ScreenRemoteOrigin,
    attempts: Int = 6
  ) {
    refreshRemoteScreenSessions()
    if let info = remoteScreenSessions.first(where: {
      $0.remoteOrigin?.sshConfigID == config.id && $0.shortName == name && $0.kind == kind
    }) {
      attach(toRemoteScreen: info, on: config)
      return
    }
    guard attempts > 0 else {
      attach(
        toRemoteScreen: ScreenSessionInfo(name: name, pid: 0, state: "detached", kind: kind, remoteOrigin: origin),
        on: config
      )
      return
    }
    Task { @MainActor [weak self] in
      try? await Task.sleep(nanoseconds: 250_000_000)
      self?.attachAfterRemoteCreate(
        name: name, kind: kind, config: config, origin: origin, attempts: attempts - 1
      )
    }
  }

  /// Surfaces a remote persistent-session failure through the monitor's alert
  /// (the sidebar already presents `screenMonitor.actionError`).
  private func screenSessionActionError(_ message: String) {
    screenMonitor.actionError = ScreenActionError(
      title: String(localized: "Could not create persistent session"),
      message: message
    )
  }
  #endif
  
  /// Every running session bound to a connection, in creation order — SHELL
  /// sessions, terminals attached to its persistent sessions AND the
  /// host-bound web pages / database connections tunnelled
  /// through it (`ConnectionKind.sshConfigID` is non-nil for all four). This is
  /// the sidebar SECTION grouping, used to pick ⌘W/⌘N neighbors. To emit the
  /// host's terminal rows use `shellSessions(for:)` instead: rendering this set
  /// as rows duplicates every web page and database connection, which have their
  /// own row views.
  func sessions(for config: SSHConfig) -> [TerminalSession] {
    sessions.filter { kind(of: $0).sshConfigID == config.id }
  }

  /// The SSH SHELL sessions for a connection, in creation order — the rows the
  /// Remote section emits under the host, and the basis for the `#N` numbering
  /// in `displayName`. Uses `shellConfigID`, not `sshConfigID`, so an open
  /// host-bound web page or database connection neither adds a duplicate row nor
  /// shifts the numbering.
  func shellSessions(for config: SSHConfig) -> [TerminalSession] {
    sessions.filter { kind(of: $0).shellConfigID == config.id }
  }


  /// Sets a session's sidebar name; empty input restores the default.
  func renameSession(_ id: UUID, to name: String) {
    guard let session = sessions.first(where: { $0.id == id }) else { return }
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    session.customName = trimmed.isEmpty ? nil : trimmed
  }
  
  func removeSession(_ id: UUID) {
    archiveLocalSession(id)
    // Tear down an ssh-owned web session's tunnel on disconnect/teardown.
    if let session = sessions.first(where: { $0.id == id }),
       case .web(let web) = kind(of: session) {
      webSessionRuntimes.removeValue(forKey: web.id)?.stop()
    }
    // Tear down a database session's engine lifecycle on close.
    var databaseID: UUID?
    if let session = sessions.first(where: { $0.id == id }),
       case .database(let connection) = kind(of: session) {
      databaseID = connection.id
      disconnectDatabaseSession(connection)
    }
    sessions.first(where: { $0.id == id })?.close()
    sessions.removeAll { $0.id == id }
    sessionKinds.removeValue(forKey: id)
    sessionCommands.removeValue(forKey: id)
    let showsClosedDatabase: Bool =
      if case .databaseItem(let item) = selection { item.connectionID == databaseID } else { false }
    if selection == .session(id) || showsClosedDatabase {
      selection = lastShownSession.map { .session($0.id) }
    }
  }

  /// The newest session the sidebar lists: what the page falls back to. One whose feature is off runs unseen.
  private var lastShownSession: TerminalSession? { sessions.last(where: isShown) }

  /// Whether the features a session belongs to are on.
  func isShown(_ session: TerminalSession) -> Bool {
    Self.featuresNeeded(by: kind(of: session)).allSatisfy(features.isOn)
  }

  /// Terminates every running action session shown in the sidebar's Running
  /// section. Iterates only over `actionSessions`, so local/ssh/screen/web/
  /// database sessions are left untouched.
  func closeAllActionSessions() {
    for id in actionSessions.map(\.id) {
      removeSession(id)
    }
  }
  
  // MARK: - Section navigation (⌘W / ⌘N)
  
  /// The sessions shown in the same sidebar section as `session`, in
  /// sidebar display order. Local terminals list in creation order; the
  /// local persistent sessions list in monitor order; the
  /// Remote section lists each connection's running sessions in the
  /// connection store's order.
  func sectionSessions(containing session: TerminalSession) -> [TerminalSession] {
    switch kind(of: session) {
    case .local:
      return sessions.filter { kind(of: $0) == .local }
    case .screen(let info):
      // One on a host is in the Remote section, with the host's shells.
      if info.isRemote { return connections.flatMap { sessions(for: $0) } }
      #if os(macOS) || os(Windows) || os(Linux)
      return persistentSessions(on: nil).compactMap { attachedSession(toScreen: $0) }
      #else
      return []
      #endif
    case .ssh:
      return connections.flatMap { sessions(for: $0) }
    case .action:
      return sessions.filter { if case .action = kind(of: $0) { return true }; return false }
    case .web(let web):
      // Group web sessions with everything sharing their SSH host (or, for a
      // plain web session, with the local-nil set) so ⌘W/⌘N navigates them
      // alongside the connections they belong to.
      return sessions.filter { kind(of: $0).sshConfigID == web.sshConfigID }
    case .database:
      // Database sessions share their connection's section: all DB rows group
      // together for ⌘W/⌘N, mirroring the Remote section.
      return sessions.filter { if case .database = kind(of: $0) { return true }; return false }
    }
  }
  
  /// Creates a new session in the same section as `session`: a local
  /// terminal for local (`newTerminal`), a duplicate connection for SSH, a
  /// brand-new persistent session on the same machine for screen.
  /// `offersInstall`: see `createScreenSession`.
  #if os(macOS) || os(Windows) || os(Linux)
  @discardableResult
  func newSession(
    inSameSectionAs session: TerminalSession, kind sectionKind: ConnectionKind? = nil, offersInstall: Bool = true
  ) -> TerminalSession {
    switch sectionKind ?? kind(of: session) {
    case .local, .action:
      newTerminal(offersInstall: offersInstall)
      return sessions.last ?? session
    case .screen(let info):
      if let config = connections.first(where: { $0.id == info.remoteOrigin?.sshConfigID }) {
        guard hasLiveSSHConnection(to: config) else { return connect(to: config) }
        createRemoteScreenSession(on: config, offersInstall: offersInstall)
      } else {
        createScreenSession(offersInstall: offersInstall)
      }
      return sessions.last ?? session
    case .ssh(let config):
      return connect(to: config)
    case .web(let web):
      return openWebSession(web)
    case .database(let connection):
      return openOrFocusDatabaseConnection(connection)
    }
  }
  #else
  @discardableResult
  func newSession(inSameSectionAs session: TerminalSession, kind sectionKind: ConnectionKind? = nil) -> TerminalSession? {
    // iOS: no local terminals — SSH sessions duplicate their connection,
    // web sessions reopen the page, database rows reopen their browser,
    // anything else opens the New Connection sheet.
    switch sectionKind ?? kind(of: session) {
    case .ssh(let config):
      return connect(to: config)
    case .web(let web):
      return openWebSession(web)
    case .database(let connection):
      return openOrFocusDatabaseConnection(connection)
    default:
      showingNewConnection = true
      return selectedSession
    }
  }
  #endif

  /// ⌘N: new session in the same section as the current selection
  /// (new local terminal when nothing is selected).
  #if os(macOS) || os(Windows) || os(Linux)
  func newSessionInSameSection() {
    if let session = selectedSession {
      newSession(inSameSectionAs: session)
    } else {
      newTerminal()
    }
  }
  #else
  @discardableResult
  func newSessionInSameSection() -> TerminalSession? {
    if let session = selectedSession {
      return newSession(inSameSectionAs: session)
    }
    showingNewConnection = true
    return nil
  }
  #endif

  #if os(macOS)
  // MARK: - Opened files (sidebar "Text Files")

  /// Opens `url` as a read-write scratch document. If the file is already
  /// open it is merely selected (existing edits are preserved). The content
  /// is loaded off the main thread and published back on the main actor, with
  /// a monotonic generation guard so a stale load can never clobber newer
  /// content. Non-UTF8 and oversized files are surfaced as a read-only notice.
  /// This is the entry point for `.textFile(url:)` from
  /// `application(_:openFiles:)`.
  func openFile(_ url: URL, select: Bool = true) {
    if let existing = openedFiles.first(where: { $0.url == url }) {
      if select { selection = .openedFile(existing.id) }
      return
    }
    openFileGeneration += 1
    let generation = openFileGeneration
    var opened = OpenedFile(url: url, loadGeneration: generation)
    openedFiles.append(opened)
    if select { selection = .openedFile(opened.id) }
    Task.detached(priority: .userInitiated) {
      let content = Self.loadContent(of: url)
      Task { @MainActor in
        self.applyLoadedContent(id: opened.id, generation: generation, content: content)
      }
    }
  }

  private nonisolated static func loadContent(of url: URL) -> (text: String?, notice: String?) {
    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    if size > Self.maxEditableFileBytes {
      return (nil, "This file is too large to edit safely (\(Self.maxEditableFileBytes / 1024 / 1024) MB). Shown read-only.")
    }
    guard let data = try? Data(contentsOf: url) else {
      return (nil, "The file could not be read.")
    }
    guard let text = String(data: data, encoding: .utf8) else {
      return (nil, "The file is not UTF-8 text and can't be edited.")
    }
    return (text, nil)
  }

  private static let maxEditableFileBytes = 2 * 1024 * 1024

  private func applyLoadedContent(
    id: UUID,
    generation: Int,
    content: (text: String?, notice: String?)
  ) {
    guard let idx = openedFiles.firstIndex(where: { $0.id == id }),
          openedFiles[idx].loadGeneration == generation else { return }
    openedFiles[idx].isLoaded = true
    if let notice = content.notice {
      openedFiles[idx].loadNotice = notice
      openedFiles[idx].text = ""
    } else if let text = content.text {
      openedFiles[idx].text = text
    }
  }

  func updateOpenedFileText(_ text: String, for id: UUID) {
    guard let idx = openedFiles.firstIndex(where: { $0.id == id }) else { return }
    guard openedFiles[idx].text != text else { return }
    openedFiles[idx].text = text
    openedFiles[idx].isDirty = true
    scheduleOpenedFileSave(id, text: text)
  }

  /// Notes-style autosave: writes the edit buffer through to the file 5s
  /// after the last keystroke (the same debounce the Notes editor uses),
  /// cancelling any earlier pending write so rapid typing doesn't thrash
  /// the disk. The pane no longer exposes an explicit Save — the user asked
  /// for write-through autosave, not manual Save.
  private func scheduleOpenedFileSave(_ id: UUID, text: String) {
    openedFileSaveTasks[id]?.cancel()
    openedFileSaveTasks[id] = Task { [weak self] in
      try? await Task.sleep(for: Self.openedFileSaveDelay)
      guard !Task.isCancelled else { return }
      self?.writeOpenedFile(id, text: text)
    }
  }

  private func writeOpenedFile(_ id: UUID, text: String) {
    guard let idx = openedFiles.firstIndex(where: { $0.id == id }) else { return }
    let file = openedFiles[idx]
    guard file.canEdit else { return }
    do {
      try text.write(to: file.url, atomically: true, encoding: .utf8)
      openedFiles[idx].isDirty = false
    } catch {
      openedFiles[idx].loadNotice = "Could not save: \(error.localizedDescription)"
    }
  }

  /// Flushes every pending opened-file autosave immediately (scene change,
  /// app quit). Mirrors `NotesStore.flush()`.
  func flushOpenedFiles() {
    for (id, task) in openedFileSaveTasks {
      task.cancel()
      if let file = openedFiles.first(where: { $0.id == id }) {
        writeOpenedFile(id, text: file.text)
      }
    }
    openedFileSaveTasks.removeAll()
  }

  /// Closes a file, flushing any pending autosave so the final edits land on
  /// disk before the pane goes away.
  func closeOpenedFile(_ id: UUID) {
    openedFileSaveTasks[id]?.cancel()
    openedFileSaveTasks[id] = nil
    guard let idx = openedFiles.firstIndex(where: { $0.id == id }) else { return }
    let file = openedFiles[idx]
    if file.canEdit {
      try? file.text.write(to: file.url, atomically: true, encoding: .utf8)
    }
    openedFiles.remove(at: idx)
    unlinkFile(file.url)
    let next = openedFiles.indices.contains(idx) ? openedFiles[idx].id : openedFiles.last?.id
    selection = next.map { .openedFile($0) }
  }
  #endif

/// ⌘W: closes the selected session (quitting persistent sessions like
  /// the toolbar does), then selects the previous session in the same
  /// section — the next one when it was the first, a persistent session
  /// nothing is attached to when it was the only one and there is one to go
  /// to (`detachedScreenSession`), else a fresh session in that section.
  func closeSelectedSessionAndSelectNeighbor() {
    // ⌘W with a note focused closes the note editor — and, if the note is
    // empty (never typed into), deletes it so it doesn't linger as
    // "Untitled". A note with content is left intact (non-destructive).
    if let note = selectedNote {
      if notes.isEmptyNote(note.id) {
        deleteNote(note.id)
        return
      }
      selection = nil
      return
    }
    #if os(macOS)
    // ⌘W with an opened file focused closes it, flushing any pending
    // autosave first (the file is write-through, so nothing is lost).
    if case .openedFile(let fileID) = selection, let file = openedFile(fileID) {
      closeOpenedFile(file.id)
      return
    }
    #endif
    #if os(macOS) || os(Windows) || os(Linux)
    // A client that exited since the last listing doesn't speak for its session.
    adoptSessionClients()
    #endif
    guard let session = selectedSession else { return }
    // ⌘W on a web page that never got a URL (started from an SSH host's
    // "Web Session" item and left blank) drops its saved entry too, so it
    // doesn't linger as an unnamed row. A page that got a URL is kept — by then
    // it has an auto-name from its title, or the user's own name.
    if case .web(let web) = kind(of: session), isBlankWebSession(web) {
      webSessions.remove(web.id)
    }
    // Read before it closes: a closed session has no kind any more, and would
    // read as local.
    let closedKind = kind(of: session)
    let section = sectionSessions(containing: session)
    let index = section.firstIndex { $0.id == session.id } ?? 0
    
    if case .screen(let info) = closedKind {
      #if os(macOS) || os(Windows) || os(Linux)
      if info.isRemote {
        // Remote sessions live on the SSH host; closing the attached terminal
        // detaches our client (and closes the session on the host via SSH).
        closeRemoteScreenSession(info)
      } else {
        closeScreenSession(info)
      }
      #else
      removeSession(session.id)
      #endif
    } else {
      removeSession(session.id)
    }
    
    let remaining = section.filter { kept in kept.id != session.id && sessions.contains { $0.id == kept.id } }
    if remaining.isEmpty {
      #if os(macOS) || os(Windows) || os(Linux)
      if let detached = detachedScreenSession(after: closedKind) {
        attachOrFocus(detached, on: connections.first { $0.id == detached.remoteOrigin?.sshConfigID })
        return
      }
      // Closing one asks nothing about the one that takes its place.
      newSession(inSameSectionAs: session, kind: closedKind, offersInstall: false)
      #else
      newSession(inSameSectionAs: session, kind: closedKind)
      #endif
    } else {
      selection = .session(remaining[max(0, min(index - 1, remaining.count - 1))].id)
    }
  }

  #if os(macOS) || os(Windows) || os(Linux)
  /// The persistent session ⌘W goes to after closing the last terminal of
  /// `closed`, nil when a new session should open instead: for a persistent
  /// session, another one on the same machine with nothing attached; for a
  /// local terminal, the same when new terminals are persistent anyway. Skips
  /// password-protected ones, which would stop at a password prompt.
  private func detachedScreenSession(after closed: ConnectionKind) -> ScreenSessionInfo? {
    let candidates: [ScreenSessionInfo]
    switch closed {
    case .screen(let info):
      candidates =
        (info.isRemote
        ? remoteScreenSessions.filter { $0.remoteOrigin?.sshConfigID == info.remoteOrigin?.sshConfigID }
        : screenMonitor.sessions).filter { $0.name != info.name }
    case .local where alwaysPersistentSessions && features.isOn(.screen):
      candidates = screenMonitor.sessions
    default:
      return nil
    }
    return candidates.first { !$0.isProtected && attachedSession(toScreen: $0) == nil }
  }
  #endif
  
  /// The id of the running session for a connection, if any.
  func sessionID(for config: SSHConfig) -> UUID? {
    sessions.first { kind(of: $0).sshConfigID == config.id }?.id
  }
  
  /// The open terminal attached to a screen session, if any. Screen
  /// sessions are identified by name AND origin: local sessions match on
  /// "pid.name"; remote sessions additionally match on the SSH config id,
  /// so two hosts that each run a session named the same don't collide.
  func attachedSession(toScreen info: ScreenSessionInfo) -> TerminalSession? {
    sessions.first { session in
      guard case .screen(let attached) = kind(of: session) else { return false }
      guard attached.name == info.name else { return false }
      // Local rows match local attachments; remote rows match attachments on
      // the same host (same origin config id).
      switch (attached.remoteOrigin, info.remoteOrigin) {
      case (nil, nil):
        return true
      case let (a?, b?):
        return a.sshConfigID == b.sshConfigID
      default:
        return false
      }
    }
  }
  
  #if os(macOS) || os(Windows) || os(Linux)
  /// Renames a local persistent session. Its open terminals stay attached, and
  /// follow the new name: they match their sidebar row by the stored info's name.
  func renameScreenSession(_ info: ScreenSessionInfo, to newName: String) {
    screenMonitor.rename(info, to: newName) { [weak self] renamed in
      guard let self else { return }
      for session in sessions {
        if case .screen(let attached) = kind(of: session), attached.id == info.id {
          sessionKinds[session.id] = .screen(renamed)
        }
      }
    }
  }

  /// Creates a new persistent session (`session`, else tmux, else screen)
  /// whose shell starts in `directory` (nil = home) and immediately opens a
  /// terminal attached to it, so the new session is usable at once.
  /// Without the `session` tool it first offers to install it (`sessionInstallOffer`), unless `offersInstall` is
  /// false: the session isn't the user's own request, or the offer was answered.
  func createScreenSession(in directory: String? = nil, offersInstall: Bool = true) {
    guard features.isOn(.screen) else { return }
    if offersInstall, ScreenSessionsMonitor.sessionPath() == nil {
      let place = SessionInstallOffer.Place.thisComputer(directory: directory)
      if place.isOffered {
        sessionInstallOffer = SessionInstallOffer(place: place)
        return
      }
    }
    screenMonitor.createSession(in: directory) { [weak self] info in
      self?.attach(toScreen: info, startingIn: directory)
    }
  }

  /// A local terminal the user started `session` in is that session's terminal:
  /// otherwise the listing would show the session as another tab, and opening it
  /// would attach a second client. It's a plain terminal again once the client
  /// exits and leaves the shell at its prompt.
  func adoptSessionClients() {
    for id in adoptedSessionClients {
      guard let session = sessions.first(where: { $0.id == id }) else {
        adoptedSessionClients.remove(id)
        continue
      }
      if session.foregroundArguments.flatMap(ScreenSessionsParser.sessionClientName) == nil {
        adoptedSessionClients.remove(id)
        sessionKinds[id] = .local
      }
    }
    for session in sessions where kind(of: session) == .local {
      guard let name = session.foregroundArguments.flatMap(ScreenSessionsParser.sessionClientName),
        let info = screenMonitor.sessions.first(where: { $0.kind == .session && $0.name == name }),
        attachedSession(toScreen: info) == nil
      else { continue }
      sessionKinds[session.id] = .screen(info)
      adoptedSessionClients.insert(session.id)
    }
  }

  /// Creates the session `offer` was about, once it's answered: with `session` when it was installed, else with tmux
  /// or screen.
  func createSession(after offer: SessionInstallOffer) {
    #if os(macOS)
    sessionAgent.refresh()
    #endif
    switch offer.place {
    case .thisComputer(let directory): createScreenSession(in: directory, offersInstall: false)
    case .host(let config): createRemoteScreenSession(on: config, offersInstall: false)
    }
  }

  /// Closes a persistent session for good: quits it on the machine via
  /// `screen -S <name> -X quit` / `tmux kill-session -t <name>` (which
  /// kills every attached client, including our own), then removes the
  /// app-side terminals attached to it.
  func closeScreenSession(_ info: ScreenSessionInfo) {
    screenMonitor.quit(info)
    let attached = sessions.filter { session in
      if case .screen(let attached) = kind(of: session) {
        return attached.id == info.id
      }
      return false
    }
    for session in attached {
      removeSession(session.id)
    }
  }

  /// Closes a persistent session running on a connected SSH host: quits it on
  /// the host via the connection's live SSH exec channel (`screen -S <name> -X
  /// quit` / `tmux kill-session -t <name>`), then removes the app-side
  /// terminals attached to it. If the connection dropped or the session is
  /// already gone, the exec is a no-op and we only remove our own attachment.
  func closeRemoteScreenSession(_ info: ScreenSessionInfo) {
    if let origin = info.remoteOrigin,
       let config = connections.first(where: { $0.id == origin.sshConfigID }),
       let transport = liveSSHTransport(for: config) {
      // One-shot exec on the already-connected channel; the result is not
      // surfaced (a missing session is the normal outcome here).
      transport.runCommand(info.quitCommand) { _ in }
    }
    let attached = sessions.filter { session in
      if case .screen(let attached) = kind(of: session) {
        return attached.id == info.id
      }
      return false
    }
    for session in attached {
      removeSession(session.id)
    }
    refreshRemoteScreenSessions()
  }
  #endif
  
  func deleteConnection(_ config: SSHConfig) {
    connectionStore.remove(config.id)
    let toRemove = sessions.filter { kind(of: $0).sshConfigID == config.id }
    for session in toRemove {
      removeSession(session.id)
    }
    if selection == .ssh(config.id) {
      selection = lastShownSession.map { .session($0.id) }
    }
    SSHKeychain.deletePassword(account: config.passwordAccount)
  }

  /// Persists an EDITED connection in place (same id, so the sidebar row
  /// and any running sessions keep referring to the same connection).
  /// Unlike `connect(to:)` it does not open a session.
  func updateConnection(_ config: SSHConfig) {
    connectionStore.save(config)
  }

  /// What the vault tries after a connection's own addresses, when it reaches one of the user's devices (the
  /// connection editor shows them read-only).
  func automaticAddresses(for config: SSHConfig) -> [AutomaticAddress] {
    connectionStore.automaticAddresses(for: config)
  }

  // MARK: - Accounts

  /// Shows an account's hosts, database connections and notes (the window's `VaultAccountScope`). The account shown
  /// before keeps its stores and open databases; a selection that belongs to it is cleared, so nothing of one
  /// account stays on screen in another.
  func show(_ vault: Vault) {
    guard vault !== self.vault else { return }
    notes.flush()
    accountStores[self.vault.accountID] = AccountStores(
      connections: connectionStore, databaseConnections: databaseStore, notes: notes, databases: databases,
      databaseWindow: databaseWindow)
    let stores =
      accountStores[vault.accountID].flatMap { $0.databases.vault === vault ? $0 : nil }
      ?? {
        let databases = personalDatabases.model(for: vault)
        return AccountStores(
          connections: SSHConfigStore(vault: vault), databaseConnections: DatabaseConnectionStore(vault: vault),
          notes: NotesStore(vault: vault), databases: databases, databaseWindow: WindowModel(app: databases))
      }()
    if let selection, !isDevice(selection) { self.selection = nil }
    self.vault = vault
    connectionStore = stores.connections
    databaseStore = stores.databaseConnections
    notes = stores.notes
    databases = stores.databases
    databaseWindow = stores.databaseWindow
    configureDatabases()
  }

  /// Whether a selection is the device's (a local terminal, a persistent session, history, an opened file) rather
  /// than the shown account's.
  private func isDevice(_ selection: Selection) -> Bool {
    switch selection {
    case .screen, .history, .openedFile:
      return true
    case .session(let id):
      guard let session = sessions.first(where: { $0.id == id }) else { return false }
      switch kind(of: session) {
      case .local: return true
      case .screen(let info): return !info.isRemote
      case .action(let spec): return spec.config == nil
      case .ssh, .web, .database: return false
      }
    case .ssh, .web, .database, .databaseItem, .note:
      return false
    }
  }

  // MARK: - Database connections

  /// Hooks Database's interface up to Shell: tunnels through Shell's own SSH
  /// logins, the tree's selection into the sidebar's, and a connection
  /// closed from its menu into its session.
  private func configureDatabases() {
    databases.opener = { [unowned self] profile, credentials, tunnelClosed in
      try await DatabaseTunnels.open(
        profile, credentials: credentials, configs: connections, hosts: databases.vault.hosts,
        tunnelClosed: tunnelClosed)
    }
    databaseWindow.onSelect = { [weak self] item in
      if let item { self?.databaseWindowSelected(item) }
    }
    databases.onDisconnect = { [weak self] id in
      guard let self else { return }
      if let session = sessions.first(where: { session in
        if case .database(let open) = self.kind(of: session) { return open.id == id }
        return false
      }) {
        removeSession(session.id)
      }
      // A connection opened again starts from its overview.
      if databaseWindow.selection?.connectionID == id { databaseWindow.selection = nil }
    }
  }

  /// Shows a tree row (or a connection's overview) in the detail pane.
  private func showDatabaseItem(_ item: SidebarItem) {
    if case .connection = item {} else if let connection = findDatabaseConnection(item.connectionID) {
      openOrFocusDatabaseConnection(connection, selects: false)
    }
    if databaseWindow.selection != item { databaseWindow.selection = item }
  }

  /// Follows a selection made inside Database's interface (a new query tab, a
  /// foreign key's table, Connect in a connection's menu) in the sidebar.
  private func databaseWindowSelected(_ item: SidebarItem) {
    let target: Selection
    if case .connection(let id) = item {
      guard let connection = findDatabaseConnection(id) else { return }
      target = .session(openOrFocusDatabaseConnection(connection, selects: false).id)
    } else {
      if let connection = findDatabaseConnection(item.connectionID) {
        openOrFocusDatabaseConnection(connection, selects: false)
      }
      target = .databaseItem(item)
    }
    if selection != target { selection = target }
  }

  /// The saved connection with `id`.
  func databaseConnection(_ id: UUID) -> DatabaseConnection? {
    databaseConnections.first { $0.id == id }
  }

  /// The saved connection with `id`, re-reading the shared records once for
  /// one the sheet has just added (the vault's change notice is still on its
  /// way). Not for views: the re-read changes the list.
  private func findDatabaseConnection(_ id: UUID) -> DatabaseConnection? {
    if let connection = databaseConnection(id) { return connection }
    databaseStore.refreshOnActivation()
    return databaseConnection(id)
  }

  /// The New Connection sheet of Database's interface, going through `config`
  /// when given (a host's Database item).
  func newDatabaseConnection(through config: SSHConfig? = nil) {
    let host = config.flatMap { config in
      databases.vault.hosts.first { (UUID(uuidString: $0.id) ?? stableUUID($0.id)) == config.id }
    }
    databaseWindow.newConnection(through: host)
  }

  /// Database's sample shop (`DatabaseModel.openSample`): a small SQLite database made on this device, opened here,
  /// so the database browser can be tried with no server.
  func openSampleDatabase() {
    Task { @MainActor in
      let profile = await databases.openSample()
      if let connection = findDatabaseConnection(profile.id) { openOrFocusDatabaseConnection(connection) }
    }
  }

  /// The Edit Connection sheet for a saved connection.
  func editDatabaseConnection(_ connection: DatabaseConnection) {
    databaseWindow.editingProfileID = connection.id
  }

  /// Deletes a saved database connection: closes it, then removes the record,
  /// its password and its saved queries.
  func deleteDatabaseConnection(_ connection: DatabaseConnection) {
    if let session = liveDatabaseSession(for: connection) {
      removeSession(session.id)
    }
    databases.delete(connection.id)
  }

  /// Renames a saved database connection in place (same id, so the sidebar row
  /// and an open connection keep referring to it). Empty or whitespace-only
  /// input resets the name to the engine display name, matching the
  /// displayName fallback.
  func renameDatabaseConnection(_ connection: DatabaseConnection, to name: String) {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    databases.rename(connection.id, to: trimmed.isEmpty ? connection.engine.displayName : trimmed)
  }

  /// Opens a saved database connection (or focuses the open one): a live
  /// session backed by the inert transport stands for it in the sidebar, and
  /// Database's interface connects. `selects: false` opens it without
  /// leaving the current page (expanding its row, picking one of its tables).
  @discardableResult
  func openOrFocusDatabaseConnection(_ connection: DatabaseConnection, selects: Bool = true) -> TerminalSession {
    if let open = liveDatabaseSession(for: connection) {
      databases.connection(for: connection.id).expanded.insert(LiveConnection.rootID)
      if selects { selection = .session(open.id) }
      return open
    }
    let session = TerminalSession(transport: DatabaseTransport())
    sessionKinds[session.id] = .database(connection)
    sessions.append(session)
    if selects { selection = .session(session.id) }
    let live = databases.connection(for: connection.id)
    live.expanded.insert(LiveConnection.rootID)
    Task { @MainActor in await live.connect() }
    return session
  }

  /// The live terminal session standing for `connection`, if it is open —
  /// lets the sidebar row show an open dot and makes Open focus the existing
  /// connection instead of launching a duplicate (same convention as web rows).
  private func databaseSelection(for selection: Selection?) -> Selection? {
    switch selection {
    case .database: selection
    case .databaseItem(let item): .database(item.connectionID)
    case .session(let id):
      if let session = session(id), case .database = kind(of: session) { selection } else { nil }
    default: nil
    }
  }

  func liveDatabaseSession(for connection: DatabaseConnection) -> TerminalSession? {
    sessions.first { session in
      if case .database(let open) = kind(of: session) { return open.id == connection.id }
      return false
    }
  }

  /// Whether the open connection `id` lives in its own detached window.
  func isDatabaseDetached(_ id: UUID) -> Bool {
    guard let connection = databaseConnection(id), let session = liveDatabaseSession(for: connection) else {
      return false
    }
    return isDetached(session.id)
  }

  /// Closes + removes a database session (used by delete and by the sidebar
  /// close affordance). Keeps the saved row intact.
  func closeDatabaseSession(_ connection: DatabaseConnection) {
    if let session = liveDatabaseSession(for: connection) {
      removeSession(session.id)
    }
  }

  /// Closes the engine connection: its tree, browsers and query tabs go with it.
  private func disconnectDatabaseSession(_ connection: DatabaseConnection) {
    if databaseWindow.selection?.connectionID == connection.id { databaseWindow.selection = nil }
    Task { @MainActor in await databases.disconnect(connection.id) }
  }

  /// Reorders the sidebar's database section (drag-to-reorder).
  func moveDatabaseConnection(from source: IndexSet, to destination: Int) {
    var reordered = databaseStore.all
    reordered.move(fromOffsets: source, toOffset: destination)
    databaseStore.reorder(reordered)
  }

  /// Duplicates a database connection: a new record copying every field and
  /// the saved passwords, named "<name> Copy".
  func duplicateDatabaseConnection(_ source: DatabaseConnection) {
    databases.duplicate(source.id)
  }

  /// Saves a database connection without opening it (the screenshot demo's).
  func saveDatabaseConnection(_ connection: DatabaseConnection, password: String? = nil) {
    databaseStore.save(connection, password: password)
  }

  #if DEBUG
  /// Saves a demo connection as if it had last connected `usedAgo` seconds ago (`ScreenshotDemo`).
  func saveDemoDatabaseConnection(_ connection: DatabaseConnection, usedAgo: TimeInterval?) {
    databaseStore.saveDemo(connection, lastUsed: usedAgo.map { Date(timeIntervalSinceNow: -$0) })
  }
  #endif

  // MARK: - Public keys
  
  /// Copies this device's public key (`publicKeyLine`) to the pasteboard.
  func copyPublicKey() {
    do { KitPasteboard.copy(try publicKeyLine()) } catch { publicKeyError = error.localizedDescription }
  }

  /// The Secure Enclave key's public key as an OpenSSH authorized_keys line. Generates the key on first use.
  func publicKeyLine() throws -> String {
    let key = try SSHKeychain.loadOrCreateDefaultKey()
    let profile = Vaults.shared.profile(for: Vaults.shared.account(id: vault.accountID) ?? .personal)
    return SSHKeychain.publicKeyOpenSSHLine(for: key, comment: AuthorizedKeysView.deviceKeyComment(profile))
  }

  func publicKeyFingerprint() -> String? {
    guard let key = try? SSHKeychain.loadOrCreateDefaultKey() else { return nil }
    return SSHKeychain.publicKeyFingerprint(for: key)
  }
  
  // MARK: - Notes
  
  /// Creates a new note and focuses it in the main view.
  @discardableResult
  func newNote() -> NotesStore.NoteSummary {
    let note = notes.addNote()
    selection = .note(note.id)
    return note
  }

  /// Deletes a note (and its file); selects the previous note when the
  /// deleted one was focused.
  func deleteNote(_ id: UUID) {
    notes.deleteNote(id)
    if selection == .note(id) {
      selection = notes.notes.first.map { .note($0.id) }
    }
  }

  // MARK: - Local history and command transcripts

  func toggleHistoryMode() {
    if historyMode {
      historyMode = false
      if case .session(let previous) = selectionBeforeHistory, session(previous) != nil {
        selection = .session(previous)
      } else {
        let fallback = sessions.first { kind(of: $0) == .local } ?? lastShownSession
        selection = fallback.map { .session($0.id) }
      }
      selectionBeforeHistory = nil
    } else {
      if selectedSession != nil { selectionBeforeHistory = selection }
      historyMode = true
      selection = history.sessions.first.map { .history($0.id) }
    }
  }

  func deleteHistorySession(_ id: UUID) {
    history.remove(id)
    if selection == .history(id) {
      selection = history.sessions.first.map { .history($0.id) }
    }
    // Deleting the last record while viewing history would leave an empty
    // list with no way back (the history button hides when empty).
    if historyMode && history.sessions.isEmpty { toggleHistoryMode() }
  }

  func deleteAllHistory() {
    history.removeAll()
    if historyMode { toggleHistoryMode() }
  }

  func replayHistorySession(_ record: HistorySession) {
    guard features.isOn(.sessions) else { return }
    if historyMode { toggleHistoryMode() }
    #if os(macOS) || os(Windows) || os(Linux)
    let session = addLocalTerminal()
    DispatchQueue.main.async {
      for command in record.commands {
        session.submitCommand(command.text)
      }
    }
    #else
    // Replay needs a local pty (macOS only); iOS just drops back to the
    // session list. The history row's replay button is hidden on iOS.
    #endif
  }

  func createAction(from record: HistorySession) {
    createAction(commands: record.commands.map(\.text).joined(separator: "\n"))
  }

  func createActionFromCurrentSession() {
    guard let session = openTerminal,
          let commands = sessionCommands[session.id],
          !commands.isEmpty
    else { return }
    createAction(commands: commands.map(\.text).joined(separator: "\n"), from: session)
  }

  var canCreateActionFromCurrentSession: Bool {
    guard let session = openTerminal else { return false }
    return sessionCommands[session.id]?.isEmpty == false
  }

  /// What Insert and Create Action work on: what is on screen. On iPhone the settings open over the sidebar, where
  /// nothing is: the newest terminal then.
  var openTerminal: TerminalSession? {
    if let selectedSession { return selectedSession }
    #if os(iOS) || os(Android)
    return sessions.last { session in
      switch kind(of: session) {
      case .local, .ssh: isShown(session)
      default: false
      }
    }
    #else
    return nil
    #endif
  }

  /// Shows that terminal, with the sheet to insert text over it.
  func insertIntoOpenTerminal() {
    guard let terminal = openTerminal else { return }
    if selectedSession == nil { selection = .session(terminal.id) }
    showingCommandInsert = true
  }

  func flushForTermination() {
    notes.flush()
    #if os(macOS)
    flushOpenedFiles()
    #endif
    let localIDs = sessions.filter { kind(of: $0) == .local }.map(\.id)
    for id in localIDs { archiveLocalSession(id) }
    history.flush()
  }

  /// Says once how a connection the user asked for turned out; a link that drops and is dialed again stays quiet.
  private func sayConnection(of session: TerminalSession) {
    let state = withObservationTracking {
      session.connectionState
    } onChange: { [weak self, weak session] in
      Task { @MainActor in
        if let self, let session { self.sayConnection(of: session) }
      }
    }
    switch state {
    case .connected: finishSaying(.connect, of: session)
    case .failed: finishSaying(.failure, of: session)
    default: break
    }
  }

  private func finishSaying(_ sound: KitSoundEvent, of session: TerminalSession) {
    guard saidConnections.insert(session.id).inserted else { return }
    KitSound.play(sound)
  }

  private func registerCapture(for session: TerminalSession, archiveLocally: Bool) {
    sessionCommands[session.id] = []
    if archiveLocally { startHistoryDraft(of: session) }

    session.commandSubmittedHandler = { [weak self] text in
      guard let self else { return }
      let command = SubmittedCommand(text: text)
      self.sessionCommands[session.id, default: []].append(command)
      if archiveLocally {
        self.localHistoryDrafts[session.id]?.commands.append(command)
      }
    }
    session.snapshotUpdateHandler = { [weak self] snapshot in
      guard archiveLocally else { return }
      self?.localHistoryDrafts[session.id]?.capture.capture(snapshot)
    }
  }

  /// Whether a session's commands go to the history when it ends.
  private static func isArchived(_ kind: ConnectionKind) -> Bool {
    switch kind {
    case .local, .action: true
    case .screen, .ssh, .web, .database: false
    }
  }

  /// Captures a session for the history from now on; with History off, nothing.
  private func startHistoryDraft(of session: TerminalSession) {
    guard features.isOn(.history) else { return }
    localHistoryDrafts[session.id] = LocalHistoryDraft(capture: TerminalHistoryCapture(seed: session.snapshot))
  }

  /// Action-session capture that archives to history on completion: seeds the
  /// executed command and captures output, so the run lands in History like a
  /// terminal session. Used by both normal actions and smart actions
  /// (history consistency).
  private func registerActionCapture(for session: TerminalSession, seedCommand: String) {
    registerCapture(for: session, archiveLocally: true)
    let submitted = SubmittedCommand(text: seedCommand)
    sessionCommands[session.id] = [submitted]
    localHistoryDrafts[session.id]?.commands = [submitted]
  }

  private func archiveLocalSession(_ id: UUID) {
    guard let draft = localHistoryDrafts.removeValue(forKey: id),
          !draft.commands.isEmpty,
          // Turned off while the session ran: drop what was captured.
          features.isOn(.history)
    else { return }
    history.archive(HistorySession(
      id: id,
      commands: draft.commands,
      output: draft.capture.output,
      archivedAt: Date()
    ))
  }
  
  // MARK: - Actions

  /// Where an action runs: locally (a local pty) or over an SSH exec
  /// channel. `sshConfig` is nil for local.
  private enum ActionEnvironment {
    case local
    case ssh(SSHConfig)

    var sshConfig: SSHConfig? {
      if case .ssh(let config) = self { return config }
      return nil
    }
  }

  /// Runs `action` by opening a separate terminal session in the selected
  /// session's environment (the local machine, or the same SSH host). With
  /// NO session selected (e.g. nothing is open), defaults to the local
  /// machine so ⌘R stays usable from a fresh start.
  ///
  /// Dependencies: when `action` lists dependencies, every unresolved
  /// dependency — recursively following its OWN dependencies — is started in
  /// a batch: all leaves launch at once, and each action starts 1 second
  /// AFTER ALL of its dependencies have started. A dependency is guaranteed
  /// to be *running* (never waited on to completion) when the depending
  /// action launches. Everything starts in the same target environment; a
  /// dependency is never focused and never MRU-touched.
  func runAction(_ action: Action) {
    guard features.isOn(.actions) else { return }
    actions.touch(action.id)
    guard let environment = currentActionEnvironment else { return }
    let order = dependencyStartupOrder(for: action)
    // Group actions into dependency "levels": every action with no
    // dependency-that-needs-starting (a leaf, or a dep already running)
    // launches at level 0; each dependent launches one level deeper than the
    // deepest dependency it waits on. All actions at a level start together,
    // then we advance one level per second — so an action starts 1 second
    // AFTER ALL of its (unresolved) dependencies have started, not one by one.
    var levelByID: [UUID: Int] = [:]
    for a in order {
      let depLevels = a.dependencies.compactMap { levelByID[$0] }
      levelByID[a.id] = (depLevels.max() ?? -1) + 1
    }
    let maxLevel = levelByID.values.max() ?? 0
    Task { @MainActor [weak self] in
      guard let self else { return }
      for level in 0...maxLevel {
        // Turned off while its dependencies started.
        guard self.features.isOn(.actions) else { return }
        for a in order where levelByID[a.id] == level {
          // Only the action the user actually triggered may retake focus.
          let isTopLevel = a.id == action.id
          self.spawnActionSession(a, in: environment, isTopLevel: isTopLevel, focus: isTopLevel && a.focusWindow)
        }
        if level != maxLevel {
          try? await Task.sleep(for: .seconds(1))
        }
      }
    }
  }

  /// The environment an action runs in, resolved once at trigger time from
  /// the currently selected session. `nil` when there is nothing runnable
  /// (iOS with no terminal selected — there is no local pty).
  private var currentActionEnvironment: ActionEnvironment? {
    if let session = selectedSession {
      switch kind(of: session) {
      case .local, .screen, .action:
        // Action sessions run in the environment of their target; without
        // one they fall back to the local machine.
        return .local
      case .ssh(let config):
        return .ssh(config)
      case .database(let connection):
        // A database session has no shell to run actions in; honor the
        // bound SSH host when it has one, else run locally.
        if let id = connection.sshConfigID,
           let config = connections.first(where: { $0.id == id }) {
          return .ssh(config)
        }
        return .local
      case .web(let web):
        // An action run from a web session executes in that session's
        // environment: the bound SSH host when it has one, else locally.
        if let id = web.sshConfigID,
           let config = connections.first(where: { $0.id == id }) {
          return .ssh(config)
        }
        return .local
      }
    } else {
      #if os(macOS) || os(Windows) || os(Linux)
      // Nothing selected (fresh start / nothing open): run locally.
      return .local
      #else
      // Local actions need a local pty, which iOS doesn't have; the
      // overlay's applicability filter never offers one there anyway.
      return nil
      #endif
    }
  }

  /// Launches one action session (local zsh or an SSH exec channel) and
  /// wires it to archive to history on completion. `focus` is honored only
  /// for the action the user actually triggered, never for a dependency.
  private func spawnActionSession(_ action: Action, in environment: ActionEnvironment, isTopLevel: Bool, focus: Bool) {
    // A folder sync that applies to several hosts, none of them the selected terminal's, runs once per host.
    if action.folderSync != nil, folderSyncHost(for: action, in: environment) == nil {
      let hosts = connections.filter { action.applies(to: .ssh($0)) }
      if hosts.count > 1 {
        for (index, host) in hosts.enumerated() {
          spawnActionSession(action, in: .ssh(host), isTopLevel: isTopLevel, focus: focus && index == 0)
        }
        return
      }
    }
    var spec = ActionSpec(action: action, config: environment.sshConfig)
    let transport: any TerminalTransport
    let startupMessage: String?
    if let sync = action.folderSync {
      // A folder sync over Shell's own login to one of the action's hosts (the host's credentials never leave the
      // app); its commands run there afterwards. It lists both sides and waits for Apply (ActionRunsView).
      spec.config = folderSyncHost(for: action, in: environment)
      if let config = spec.config {
        transport = FolderSyncTransport(config: config, settings: sync, script: action.commands)
      } else {
        transport = FolderSyncTransport(
          destination: String(localized: "the host"), settings: sync, connect: { _ in throw FolderSyncError.noHost })
      }
      startupMessage = nil
    } else if let config = spec.config {
      transport = SSHSession(config: config, execCommand: spec.action.commands, startSize: TerminalSession.lastLaidOutGridSize)
      startupMessage = "Connecting to \(ScreenshotDemo.shownHost(of: config))…"
    } else {
      #if os(macOS) || os(Windows) || os(Linux)
      // -lic (login + interactive + command) sources ~/.zshrc so the
      // user's environment (e.g. bun's PATH in ~/.zshrc) is present when
      // the action runs. Plain -lc is non-interactive and skips .zshrc.
      transport = LocalPTYTransport.command(spec.action.commands)
      startupMessage = nil
      #else
      // Local actions need a local pty, which iOS doesn't have. This
      // branch is unreachable on iOS: dependencies resolve to .local only
      // where a pty exists.
      preconditionFailure("Local actions require a local pty (macOS only)")
      #endif
    }
    let newSession = TerminalSession(transport: transport, startupMessage: startupMessage)
    sessionKinds[newSession.id] = .action(spec)
    registerActionCapture(
      for: newSession, seedCommand: spec.action.folderSync == nil ? spec.action.commands : spec.action.summary ?? "")
    newSession.actionCompletionHandler = { [weak self] in
      self?.actionSessionCompleted(newSession)
    }
    sessions.append(newSession)
    // A web-field action is a "run the server AND open it" action: the
    // command session above is the web server (it stays in the Running
    // section), and we open a web view at the smart-resolved address. The web
    // view — not the server terminal — is what the user looks at, so it takes
    // focus when the action runs. Only the user-triggered (top-level) action
    // opens a web view; dependencies just run their commands.
    if isTopLevel, features.isOn(.web), !spec.action.webAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let resolved = SmartAddress.resolve(spec.action.webAddress)
      // Persist the session so it appears in the sidebar (the sidebar renders
      // only *saved* web pages). Reuse an existing page for the same address +
      // SSH host so re-running the action focuses the same sidebar row instead
      // of stacking duplicate bookmarks; a new matched page (a brand-new
      // action) is saved once and opened.
      let web: WebSession
      if let existing = webSessions.all.first(where: { $0.url == resolved && $0.sshConfigID == environment.sshConfig?.id }) {
        web = existing
      } else {
        web = WebSession(
          name: spec.action.name,
          url: resolved,
          sshConfigID: environment.sshConfig?.id
        )
        webSessions.save(web)
      }
      openOrFocusWebSession(web)
    } else if focus {
      selection = .session(newSession.id)
    }
    // focusWindow == false and no web field: the run stays in Running, the user's selection is unchanged.
  }

  /// The host a folder sync goes to: the selected terminal's when the action applies to it, else the action's only
  /// host. Nil with several hosts and none of them selected (`spawnActionSession` then runs one sync per host). The
  /// sync opens its own connection, so no terminal on the host is needed.
  private func folderSyncHost(for action: Action, in environment: ActionEnvironment) -> SSHConfig? {
    if let config = environment.sshConfig, action.applies(to: .ssh(config)) { return config }
    let hosts = connections.filter { action.applies(to: .ssh($0)) }
    return hosts.count == 1 ? hosts[0] : nil
  }

  /// Post-order startup sequence for `action` and its transitive
  /// dependencies: every leaf dependency first, `action` itself last. The
  /// visited set bounds the recursion so a malformed dependency cycle can't
  /// loop forever (the picker already prevents cycles).
  private func dependencyStartupOrder(for action: Action) -> [Action] {
    var visited = Set<UUID>()
    var order: [Action] = []
    func visit(_ a: Action) {
      guard visited.insert(a.id).inserted else { return }
      // If a dependency is already running, its prerequisites are satisfied —
      // don't start it (or its subtree) again; just proceed to the dependent.
      if a.id != action.id && isActionRunning(a.id) { return }
      for depID in a.dependencies {
        if let dep = actions.all.first(where: { $0.id == depID }) {
          visit(dep)
        }
      }
      order.append(a)
    }
    visit(action)
    return order
  }

  /// Whether a live action session for `id` is currently running (starting,
  /// connecting, or connected). Failed/closed sessions don't count.
  private func isActionRunning(_ id: UUID) -> Bool {
    sessions.contains { session in
      guard case .action(let spec) = kind(of: session), spec.action.id == id else { return false }
      switch session.connectionState {
      case .starting, .connecting, .reconnecting, .connected: return true
      case .failed, .closed: return false
      }
    }
  }

  /// Clean exit (0): let the ✓ read for ~2s, then close + remove the row
  /// ("disappear on completion"). Non-zero / no status / connection
  /// failure: the row stays until the user dismisses it. Regardless of exit
  /// status, the run is archived to history (consistency with terminals).
  func actionSessionCompleted(_ session: TerminalSession) {
    archiveLocalSession(session.id)
    guard session.actionExitCode == 0 else { return }
    // A folder sync's summary stays: it is the record of what changed on the host.
    guard session.folderSync == nil else { return }
    guard modelAction(for: session)?.keepAfterCompletion != true else { return }
    let id = session.id
    Task { try? await Task.sleep(for: .seconds(2)); removeSession(id) }
  }

  private func modelAction(for session: TerminalSession) -> Action? {
    actionSpec(for: session)?.action
  }

  /// The action sessions shown in the sidebar's Running section.
  var actionSessions: [TerminalSession] {
    sessions.filter { if case .action = kind(of: $0) { return true }; return false }
  }

  // MARK: - Smart actions

  #if os(macOS) || os(Windows) || os(Linux)
  /// Recomputes the smart actions for the active local directory. Returns
  /// immediately; the blocking scan (directory listing + CodeActions scan +
  /// cache save) runs off the main thread so a large directory never stalls
  /// the UI. The cache short-circuits unchanged directories. Passing nil
  /// clears them.
  ///
  /// A directory visited before publishes its memoized schemes SYNCHRONOUSLY
  /// (the memo is keyed by canonical path and survives session switches), so
  /// switching sessions shows the toolbar controls instantly instead of
  /// waiting on the encrypted cache read. The background refresh still runs
  /// to revalidate the memo.
  func refreshSmartActions(for directory: URL?) {
    smartActionsGeneration += 1
    smartActionDirectory = directory
    guard let directory else {
      smartActionSchemes = []
      openWithKinds = []
      return
    }
    // Smart Actions disabled → the directory listing + scan is background
    // work that must not run; publish nothing.
    guard features.isOn(.smartActions) else {
      smartActionSchemes = []
      openWithKinds = []
      return
    }
    let canonical = directory.standardizedFileURL
    // First visit: publish nothing yet so the toolbar never shows the
    // previous directory's actions under this one. Revisit: publish the
    // memoized result immediately, then revalidate in the background.
    if let memo = smartActionResultMemo[canonical.path] {
      smartActionSchemes = memo.schemes
      openWithKinds = memo.openKinds
    } else {
      smartActionSchemes = []
      openWithKinds = []
    }
    let generation = smartActionsGeneration
    let coordinator = smartActions
    Task { @MainActor [weak self] in
      // The coordinator (and the "Open With" resolution) are pure,
      // non-MainActor-bound logic — run them off the main actor, then hop
      // back to publish.
      let result = await Task.detached(priority: .userInitiated) {
        let schemes = coordinator.refresh(directory: canonical)
        let entries = IntegrationFileLister.list(directory: canonical)
        // The lister skips dotfiles, so whether it's a repository is checked here.
        let isRepository = FileManager.default.fileExists(atPath: canonical.appendingPathComponent(".git").path)
        let openKinds = OpenWithResolver.kinds(for: entries, isRepository: isRepository)
        return (schemes: schemes, openKinds: openKinds)
      }.value
      guard let self, self.smartActionsGeneration == generation else { return }
      let memo = SmartActionResult(schemes: result.schemes, openKinds: result.openKinds)
      self.smartActionResultMemo[canonical.path] = memo
      self.smartActionSchemes = memo.schemes
      self.openWithKinds = memo.openKinds
    }
  }

  /// The currently running smart-action session for a directory, if any.
  func currentSmartAction(in directory: URL) -> TerminalSession? {
    currentSmartActionByDirectory[directory.standardizedFileURL.path]?.session
  }

  /// Whether `kind` of `scheme` is the smart action running in `directory`
  /// (gates the toolbar control's stop.fill state).
  func isSmartActionRunning(_ kind: ActionKind, scheme: ActionScheme, in directory: URL) -> Bool {
    guard let running = currentSmartActionByDirectory[directory.standardizedFileURL.path] else { return false }
    return running.schemeID == scheme.id && running.kind == kind
  }

  /// Runs `kind` of `scheme` (CodeActions' command for a terminal) as a
  /// Running-section session in `directory` with no focus. Replaces any
  /// current run for that directory (stops it first); archives to history on
  /// completion via `actionSessionCompleted`.
  func runSmartAction(_ kind: ActionKind, scheme: ActionScheme, in directory: URL) {
    guard features.isOn(.smartActions) else { return }
    // An Export needs notarization set up first: the sheet checks it and
    // runs the action again once a profile is saved.
    if kind.needsNotarization, notaryProfile == nil {
      notarizationSetup = NotarizationSetupRequest(scheme: scheme, directory: directory)
      return
    }
    // Builds go to ~/Developer/Builds when it exists, picked now (the
    // buttons and saved actions keep the plain command).
    guard let command = smartActionCommand(kind, scheme: scheme.inBuildFolders()) else { return }

    // Replace semantics: stop the current run for this dir before starting.
    stopSmartAction(in: directory)

    let spec = ActionSpec(
      action: Action(
        id: UUID(),
        name: "\(kind.title) · \(scheme.name)",
        appliesToLocal: true,
        commands: command,
        focusWindow: false,
        keepAfterCompletion: false
      ),
      config: nil,
      isSmart: true
    )
    // -lic sources ~/.zshrc (same reasoning as runAction): a bun or other
    // tool added to PATH in .zshrc must be visible for the smart action.
    let transport = LocalPTYTransport.command(command)
    let newSession = TerminalSession(transport: transport)
    sessionKinds[newSession.id] = .action(spec)
    registerActionCapture(for: newSession, seedCommand: command)
    let key = directory.standardizedFileURL.path
    currentSmartActionByDirectory[key] = RunningSmartAction(session: newSession, schemeID: scheme.id, kind: kind)
    newSession.actionCompletionHandler = { [weak self, weak newSession] in
      guard let self, let newSession else { return }
      if self.currentSmartActionByDirectory[key]?.session === newSession {
        self.currentSmartActionByDirectory[key] = nil
      }
      self.actionSessionCompleted(newSession)
    }
    sessions.append(newSession)
    // No focus: the run stays in Running, the user's selection is unchanged.
  }

  /// The script a smart action runs: CodeActions' terminal command in the
  /// scheme's folder (LocalPTYTransport has no working-dir parameter, so it
  /// cds there), with the notary profile for an Export. nil when the scheme
  /// has no command for `kind`, or an Export has no profile yet.
  func smartActionCommand(_ kind: ActionKind, scheme: ActionScheme) -> String? {
    guard let schemeCommand = scheme.terminalCommand(for: kind) else { return nil }
    var environment = ""
    if kind.needsNotarization {
      guard let notaryProfile else { return nil }
      environment = "export NOTARY_PROFILE=\(shellQuote(notaryProfile)) && "
    }
    return "\(environment)cd \(shellQuote(scheme.directory.path)) && \(schemeCommand)"
  }

  /// The saved action that runs `kind` of `scheme`, if one was added.
  func savedAction(for kind: ActionKind, scheme: ActionScheme) -> Action? {
    guard let command = smartActionCommand(kind, scheme: scheme) else { return nil }
    return actions.all.first { $0.commands == command }
  }

  /// Opens the New Action sheet with `kind` of `scheme` filled in (name,
  /// the project's folder as its category, the command), so the smart
  /// action becomes one of Your actions: runnable from any terminal,
  /// with dependencies, a web address and the rest of an action's options.
  func addSmartActionToActions(_ kind: ActionKind, scheme: ActionScheme) {
    guard let command = smartActionCommand(kind, scheme: scheme) else { return }
    editingAction = nil
    newActionDraft = Action(
      name: "\(kind.title) \(scheme.name)",
      category: scheme.directory.lastPathComponent,
      appliesToLocal: true,
      commands: command
    )
    newActionCommands = ""
    newActionTargetSSHConnectionID = nil
    showingNewAction = true
  }

  /// Terminates the running smart-action session for a directory and takes
  /// it out of Running (no-op when none is running). Closing stops watching
  /// the process, so its exit never completes the run on its own.
  func stopSmartAction(in directory: URL) {
    guard let running = currentSmartActionByDirectory.removeValue(
      forKey: directory.standardizedFileURL.path
    ) else { return }
    removeSession(running.session.id)
  }

  private func shellQuote(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
  #endif

  // MARK: - Reordering
  
  /// Moves an SSH connection within the sidebar list and persists the
  /// new order (drag-to-reorder of the server rows).
  func moveConnection(from source: IndexSet, to destination: Int) {
    var reordered = connections
    reordered.move(fromOffsets: source, toOffset: destination)
    connectionStore.reorder(reordered)
  }

  /// Shared subset reorder: `items` is a computed slice of `sessions`
  /// (e.g. all local, or all sessions under one SSH config). `.onMove`
  /// reports indices into that SLICE, but the order lives in the flat
  /// `sessions` array interleaved with other kinds, so we reorder only
  /// the matching entries while leaving every other entry in its slot.
  private func moveSessionSubset(
    matching predicate: (TerminalSession) -> Bool,
    from source: IndexSet,
    to destination: Int
  ) {
    guard !source.isEmpty else { return }
    let indexes = sessions.indices.filter { predicate(sessions[$0]) }
    var items = indexes.map { sessions[$0] }
    items.move(fromOffsets: source, toOffset: destination)
    for (j, item) in items.enumerated() {
      sessions[indexes[j]] = item
    }
  }

  /// Reorders the Local section's shell rows. The displayed `localSessions`
  /// is a filtered slice of the flat `sessions` array, so the move is
  /// applied to the slice and written back into the global slots.
  func moveLocalSession(from source: IndexSet, to destination: Int) {
    moveSessionSubset(matching: { kind(of: $0) == .local }, from: source, to: destination)
  }

  /// Reorders the running sessions under one SSH server (the rows inside an
  /// SSHConfigGroup). Keeps the server's own ordering untouched — the server
  /// row is reordered separately via `moveConnection`.
  func moveSSHSession(for config: SSHConfig, from source: IndexSet, to destination: Int) {
    let configID = config.id
    moveSessionSubset(
      matching: { kind(of: $0).shellConfigID == configID },
      from: source,
      to: destination
    )
  }

  /// Reorders the Web section's saved pages (drag-to-reorder). Web sessions
  /// live in `WebSessionStore`, not `sessions`.
  func moveWebSession(from source: IndexSet, to destination: Int) {
    var reordered = webSessions.all
    reordered.move(fromOffsets: source, toOffset: destination)
    webSessions.reorder(reordered)
  }

  // MARK: - Authorized keys

  /// Opens the authorized-keys panel for a target machine.
  func showAuthorizedKeys(for target: AuthorizedKeysManager.Target) {
    guard features.isOn(.authorizedKeys) else { return }
    authorizedKeysTarget = target
    showingAuthorizedKeys = true
  }

  /// The Local section's key-ring button: this Mac's authorized_keys.
  func openLocalAuthorizedKeys() {
    showAuthorizedKeys(for: .local)
  }

  /// Re-reads the shared stores and the notes folders when the scene becomes
  /// active (they also follow changes live; this catches anything missed while
  /// the app was in the background). The launch-time activation is skipped in
  /// ContentView.
  func refreshOnActivation() {
    // Each behind its feature, but for the hosts: actions, pages and databases go through them too.
    if features.isOn(.notes) { notes.refreshOnActivation() }
    connectionStore.refreshOnActivation()
    if features.isOn(.authorizedKeys) { deviceKeys.refreshOnActivation() }
    if features.isOn(.database) { databaseStore.refreshOnActivation() }
    #if os(macOS)
    // Coming back from Login Items & Extensions after switching the agent on.
    if features.isOn(.screen) { sessionAgent.refresh() }
    #endif
  }
}
