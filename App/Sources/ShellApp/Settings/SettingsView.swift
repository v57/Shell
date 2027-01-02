import ComponentKit
import SwiftUI
import VaultUI
#if os(macOS) || os(Windows) || os(Linux)
import UpdateKit
#endif

/// Settings: the kit's settings (`KitSettings`, ../Component/docs/Settings.md), the same window as in every v57 app.
///
/// - **Features**: what can be turned off, as a picture of the window and as a list, with each part's options
///   (`SettingsView+Features`).
/// - **Terminal**: text size, color scheme, background colors, persistent sessions, inserting text (`TerminalPane`).
/// - **Privacy**: who Shell talks to, and when (`SettingsView+Privacy`).
/// - **About**: the version, updates and license.
/// - **Every v57 app**: Sounds & Motion, Accounts, Devices and iCloud, the same panes in each (ComponentKit, VaultUI).
///
/// On the Mac it is the standard Settings window (ShellApp's `Settings` scene); elsewhere the kit's overlay over the
/// main window (`kitSheet` in ContentView), with Done on iPhone and iPad. The app menu's Settings…/⌘, opens the window,
/// and `AppModel.showingSettings` asks ContentView to open it; elsewhere the Shell menu's Settings… or the sidebar's
/// gear sets it.
struct SettingsView: View {
  /// The pane shown, kept for the next time Settings opens.
  static let paneKey = "settings.pane"
  static let accountsPane = "accounts"
  static let terminalPane = "terminal"
  private static let license = KitLicense.mit("© 2026 Dmitry Kozlov")

  @KitStorage(SettingsView.paneKey) private var pane = ""
  @Environment(AppModel.self) var model
  @Environment(\.kitIdiom) var idiom
  // The options of the features, under the keys the sidebar and the notes read them from.
  @KitStorage("sidebar.databases.sort") var databaseSort = DatabaseSort.recent
  @KitStorage("sidebar.databases.hidesUnused") var hidesUnusedDatabases = true
  @KitStorage(NotesStore.encryptsNewNotesKey) var encryptsNewNotes = true
  /// What the settings ask before they do it.
  @State var question: Question?
  @State var asks = false
  var features: KitFeatures<FeatureID> { .shared }

  var body: some View {
    Group {
      if idiom.isTouch {
        // On iPhone a pane pushes on the stack around the settings.
        NavigationStack { settings.done { model.showingSettings = false } }
          .frame(maxWidth: idiom == .phone ? .infinity : 900, maxHeight: idiom == .phone ? .infinity : 780)
      } else {
        settings.kitSettingsSize()
      }
    }
    .kitConfirmation(
      question?.title ?? "", isPresented: $asks, message: question?.message,
      systemImage: question?.systemImage ?? "exclamationmark.triangle", confirm: question?.confirm ?? "",
      role: question?.isDestructive == false ? nil : .destructive
    ) { question?.action() }
  }

  /// The Mac's Settings window runs the settings up under its hidden title bar; the overlay starts them under its top.
  private static var window: KitSettingsWindow {
    #if os(macOS)
    .hiddenTitleBar
    #else
    .titled
    #endif
  }

  private var settings: KitSettings<some View, EmptyView> {
    KitSettings(selection: $pane, window: Self.window) {
      featuresPane
      TerminalPane(ask: ask)
      privacyPane
      #if os(macOS) || os(Windows) || os(Linux)
      UpdateAboutPane(updater: .shell, license: Self.license)
      #else
      KitAboutPane(license: Self.license)
      #endif
      KitInterfacePane()
      VaultAccountsPane(id: Self.accountsPane)
      VaultDevicesPane()
      VaultICloudPane("Shell", keeps: Self.inICloud)
    }
  }

  /// A question over the settings, and what its button does.
  struct Question {
    var title: LocalizedStringKey
    var message: LocalizedStringKey
    var systemImage = "exclamationmark.triangle"
    var confirm: LocalizedStringKey
    var isDestructive = true
    var action: @MainActor () -> Void
  }

  func ask(_ question: Question) {
    self.question = question
    asks = true
  }
}

#if os(macOS)
/// The `session` tool: asked for in two places, Features and Terminal, in the same words.
extension SettingsView.Question {
  @MainActor static func installSessionTool(_ model: AppModel) -> Self {
    Self(
      title: "Install session?",
      message: "A small open-source tool that keeps terminals running. It’s downloaded from GitHub to ~/.local/bin.",
      systemImage: "arrow.down.to.line", confirm: "Install", isDestructive: false
    ) {
      withKitAnimation { model.sessionAgent.installTool { model.screenMonitor.refresh() } }
    }
  }
}
#endif
