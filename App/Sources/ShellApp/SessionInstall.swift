#if os(macOS) || os(Windows) || os(Linux)
import ComponentKit
import Foundation
import ShellIntegrations
import ShellKit
import SwiftUI

/// The question a new persistent session starts with where the `session` tool isn't installed: install it, go on
/// without it, or don't ask there again (`SessionInstallSheet`). The session is created once it's answered
/// (`AppModel.createSession(after:)`); closing the sheet creates none.
struct SessionInstallOffer: Identifiable {
  /// Where the session was asked for, and so where `session` would be installed.
  enum Place {
    /// Here, the session starting in `directory`.
    case thisComputer(directory: String?)
    case host(SSHConfig)
  }

  let id = UUID()
  let place: Place
}

extension SessionInstallOffer.Place {
  private static let declinedKey = "sessionInstallDeclined"
  private static var defaults: UserDefaults { ScreenshotDemo.isOn ? ScreenshotDemo.defaults : .standard }

  /// What Don't Ask Again is kept by: each computer has its own answer.
  private var key: String {
    switch self {
    case .thisComputer: "local"
    case .host(let config): config.id.uuidString
    }
  }

  /// False after Don't Ask Again, and on Windows, where Shell's local terminals can't use `session`.
  var isOffered: Bool {
    #if os(Windows)
    if case .thisComputer = self { return false }
    #endif
    return !(Self.defaults.stringArray(forKey: Self.declinedKey) ?? []).contains(key)
  }

  func stopOffering() {
    var declined = Self.defaults.stringArray(forKey: Self.declinedKey) ?? []
    guard !declined.contains(key) else { return }
    declined.append(key)
    Self.defaults.set(declined, forKey: Self.declinedKey)
  }

  /// "this Mac", or the host's name.
  var name: String {
    switch self {
    case .thisComputer: String(localized: "this \(KitDevice.nameInSentence)")
    case .host(let config): config.displayName
    }
  }

  /// Installs `session` there; returns what went wrong, nil when it's installed.
  func install() async -> String? {
    switch self {
    case .thisComputer: await Task.detached { SessionInstaller.runHere() }.value
    case .host(let config): await SessionInstaller.run(on: config)
    }
  }
}

/// Runs `session`'s official installer, which puts the latest release from GitHub in ~/.local/bin. Only ever on the
/// user's click.
enum SessionInstaller {
  /// curl, or wget on a host without it.
  private nonisolated static let command =
    "set -o pipefail; url=https://raw.githubusercontent.com/v57/session/main/install/session.sh; "
    + "if command -v curl >/dev/null; then curl -fsSL --connect-timeout 15 \"$url\"; else wget -qO- \"$url\"; fi | bash"

  /// On this computer. Blocks; returns what the installer reported when it failed.
  nonisolated static func runHere() -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", command]
    let errors = Pipe()
    process.standardError = errors
    process.standardOutput = FileHandle.nullDevice
    do {
      try process.run()
    } catch {
      return error.localizedDescription
    }
    let output = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus != 0 else { return nil }
    return failure(output: String(decoding: output, as: UTF8.self), status: process.terminationStatus)
  }

  /// On a host, over a connection of its own: the terminal's would stand still during the download.
  static func run(on config: SSHConfig) async -> String? {
    do {
      let result = try await SSHCommandRunner(config: config, timeout: 180)
        .run(inDirectory: ".", "bash -c " + FileCommandBuilder.shellQuote(command))
      return result.exitCode == 0 ? nil : failure(output: result.output, status: result.exitCode)
    } catch {
      return error.localizedDescription
    }
  }

  /// The last line the installer printed: the reason it gave.
  private nonisolated static func failure(output: String, status: Int32) -> String {
    let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    return lines.last { !$0.isEmpty } ?? String(localized: "The installer stopped with status \(status)")
  }
}

/// Asks whether to install `session` for the persistent session being created: what it adds, and Don't Ask Again,
/// Skip and Install. It stays open while installing, and says why when that fails.
struct SessionInstallSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.kitDismiss) private var dismiss
  let offer: SessionInstallOffer

  @State private var isInstalling = false
  @State private var errorMessage: String?

  var body: some View {
    KitSheet(
      title: "Install session?",
      meta: "A small open-source tool that keeps terminals running. It isn't installed on \(offer.place.name).",
      systemImage: "shield.fill", hue: .indigo, status: isInstalling ? .working : .idle, width: 480
    ) {
      FormCard(footer: "Downloads from GitHub to ~/.local/bin. Skip uses tmux or screen instead.") {
        FormRow("Keeps Running", help: keepsRunning, systemImage: "infinity", hue: .green)
        FormRow(
          "Picks Up Where You Left Off", help: "Reopening shows what was printed meanwhile, up to 2,000 lines",
          systemImage: "clock.arrow.circlepath", hue: .blue)
        FormRow(
          "Feels Like a Plain Terminal", help: "No prefix key or status bar, unlike tmux and screen",
          systemImage: "terminal", hue: .gray)
        FormRow(
          "Opens Anywhere", help: "Type session and its name in any terminal, in several at once",
          systemImage: "macwindow.on.rectangle", hue: .purple)
      }
      if let errorMessage {
        FormCard {
          FormRow("session wasn't installed", systemImage: "exclamationmark.triangle", hue: .red, error: "\(errorMessage)")
        }
      }
    } footer: {
      Button("Don't Ask Again") {
        offer.place.stopOffering()
        create()
      }
      .disabled(isInstalling)
      Button("Skip") { create() }
        .disabled(isInstalling)
      Button(isInstalling ? "Installing…" : errorMessage == nil ? "Install" : "Try Again") { install() }
        .buttonStyle(.kitPrimary)
        .keyboardShortcut(.defaultAction)
        .disabled(isInstalling)
    }
    .kitSheetDismissDisabled(isInstalling)
  }

  /// Quitting, not closing: Close Session and ⌘W end the session.
  private var keepsRunning: LocalizedStringKey {
    switch offer.place {
    case .thisComputer: "Quit Shell, and what runs in it goes on"
    case .host: "Quit Shell or lose the connection, and what runs in it goes on"
    }
  }

  private func create() {
    dismiss()
    model.createSession(after: offer)
  }

  private func install() {
    isInstalling = true
    errorMessage = nil
    Task {
      errorMessage = await offer.place.install()
      isInstalling = false
      if errorMessage == nil { create() }
    }
  }
}
#endif
