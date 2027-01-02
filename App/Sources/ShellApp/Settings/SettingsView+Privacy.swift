import ComponentKit
import SwiftUI
import VaultUI
#if os(macOS) || os(Windows) || os(Linux)
import UpdateKit
#endif

/// Settings › Privacy: who Shell talks to, when and why (docs/Privacy-and-Security.md says the same at length), and
/// what it keeps in iCloud.
extension SettingsView {
  /// What Shell keeps in iCloud, for its own pane and for Apple's line here. Actions, web pages and history stay on the
  /// device.
  static let inICloud = [
    VaultICloudItem(
      "Servers", "Addresses, sign-ins and the server keys you trusted", systemImage: "server.rack",
      said: String(localized: "servers")),
    VaultICloudItem(
      "Database connections", "The same ones as in Database", systemImage: "cylinder.split.1x2",
      said: String(localized: "database connections"), is: .databases),
    VaultICloudItem(
      "Notes", "The same ones as in Markdown", systemImage: "doc.text", said: String(localized: "notes"), is: .notes),
    VaultICloudItem(
      "Public keys", "Your devices’, and those you added by hand", systemImage: "person.badge.key",
      said: String(localized: "public keys")),
    VaultICloudItem(
      "Saved passwords", "Through iCloud Keychain", systemImage: "key", said: String(localized: "saved passwords"),
      is: .passwords),
    VaultICloudItem(
      "Accounts", "Personal and the ones you made, with their names", systemImage: "person.2",
      said: String(localized: "accounts"), is: .accounts),
  ]

  private func when(_ feature: FeatureID, _ when: LocalizedStringKey) -> LocalizedStringKey {
    features.isOn(feature) ? when : "Not now: \(feature.title) is off."
  }

  var privacyPane: some View {
    SettingsPane("Privacy", systemImage: "lock", hue: .green, id: "privacy") {
      KitPrivacyParties("Shell") {
        KitPrivacyParty(
          "Your servers", systemImage: "server.rack",
          // An action, a database and a web page reach a saved server with Remote off as well.
          when: features.isOn(.ssh)
            ? "When you open one. If a connection drops, Shell dials again."
            : "Remote is off: only for an action, a database or a web page that goes through one.",
          why: "For terminals, files and what goes through them.")
        KitPrivacyParty(
          "Your databases", systemImage: "cylinder.split.1x2", when: when(.database, "When you open one."),
          why: "Straight to it, or through its server.")
        KitPrivacyParty(
          "Web pages", systemImage: "globe", when: when(.web, "When you open one."),
          why: "The site sees your IP address, or your server’s.")
        KitPrivacyParty(
          "Servers of pictures in notes", systemImage: "photo", when: when(.notes, "Only after you choose Load Images."),
          why: "They see your IP address. No cookies are sent.")
        #if os(macOS) || os(Windows) || os(Linux)
        KitPrivacyParty(
          "GitHub, for the session tool", systemImage: "arrow.triangle.merge",
          when: when(.screen, "Only when you choose to install it."),
          why: "The tool is downloaded from there, here or on the server it’s for.")
        #endif
        #if os(macOS)
        KitPrivacyParty(
          "DuckDB’s download", systemImage: "arrow.down.circle",
          when: when(.database, "Only when you choose to download it."), why: "It opens DuckDB, CSV and Parquet files.")
        KitPrivacyParty(
          "Your project’s package hosts", systemImage: "square.stack",
          when: when(.smartActions, "When you build or run it with its button."),
          why: "The project’s own tools fetch what it uses.")
        KitPrivacyParty(
          "Apple, to notarize and upload", systemImage: "apple.logo",
          when: when(.smartActions, "When you open Notarization on a project."), why: "It gets the app you built.")
        #endif
        VaultICloudParty(keeps: Self.inICloud)
        #if os(macOS) || os(Windows) || os(Linux)
        UpdatePrivacyParty(updater: .shell)
        #endif
      }
    }
    .words("data server network internet tracking telemetry analytics")
    .finds(finds)
  }

  private var finds: [KitFind] {
    var finds: [KitFind] = [
      .fact("Nothing goes to us", words: "tracking analytics telemetry", systemImage: "hand.raised"),
      .fact("Your servers", words: "ssh connect", group: "Who Shell talks to", systemImage: "server.rack"),
      .fact("Your databases", group: "Who Shell talks to", systemImage: "cylinder.split.1x2"),
      .fact("Web pages", words: "site ip address", group: "Who Shell talks to", systemImage: "globe"),
      .fact("Servers of pictures in notes", words: "images load", group: "Who Shell talks to", systemImage: "photo"),
    ]
    #if os(macOS) || os(Windows) || os(Linux)
    finds.append(
      .fact("GitHub, for the session tool", words: "download", group: "Who Shell talks to", systemImage: "arrow.triangle.merge"))
    #endif
    #if os(macOS)
    finds += [
      .fact("DuckDB’s download", words: "csv parquet", group: "Who Shell talks to", systemImage: "arrow.down.circle"),
      .fact("Your project’s package hosts", words: "swift packages build", group: "Who Shell talks to", systemImage: "square.stack"),
      .fact("Apple, to notarize and upload", words: "notary app store connect", group: "Who Shell talks to", systemImage: "apple.logo"),
    ]
    #endif
    finds += VaultICloudParty.finds
    #if os(macOS) || os(Windows) || os(Linux)
    finds += UpdatePrivacyParty.finds(.shell)
    #endif
    return finds
  }
}
