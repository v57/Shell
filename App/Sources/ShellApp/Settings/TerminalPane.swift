import ComponentKit
import ShellIntegrations
import ShellKit
import SwiftUI

/// Settings › Terminal (Shell menu → Appearance…, ⌘⇧H): how terminals look, whether they outlive Shell, and how text is
/// put in them. A choice of look is made on samples drawn by the real terminal view: the sample is the control.
struct TerminalPane: View {
  let ask: (SettingsView.Question) -> Void
  @Environment(AppModel.self) private var model
  @Environment(\.kitIdiom) private var idiom
  private var features: KitFeatures<FeatureID> { .shared }

  var body: some View {
    SettingsPane("Terminal", systemImage: "terminal", id: SettingsView.terminalPane) {
      AppearanceCard()
      #if os(macOS) || os(Windows) || os(Linux)
      if features.isOn(.screen) { PersistentSessionsCard(ask: ask) }
      #endif
      InsertingCard()
    }
    .words("appearance font theme persistent sessions")
    .finds(finds)
  }

  private var finds: [KitFind] {
    var finds: [KitFind] = [
      KitFind("Text size", words: "font bigger smaller zoom", group: "Appearance", systemImage: "textformat.size"),
      KitFind(
        "Color scheme", words: "theme color appearance mode", values: ["System", "Dark", "Light"], group: "Appearance",
        systemImage: "circle.lefthalf.filled"),
      KitFind(
        "Background colors", words: "disable contrast readable turn off", group: "Appearance",
        systemImage: "text.badge.checkmark"),
      KitFind(
        "Send as separate commands", words: "paste insert into terminal", group: "Inserting text",
        systemImage: "list.bullet"),
      .answer(
        "Shell has no fonts to choose from", help: "It draws text in the system’s monospaced font.",
        words: "typeface family font"),
    ]
    #if os(macOS) || os(Windows) || os(Linux)
    if features.isOn(.screen) {
      finds.append(
        KitFind(
          "Make every terminal persistent", words: "always start persistent sessions background", group: "Persistent sessions",
          systemImage: "square.stack", hue: .teal))
      #if os(macOS)
      finds.append(
        model.sessionAgent.isAvailable
          ? KitFind(
            "Keep running after Shell quits", words: "login item quit", group: "Persistent sessions", systemImage: "moon.zzz",
            hue: .indigo)
          : KitFind(
            "Session tool", words: "tmux screen install login item quit", group: "Persistent sessions",
            systemImage: "arrow.down.to.line", hue: .indigo))
      #endif
    }
    #endif
    if idiom.isTouch {
      finds.append(KitFind("Insert text", words: "paste", group: "Inserting text", systemImage: "text.insert"))
    }
    if !features.isChosen(.animations) {
      finds.append(KitFind("Animations", words: "motion cursor", group: "Appearance", systemImage: "sparkles"))
    }
    return finds
  }
}

private struct AppearanceCard: View {
  @Environment(AppModel.self) private var model
  /// Shell's own switch from before Sounds & Motion had one for every app: there for who had turned it off, and until
  /// the pane closes once it's on again.
  @State private var showsAnimations = !KitFeatures<FeatureID>.shared.isChosen(.animations)
  private var features: KitFeatures<FeatureID> { .shared }

  var body: some View {
    @Bindable var model = model
    FormCard("Appearance") {
      // First: the samples change height with the size, and would move the stepper from under the pointer.
      FormRow("Text size", systemImage: "textformat.size", hue: .gray) {
        KitStepper("Text size", value: $model.terminalFontSize, in: 9...24, unit: "pt")
      }
      FormRow("Color scheme", systemImage: "circle.lefthalf.filled", hue: .gray, stacked: { SchemeSamples() })
      FormRow(
        "Background colors", help: "Behind words that a program marks", systemImage: "text.badge.checkmark", hue: .gray,
        stacked: { BackgroundSamples() })
      if showsAnimations {
        FormRow("Animations", help: "Of pages, the cursor and output", systemImage: "sparkles", hue: .gray) {
          Toggle(
            "Animations",
            isOn: Binding(get: { features.isChosen(.animations) }, set: { features.set($0, for: .animations) })
          )
          .toggleStyle(.kitSwitch)
          .kitLabelsHidden()
        }
      }
    }
  }
}

private struct InsertingCard: View {
  @Environment(AppModel.self) private var model
  @Environment(\.kitIdiom) private var idiom
  /// `CommandInsertView`'s, which shows it once there is more than a line.
  @KitStorage("sendAsSeparateCommands") private var sendsApart = true

  var body: some View {
    FormCard("Inserting text") {
      FormRow(
        "Send as separate commands", help: "Each line on its own, one after another", systemImage: "list.bullet",
        hue: .gray
      ) {
        Toggle("Send as separate commands", isOn: $sendsApart).toggleStyle(.kitSwitch).kitLabelsHidden()
      }
      if idiom.isTouch {
        // The Mac has it in the Shell menu, ⌘E.
        FormRow("Insert text", help: "Puts what you paste in the open terminal", systemImage: "text.insert", hue: .gray) {
          Button("Insert…") {
            model.showingSettings = false
            model.insertIntoOpenTerminal()
          }
          .buttonStyle(.kit)
          .disabled(model.openTerminal == nil)
        }
      }
    }
  }
}

// MARK: - Persistent sessions

#if os(macOS) || os(Windows) || os(Linux)
/// Whether new terminals start as persistent sessions and, on the Mac, the `session` tool that keeps them: its download,
/// its daemon's login item and the daemon (`SessionAgentModel`).
private struct PersistentSessionsCard: View {
  let ask: (SettingsView.Question) -> Void
  @Environment(AppModel.self) private var model
  private var features: KitFeatures<FeatureID> { .shared }

  var body: some View {
    let hasSessions = features.isOn(.sessions)
    FormCard("Persistent sessions") {
      #if os(macOS)
      if !agent.isAvailable || agent.isInstallingTool { toolRow }
      #endif
      FormRow(
        "Make every terminal persistent",
        help: hasSessions ? "New terminals keep running after you close them" : "Needs Sessions",
        systemImage: "square.stack", hue: .teal
      ) {
        Toggle(
          "Make every terminal persistent",
          isOn: Binding(get: { hasSessions && model.alwaysPersistentSessions }, set: { model.alwaysPersistentSessions = $0 })
        )
        .toggleStyle(.kitSwitch)
        .kitLabelsHidden()
        .disabled(!hasSessions)
      }
      #if os(macOS)
      if agent.isAvailable, !agent.isInstallingTool {
        keepRow
        if agent.daemonIsRunning { daemonRow }
      }
      #endif
    }
    #if os(macOS)
    .onAppear { agent.refresh() }
    #endif
  }

  #if os(macOS)
  private var agent: SessionAgentModel { model.sessionAgent }

  private var toolRow: some View {
    FormRow(
      "Session tool", help: agent.isInstallingTool ? "Installing…" : "Shell uses tmux or screen until it’s installed",
      systemImage: "arrow.down.to.line", hue: .indigo, status: agent.isInstallingTool ? .working : .idle
    ) {
      if !agent.isInstallingTool, agent.toolErrorMessage == nil { Button("Install…", action: install).buttonStyle(.kit) }
    }
    .failed(
      agent.toolErrorMessage == nil ? nil : String(localized: "Couldn’t install it."), why: agent.toolErrorMessage,
      retry: install)
  }

  private func install() { ask(.installSessionTool(model)) }

  private var keepRow: some View {
    FormRow(
      "Keep running after Shell quits", help: keepHelp, systemImage: "moon.zzz", hue: .indigo,
      error: agent.errorMessage.map { "\($0)" }, status: agent.isWorking ? .working : .idle
    ) { keepButton.buttonStyle(.kit).disabled(agent.isWorking) }
  }

  private var keepHelp: LocalizedStringKey {
    switch agent.status {
    case nil: "Checking…"
    case .notInstalled: "Sessions end when Shell quits. A login item keeps them running."
    case .outdated: "The login item runs a session that is no longer installed"
    case .needsApproval: "The login item is off in Login Items & Extensions"
    case .stopped: "The login item is on, but the session daemon isn’t running"
    case .waiting: "Takes over when Shell quits. The sessions running now end then."
    case .running: "Sessions keep running after Shell quits"
    }
  }

  @ViewBuilder private var keepButton: some View {
    switch agent.status {
    case .notInstalled: Button("Install") { agent.install() }
    case .outdated: Button("Update") { agent.install() }
    case .needsApproval: Button("Open Login Items") { agent.openLoginItems() }
    case .stopped: Button("Start") { agent.start() }
    case .running:
      Button("Remove…") {
        ask(
          SettingsView.Question(
            title: "Remove the login item?", message: "Sessions running now end, and new ones end when Shell quits.",
            systemImage: "moon.zzz", confirm: "Remove"
          ) { agent.remove() })
      }
    case .waiting, nil: EmptyView()
    }
  }

  private var daemonRow: some View {
    FormRow(
      "Session daemon", help: "Running. Stopping it ends every persistent session", systemImage: "stop.circle", hue: .red
    ) {
      Button("Stop…", role: .destructive) {
        ask(
          SettingsView.Question(
            title: "Stop the session daemon?",
            message: "Every persistent session running now ends. The daemon starts again with the next one.",
            systemImage: "stop.circle", confirm: "Stop"
          ) { agent.stopDaemon { model.screenMonitor.refresh() } })
      }
      .buttonStyle(.kit)
      .disabled(agent.isWorking)
    }
  }
  #endif
}
#endif

// MARK: - Samples

private struct SchemeSamples: View {
  /// One session behind every sample of a row: they are all the same size. `isShort` where three stand side by side
  /// on iPad and iPhone.
  @MainActor private static let session = TerminalSession(transport: SampleOutput())
  @MainActor private static let shortSession = TerminalSession(transport: SampleOutput(isShort: true))

  @Environment(AppModel.self) private var model
  @Environment(\.kitIdiom) private var idiom

  var body: some View {
    Samples(options: AppearanceMode.allCases.map { ($0.label, $0) }, selection: model.appearanceMode) { mode in
      model.appearanceMode = mode
    } sample: { mode in
      let session = idiom.isTouch ? Self.shortSession : Self.session
      let hidesColors = model.disableTerminalBackgrounds
      // Three side by side on iPhone: small enough for the longest line. The samples below show the real size.
      let size = idiom == .phone ? min(model.terminalFontSize, 11) : model.terminalFontSize
      TerminalSample(session: session, scheme: mode == .dark ? .dark : .light, hidesColors: hidesColors, fontSize: size)
        .overlay {
          // System is half of each.
          if mode == .system {
            TerminalSample(session: session, scheme: .dark, hidesColors: hidesColors, fontSize: size)
              .mask { HStack(spacing: 0) { Color.clear; Color.black } }
          }
        }
    }
  }
}

private struct BackgroundSamples: View {
  @MainActor private static let session = TerminalSession(transport: SampleOutput())

  @Environment(AppModel.self) private var model
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    Samples(
      options: [(String(localized: "With"), false), (String(localized: "Without"), true)],
      selection: model.disableTerminalBackgrounds
    ) { hides in
      model.disableTerminalBackgrounds = hides
    } sample: { hides in
      TerminalSample(session: Self.session, scheme: scheme, hidesColors: hides, fontSize: model.terminalFontSize)
    }
  }
}

/// Samples side by side, one for each choice, its name under it: pressed, it is chosen.
private struct Samples<Value: Hashable, Sample: View>: View {
  let options: [(title: String, value: Value)]
  let selection: Value
  let choose: (Value) -> Void
  @ViewBuilder let sample: (Value) -> Sample
  @Environment(\.kitIdiom) private var idiom

  var body: some View {
    HStack(spacing: 8) {
      ForEach(options, id: \.value) { option in
        let isChosen = option.value == selection
        Button { choose(option.value) } label: {
          VStack(spacing: 4) {
            sample(option.value)
              // Its own view took the tap on iPhone (and scrolled) instead of the button's.
              .allowsHitTesting(false)
              .clipShape(.rect(cornerRadius: 8))
              .overlay {
                RoundedRectangle(cornerRadius: 8)
                  .strokeBorder(isChosen ? AnyShapeStyle(.kitAccent) : AnyShapeStyle(.gray.opacity(0.3)), lineWidth: isChosen ? 2 : 0.5)
              }
            Text(option.title)
              .kitFont(.caption)
              .fontWeight(isChosen ? .semibold : .regular)
              .foregroundStyle(isChosen ? AnyShapeStyle(.primary) : AnyShapeStyle(.kitSecondary))
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(option.title)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
      }
    }
  }
}

/// The real terminal view on `SampleOutput`. Disabled, so it takes no focus or keyboard.
private struct TerminalSample: View {
  let session: TerminalSession
  let scheme: ColorScheme
  let hidesColors: Bool
  let fontSize: CGFloat

  var body: some View {
    TerminalView(session: session)
      .disabled(true)
      // The sample's lines at that size, and the grid's padding.
      .frame(height: CGFloat(SampleOutput.lines) * TerminalScreenView.metrics(ofSize: fontSize).lineHeight + 8)
      .padding(.vertical, 3)
      .padding(.leading, 5)
      .background(TerminalPalette.windowBackground)
      .environment(\.terminalBackgroundsDisabled, hidesColors)
      .environment(\.terminalFontSize, fontSize)
      .environment(\.colorScheme, scheme)
      .accessibilityHidden(true)
  }
}

/// A short test run with what the settings change: words on a color.
private final class SampleOutput: TerminalTransport {
  var onOutput: ((Data) -> Void)?
  var onConnected: (() -> Void)?
  var onTerminated: ((String) -> Void)?
  var onExit: ((Int32) -> Void)?

  /// The lines as (SGR, text) runs. Each is cut at the sample's width when drawn, so a narrow one (an iPhone at a
  /// larger text size) shows them cropped instead of wrapping them into a row more than it has.
  private let sample: [[(style: String, text: String)]]
  static let lines = 4

  init(isShort: Bool = false) {
    sample = [
      [("32", "~"), ("0", isShort ? " % test" : " % npm test")],
      [("102;38;2;0;0;0", " PASS "), ("0", " auth")],
      [("101;38;2;255;255;255", " FAIL "), ("0", " api")],
      [("32", "~"), ("0", " % ")],
    ]
  }

  private var columns = Int.max

  /// The sample, each line cut at `columns`, without a cursor.
  private func output(columns: Int) -> String {
    var out = "\u{1B}[?25l\u{1B}[2J\u{1B}[3J\u{1B}[H"
    for (index, line) in sample.enumerated() {
      var room = columns
      for run in line {
        let text = String(run.text.prefix(max(room, 0)))
        room -= text.count
        out += "\u{1B}[\(run.style)m\(text)"
      }
      out += "\u{1B}[0m"
      if index < sample.count - 1 { out += "\r\n" }
    }
    return out
  }

  func start() {
    onConnected?()
    onOutput?(Data(output(columns: columns).utf8))
  }

  /// Drawn again, to fit the new width.
  func resize(columns: Int, rows: Int) {
    self.columns = columns
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.onOutput?(Data(self.output(columns: self.columns).utf8))
    }
  }

  func write(_ data: Data) {}
  func close() {}
}
