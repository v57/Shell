import ComponentKit
import SwiftUI

/// Settings › Features.
extension SettingsView {
  var featuresPane: KitFeaturesPane<FeatureID> {
    KitFeaturesPane(features) { list } picture: { Self.picture }
  }

  /// Shell's window made small, for the picture the parts are turned off in. In the order of the sidebar and the
  /// toolbar; what the window here hasn't (iPad has no local terminals) is left out by the kit.
  private static var picture: KitPicture<FeatureID> {
    KitPicture(
      sidebar: [
        .card(.part(.recent)), .card(.part(.actions)),
        .card(.part(.sessions), .part(.monitoring), .part(.history), .part(.screen)), .card(.part(.ssh)),
        .card(.part(.database)), .card(.part(.web)), .card(.part(.notes)),
      ],
      toolbar: [.space, .part(.smartActions), .part(.files)],
      page: [.terminal(tabs: .sessions)],
      outside: [.authorizedKeys])
  }

  @KitFeaturesBuilder<FeatureID> private var list: [KitFeature<FeatureID>] {
    KitFeature(.recent)
    KitFeature(.sessions).words("local terminal tab shell").only(on: .mac).asksToTurnOff(while: ends(.sessions)) { askToEnd(.sessions, $0) }
    KitFeature(.monitoring).words("stats graphs wattage usage").only(on: .mac)
    KitFeature(.history).words("past commands output").only(on: .mac)
    persistentSessions
    KitFeature(.ssh) { PublicKeyRow() }
      .words("ssh host connection")
      .finds(KitFind("SSH public key", words: "my key copy"))
      .asksToTurnOff(while: ends(.ssh)) { askToEnd(.ssh, $0) }
    KitFeature(.web).words("browser site")
    KitFeature(.database) {
      GroupRow("Sort by") {
        KitPicker("Sort by", selection: $databaseSort.animation(.kit), options: DatabaseSort.allCases.map { ($0.title, $0) })
      }
      GroupRow("Hide unused for a week", help: "They stay saved") {
        Toggle("Hide unused for a week", isOn: $hidesUnusedDatabases.animation(.kit)).toggleStyle(.kitSwitch).kitLabelsHidden()
      }
    }
    .words("sql postgres mysql redis")
    .finds(
      KitFind("Sort by", words: "order databases", values: ["Recently Used", "Name"]),
      KitFind("Hide unused for a week", words: "old databases"))
    KitFeature(.notes) {
      GroupRow("Encrypt new notes", help: "Their files in Markdown too. Here they always are") {
        Toggle("Encrypt new notes", isOn: $encryptsNewNotes).toggleStyle(.kitSwitch).kitLabelsHidden()
      }
    }
    .finds(KitFind("Encrypt new notes", words: "lock secret"))
    KitFeature(.smartActions).words("scheme project xcode build test run open with").only(on: .mac)
      .asksToTurnOff(while: ends(.smartActions)) { askToEnd(.smartActions, $0) }
    KitFeature(.files).words("browser panel upload")
    savedActions
    KitFeature(.authorizedKeys).words("ssh key access who can log in")
  }

  private var savedActions: KitFeature<FeatureID> {
    let feature = idiom.isTouch
      ? KitFeature(.actions) {
        // The Mac has it in the Shell menu.
        GroupRow("Create action from session", help: "From what you typed in the open one") {
          Button("Create…") {
            model.showingSettings = false
            model.createActionFromCurrentSession()
          }
          .buttonStyle(.kit)
          .disabled(!model.canCreateActionFromCurrentSession)
        }
      }
      .finds(KitFind("Create action from session"))
      : KitFeature(.actions)
    return feature.words("command palette shortcut").asksToTurnOff(while: ends(.actions)) { askToEnd(.actions, $0) }
  }

  // MARK: What ends with a feature

  private func ends(_ feature: FeatureID) -> Bool { !model.sessionsEnding(with: feature).isEmpty }

  /// Says what is under way and ends with the feature, before it goes off.
  private func askToEnd(_ feature: FeatureID, _ turnOff: @escaping @MainActor () -> Void) {
    let count = model.sessionsEnding(with: feature).count
    let message: LocalizedStringKey = switch (feature, count) {
    case (.ssh, 1): "A server is connected. Its terminal closes, and what runs in it ends."
    case (.ssh, _): "\(count) terminals on your servers are connected. They close, and what runs in them ends."
    case (.sessions, 1): "A smart action is running, and it stops. Your terminals go on."
    case (.sessions, _): "\(count) smart actions are running, and they stop. Your terminals go on."
    case (_, 1): "One is running, and it stops."
    default: "\(count) are running, and they stop."
    }
    ask(
      Question(
        title: "Turn off \(feature.title)?", message: message, systemImage: feature.systemImage, confirm: "Turn Off",
        action: turnOff))
  }

  // MARK: Persistent sessions

  private var persistentSessions: KitFeature<FeatureID> {
    let feature = KitFeature(.screen).words("screen tmux daemon keep running").only(on: .mac)
    #if os(macOS)
    let agent = model.sessionAgent
    if agent.isInstallingTool { return feature.note("Installing the session tool…", .working) }
    if agent.isAvailable { return feature }
    if let why = agent.toolErrorMessage {
      return feature.note("Couldn’t install the session tool. \(why)", .failed, button: "Try Again…") { ask(.installSessionTool(model)) }
    }
    return feature.note("Uses tmux or screen until the session tool is installed", button: "Install…") {
      ask(.installSessionTool(model))
    }
    #else
    return feature
    #endif
  }
}

extension KitFeature where ID == FeatureID {
  /// The feature in its own words (`FeatureID.title` and the rest), which the first launch has too.
  init(_ id: FeatureID) {
    self.init(id, id.title, help: id.help, offHelp: id.offHelp, systemImage: id.systemImage, hue: id.hue)
  }

  init(_ id: FeatureID, @ViewBuilder options: () -> some View) {
    self.init(
      id, id.title, help: id.help, offHelp: id.offHelp, systemImage: id.systemImage, hue: id.hue, options: options)
  }
}

/// Copies this device's public key. The key is made the first time it's asked for, so not before the button is pressed.
private struct PublicKeyRow: View {
  @Environment(AppModel.self) private var model
  @State private var line: String?
  @State private var failure: String?

  private var help: LocalizedStringKey {
    if let failure { "Couldn’t read this device’s key. \(failure)" } else { "To add to a server that should let you in" }
  }

  var body: some View {
    GroupRow("SSH public key", help: help) {
      if let line {
        // It was copied as it was read: the button says so at once.
        KitCopyButton(value: line, copiedWhen: line).buttonStyle(.kit)
      } else {
        Button("Copy", action: copy).buttonStyle(.kit)
      }
    }
  }

  private func copy() {
    do {
      let line = try model.publicKeyLine()
      KitPasteboard.copy(line)
      self.line = line
    } catch {
      failure = error.localizedDescription
    }
  }
}
