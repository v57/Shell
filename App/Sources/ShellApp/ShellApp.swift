import ComponentKit
import SwiftUI
import ShellDatabaseEngines
import ShellKit
import ShellIntegrations
import VaultKit
import VaultUI
import DevScreenshots
#if os(macOS) || os(Windows) || os(Linux)
import UpdateKit
#endif

public struct ShellApp: App {
  #if os(macOS)
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
  #endif

  public init() {
    #if os(macOS) || os(Windows) || os(Linux)
    AppUpdater.shell.start()
    #endif
    // SSH hosts, database connections and device keys sync with the other v57 apps and devices through the
    // vault; the screenshot demo has a store of its own and never syncs. A capture (.dev/screenshots.json) takes
    // every scene in this launch: the first from the launch arguments, the next ones in place.
    if ScreenshotDemo.isOn {
      ScreenshotDemo.prepare()
      ScreenshotDemo.apply(to: AppModel.shared)
      Screenshots.prepare(waitsForReady: true) { scene in
        await ScreenshotDemo.open(scene.arguments, in: AppModel.shared)
      }
      Task {
        await ScreenshotDemo.open(CommandLine.arguments, in: AppModel.shared)
        Screenshots.ready()
      }
    } else if ReviewRecording.isOn {
      // The App Review recording build: an empty store in memory that never syncs.
      ReviewRecording.prepare()
    } else {
      Vault.shared.startSync()
      VaultInterface.follow()
    }
  }

  public var body: some Scene {
    WindowGroup {
      MainWindow()
        .environment(AppModel.shared)
        .vaultHostKeyRequests()
        // ComponentKit's design, in the system accent Shell has always used.
        .componentKit(accent: .accentColor)
    }
    #if os(macOS) || os(Windows) || os(Linux)
    .commands {
      ShellCommands()
      // Database's Data menu (Run, Query Editor, Review Changes, Inspector,
      // Undo Last Save), for the database the window shows; Shell keeps ⌘N,
      // ⌘T and ⌘R.
      if KitFeatures<FeatureID>.shared.isOn(.database) {
        DatabaseCommands(includesFileItems: false)
      }
      UpdaterCommands(updater: .shell)
    }
    #endif
    #if os(macOS)
    // A folder or file opened with Shell goes to AppDelegate's
    // application(_:open:) and shows in this window; without this SwiftUI
    // also opens a new main window for every open.
    .handlesExternalEvents(matching: [])
    #endif

    // Settings: on the Mac the standard Settings window (the app menu's
    // Settings…, ⌘,), the kit's sidebar and pane title running up under its
    // buttons; elsewhere an overlay over the main window, reached from the
    // Shell menu's Settings… item (⌘,) or, on iOS, the sidebar gear button,
    // which set AppModel.showingSettings.
    #if os(macOS)
    Settings {
      SettingsView()
        .environment(AppModel.shared)
        .kitColorScheme(AppModel.shared.appearanceMode.colorScheme)
        .componentKit(accent: .accentColor)
    }
    .windowStyle(.hiddenTitleBar)
    #endif

    // A detached session/note lives in its own value-keyed window (macOS) or
    // scene (iPad), created by `openWindow(id: "detach", value: id)`; it is
    // returned to the main window by re-attaching (removing the id from
    // AppModel.detachedIDs) and dismissing (`dismissWindow(id: "detach")`).
    // The UUID resolves to the same detail content (TerminalView/NoteEditorView
    // via DetachDetailView). Present on macOS + iPad; iPhone stays single-scene.
    WindowGroup("Detach", id: "detach", for: UUID.self) { itemID in
      DetachDetailView(itemID: itemID.wrappedValue ?? UUID())
        .environment(AppModel.shared)
        .environment(\.terminalFontSize, AppModel.shared.terminalFontSize)
        .componentKit(accent: .accentColor)
    }
    #if os(macOS)
    .handlesExternalEvents(matching: [])
    #endif
  }
}

#if os(macOS) || os(Windows) || os(Linux)
extension AppUpdater {
  /// Updates for the Mac app from GitHub Releases (Shell.zip, built by
  /// Scripts/release.sh): checked daily once the user turns on
  /// automatic checks (never before), installed in place with a relaunch.
  /// The iOS app updates through the App Store.
  static let shell = AppUpdater(github: "v57/Shell", assetName: "Shell.zip")
}
#endif

/// The main window on one account (`VaultAccountScope`, ../Ideas/Accounts.md): the window keeps the account, and
/// `AppModel.show(_:)` puts its hosts, database connections and notes in the model. Shell has one main window and
/// one model, so Open in a New Window isn't offered; Manage Accounts… opens Settings › Accounts.
private struct MainWindow: View {
  @SceneStorage("vault.account") private var accountID = VaultAccount.personal.id

  var body: some View {
    VaultAccountScope(selection: $accountID, manage: Self.manageAccounts) { vault in
      AccountContent(vault: vault)
    }
  }

  /// Opens Settings › Accounts.
  private static func manageAccounts() {
    UserDefaults.standard.set(SettingsView.accountsPane, forKey: SettingsView.paneKey)
    AppModel.shared.showingSettings = true
  }
}

/// The window's content once the model shows the window's account (empty for the moment it takes to switch).
private struct AccountContent: View {
  let vault: Vault
  @Environment(AppModel.self) private var model

  var body: some View {
    Group {
      if model.vault === vault { ContentView() } else { Color.clear }
    }
    .onAppear { model.show(vault) }
  }
}

#if os(macOS)
/// Removes the system File > Close (⌘W) so the shortcut closes the
/// selected terminal (Shell > Close Terminal) instead of the window.
final class AppDelegate: NSObject, NSApplicationDelegate {
  /// Retains the ⌘W local key monitor token (nil = not armed).
  private var cmdWMonitor: Any?

  /// Flushes pending note autosaves on quit (the last <5s of typing).
  func applicationWillTerminate(_ notification: Notification) {
    AppModel.shared.flushForTermination()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    #if DEBUG
      // A screenshot demo launched with `-AppleInterfaceStyle Dark` is dark whatever the system's appearance is (the
      // argument alone no longer changes an app's appearance), detached windows included, so recordings look the same
      // at any time of day.
      if ScreenshotDemo.isOn, UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" {
        NSApp.appearance = NSAppearance(named: .darkAqua)
      }
    #endif
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in
      self?.removeSystemCloseItems()
    }
    installCmdWMonitor()
  }

  /// Routes files/directories opened into Shell — from Finder "Open With > Shell"
  /// or a drop on the Dock icon — to the right pane:
  /// - a folder opens a new local terminal session running in it (nothing while Sessions is off),
  /// - a recognized text file opens the file-content pane (`OpenFilePane`),
  /// - anything else is dropped silently (`.ignored`).
  ///
  /// AppKit delivers this open event both when the app is cold-launched by the
  /// open and when it is already running, so one handler covers both. The work
  /// is dispatched to the main actor because `AppModel.shared` is a `@MainActor`
  /// singleton; `newTerminal(in:)` selects the new session (once it attaches) and
  /// `openFile(_:)` already selects the opened-file pane.
  ///
  /// `application(_:open:)`, not `openFiles`: SwiftUI's own app delegate
  /// takes the open event through this method and only forwards this one.
  func application(_ application: NSApplication, open urls: [URL]) {
    Task { @MainActor in
      for url in urls where url.isFileURL {
        switch OpenPathResolver.target(for: url) {
        case .terminal(folder: let folder):
          AppModel.shared.newTerminal(in: folder.path)
        case .textFile(url: let fileURL):
          AppModel.shared.openFile(fileURL)
        case .ignored:
          break
        }
      }
    }
  }

  /// The system File menu provides a ⌘W "Close" that closes the whole window,
  /// and SwiftUI re-generates it every time a window/scene appears — so the
  /// one-time removal below cannot reliably win against it. The authoritative
  /// fix is the ⌘W key monitor (`installCmdWMonitor`), which swallows the key
  /// before menu dispatch. This removal is kept only so the misleading "Close"
  /// item isn't shown when it happens not to be regenerated.
  private func removeSystemCloseItems() {
    guard let fileMenu = NSApp.mainMenu?.item(withTitle: "File")?.submenu else { return }
    for title in ["New Window", "Close"] {
      if let index = fileMenu.items.firstIndex(where: { $0.title == title }) {
        fileMenu.removeItem(at: index)
      }
    }
  }

  /// ⌘W must close the selected session (or note/opened file) and NEVER the
  /// whole main window — regardless of which subview has focus and regardless
  /// of how many times SwiftUI regenerates the File menu. A local key monitor
  /// runs before menu-key-equivalent dispatch, so the system "Close" can never
  /// win. Modal sheets keep their own ⌘W (they dismiss), and every other
  /// window (Settings, detached items) closes itself.
  private func installCmdWMonitor() {
    cmdWMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      let mods = event.modifierFlags
      // Only plain ⌘W (no shift/option/control).
      guard mods.contains(.command),
            !mods.contains(.shift),
            !mods.contains(.option),
            !mods.contains(.control),
            KitKeyboard.isKey(event.charactersIgnoringModifiers, keyCode: event.keyCode, "w") else {
        return event
      }
      // A modal sheet owns its ⌘W (dismiss it); don't close a session under it.
      guard let window = NSApp.keyWindow ?? event.window, window.attachedSheet == nil else {
        return event
      }
      // Route ⌘W to session-close only on the main window. Any other window
      // (Settings, a detached item) closes itself here: passed on, the event
      // would reach the Shell menu's ⌘W (the system Close is removed) and
      // close a session instead. Local monitors always fire on the main
      // thread, so this is safe to assume as the MainActor.
      MainActor.assumeIsolated {
        guard window === AppModel.shared.mainWindow else {
          window.performClose(nil)
          return
        }
        // The in-window Actions overlay is non-modal; don't close a session
        // beneath it. Swallow the key as a no-op (Esc dismisses it).
        if AppModel.shared.showingActions { return }
        AppModel.shared.closeSelectedSessionAndSelectNeighbor()
      }
      return nil
    }
  }
}

#endif

#if os(macOS) || os(Windows) || os(Linux)
/// Application menu commands for creating terminals and managing the SSH key.
struct ShellCommands: Commands {
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow
  /// Feature-flag source of truth; a disabled feature's commands are dropped
  /// from the Shell menu so they aren't reachable by key equivalent either.
  private var flags: KitFeatures<FeatureID> { .shared }

  var body: some Commands {
    CommandMenu("Shell") {
      if let newItemLabel {
      Button(newItemLabel) {
        // ⌘N with a note focused creates a new note (same-section logic).
        if AppModel.shared.selectedNote != nil {
          AppModel.shared.newNote()
        } else {
          AppModel.shared.newSessionInSameSection()
        }
      }
      .keyboardShortcut("n", modifiers: .command)
      }

      // ⌘T opens a new terminal tab whose shell starts in the same
      // directory as the current session's cwd (falls back to a plain new
      // local terminal when there's no local cwd). Menu key equivalents
      // are processed before terminal keyDown, so it works while a
      // terminal has focus.
      if flags.isOn(.sessions) {
      Button("New Terminal in Same Directory") {
        AppModel.shared.openTerminalInSameDirectoryAsSelected()
      }
      .keyboardShortcut("t", modifiers: .command)
      }
      
      // ⌘⇧N opens a new persistent session and auto-attaches a terminal
      // (screen/tmux). Menu key equivalents are processed before terminal
      // keyDown, so it works while a terminal has focus.
      if flags.isOn(.screen) {
      Button("New Persistent Session") {
        AppModel.shared.createScreenSession()
      }
      .keyboardShortcut("n", modifiers: [.command, .shift])
      }

      // ⌘R toggles the actions overlay. Menu key equivalents are
      // processed before terminal keyDown, so it works while a terminal
      // has focus (same precedent as the ⌘W/⌘N rebind).
      if flags.isOn(.actions) {
      Button("Actions…") {
        AppModel.shared.showingActions.toggle()
      }
      .keyboardShortcut("r", modifiers: .command)

      Button("Create Action from Session") {
        AppModel.shared.createActionFromCurrentSession()
      }
      .keyboardShortcut("r", modifiers: [.command, .shift])
      .disabled(!AppModel.shared.canCreateActionFromCurrentSession)
      }

      Divider()

      // ⌘E opens the "insert into terminal" overlay. Menu key equivalents
      // are processed before terminal keyDown, so it works while a terminal
      // has focus (same precedent as the ⌘W/⌘N rebind).
      Button("Insert into Terminal…") {
        AppModel.shared.showingCommandInsert = true
      }
      .keyboardShortcut("e", modifiers: .command)
      .disabled(AppModel.shared.selectedSession == nil)

      Divider()

      // ⌘⇧D detaches the selected session/note into its own window/scene
      // (macOS window, iPad scene) when attached, or returns it to the main
      // window when pressed again while detached (its window/scene is
      // dismissed and the item is selected in the main window). Disabled
      // when nothing detachable is selected. Menu key equivalents dispatch
      // before terminal keyDown, so it works while a terminal has focus.
      Button(KitFeatures<FeatureID>.shared.isOn(.notes) ? "Detach Session/Note" : "Detach Session") {
        guard let target = AppModel.shared.selectedDetachable else { return }
        let id = target.itemID
        if AppModel.shared.isDetached(id) {
          AppModel.shared.markAttached(id)
          AppModel.shared.selection = target
          dismissWindow(id: "detach", value: id)
        } else {
          openWindow(id: "detach", value: id)
          AppModel.shared.markDetached(id)
        }
      }
      .keyboardShortcut("d", modifiers: [.command, .shift])
      .disabled(AppModel.shared.selectedDetachable == nil)

      Divider()

      // ⌘⇧H opens Settings › Terminal, which has the appearance. Menu key equivalents dispatch before
      // terminal keyDown, so it works while a terminal has focus (and ⌘⇧H
      // doesn't collide with Hide/Hide Others, which are ⌘H/⌥⌘H). Appearance
      // is always enabled (no feature toggle) — the menu item is unconditional.
      Button("Appearance…") {
        AppModel.shared.showAppearanceSettings()
      }
      .keyboardShortcut("h", modifiers: [.command, .shift])

      // ⌘⇧F toggles the Files panel. Disabled without a selected terminal
      // session (the Files panel only shows alongside a live session). Menu
      // key equivalents dispatch before terminal keyDown, so it works while a
      // terminal has focus.
      if flags.isOn(.files) {
      Button("Toggle Files Panel") {
        AppModel.shared.directoryBrowser.visible.toggle()
      }
      .keyboardShortcut("f", modifiers: [.command, .shift])
      .disabled(AppModel.shared.selectedSession == nil)

      // ⌘⇧U navigates the Files panel up one directory. Disabled without a
      // selected session or once the browser is already at the directory root.
      Button("Navigate Up") {
        AppModel.shared.directoryBrowser.navigateUp()
      }
      .keyboardShortcut("u", modifiers: [.command, .shift])
      .disabled(
        AppModel.shared.selectedSession == nil
          || !AppModel.shared.directoryBrowser.canNavigateUp)
      }

      Divider()
      
      // ⌘W closes the selected terminal and focuses its section neighbor
      // (the system File > Close was removed in AppDelegate, so this is
      // the only ⌘W binding).
      Button(closeTerminalLabel) {
        AppModel.shared.closeSelectedSessionAndSelectNeighbor()
      }
      .keyboardShortcut("w", modifiers: .command)
      
      if flags.isOn(.ssh) {
      Divider()
      
      Button("Copy SSH Public Key") {
        AppModel.shared.copyPublicKey()
      }
      .keyboardShortcut("c", modifiers: [.command, .shift])
      }

      Divider()

      #if !os(macOS)
      // Settings… is an overlay here (the Mac has the Settings window and
      // its app-menu item) — open it like the Actions overlay.
      Button("Settings…") {
        AppModel.shared.showingSettings = true
      }
      .keyboardShortcut(",", modifiers: .command)
      #endif
    }
  }
  
  /// ⌘N creates a new session in the same section as the selected one:
  /// a local terminal, a duplicate connection, or a new persistent
  /// session; a plain local terminal when nothing is selected. Nil (no
  /// command) where that would be a local terminal and Sessions is off.
  private var newItemLabel: String? {
    if AppModel.shared.selectedNote != nil { return String(localized: "New Note") }
    let localTerminal = flags.isOn(.sessions) ? String(localized: "New Local Terminal") : nil
    guard let session = AppModel.shared.selectedSession else { return localTerminal }
    switch AppModel.shared.kind(of: session) {
    case .local, .action:
      return localTerminal
    case .screen(let info):
      // Named, as ⌘⇧N's "New Persistent Session" is this computer's.
      if let host = info.remoteOrigin?.displayName { return String(localized: "New Persistent Session on \(host)") }
      return String(localized: "New Persistent Session")
    case .ssh(let config):
      return String(localized: "New Connection to \(config.displayName)")
    case .web:
      return String(localized: "New Web Page")
    case .database(let connection):
      return String(localized: "Open \(connection.displayName)")
    }
  }
  
  private var closeTerminalLabel: String {
    if AppModel.shared.selectedNote != nil { return String(localized: "Close Note") }
    guard let session = AppModel.shared.selectedSession else {
      return String(localized: "Close Terminal")
    }
    switch AppModel.shared.kind(of: session) {
    case .local:
      return String(localized: "Close Terminal")
    case .action:
      return String(localized: "Close Action")
    case .screen:
      return String(localized: "Close Session")
    case .ssh:
      return String(localized: "Close Connection")
    case .web:
      return String(localized: "Close Web Page")
    case .database:
      return String(localized: "Close Database")
    }
  }
}
#endif // os(macOS) || os(Windows) || os(Linux)
