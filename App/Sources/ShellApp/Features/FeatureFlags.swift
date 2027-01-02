import ComponentKit
import Foundation
import SwiftUI

/// The parts of Shell that can be turned off in its settings. Off, a part is gone from the interface (the sidebar, the
/// toolbar, menus, shortcuts, the palette) and its background work is stopped; its data is kept (`AppModel`'s
/// `featuresChanged` closes what was open). Only the raw value is stored, so a case may be renamed but its raw value
/// never.
enum FeatureID: String, KitFeatureID {
  /// The sidebar's Recent section: the hosts and notes opened last. Off, nothing opened is noted either.
  case recent
  /// This computer's terminals. Off, the open ones are out of the list and go on running.
  case sessions
  /// The live CPU, GPU and power draw in This Mac's header.
  case monitoring
  /// The commands run in local terminals and actions.
  case history
  /// Persistent sessions (`session`, tmux, screen), here and on the connected hosts.
  case screen
  /// The saved hosts and the terminals on them. An action, a web page or a database that goes through a saved host
  /// still does while this is off.
  case ssh
  case web
  case database
  case notes
  /// The toolbar's Run, Build and Test, and the apps that open the folder.
  case smartActions
  /// The Files panel.
  case files
  case actions
  case authorizedKeys
  /// Shell's own page, cursor and output animations. Not in the list of features any more: Sounds & Motion has the
  /// switch for every v57 app. Who had turned it off keeps it off, and Settings › Terminal turns it on again.
  case animations

  /// What is shown inside another part, or works on it, is off with it: the gauges and the history are in the terminals'
  /// card, and smart actions read the folder of a local terminal. iPhone and iPad have no terminals of their own, and
  /// reach a server's authorized keys from its row.
  var needs: [FeatureID] {
    switch self {
    case .monitoring, .history, .smartActions: [.sessions]
    #if os(iOS) || os(Android)
    case .authorizedKeys: [.ssh]
    #endif
    default: []
    }
  }

  /// The features the settings and the first launch list, in the order of the window's picture. iPhone and iPad have
  /// no local terminals or smart actions.
  static var listed: [FeatureID] {
    #if os(iOS) || os(Android)
    [.recent, .ssh, .web, .database, .notes, .files, .actions, .authorizedKeys]
    #else
    allCases.filter { $0 != .animations }
    #endif
  }
}

extension KitFeatures where ID == FeatureID {
  /// Under the key Shell has always kept its list of turned-off features in. The screenshot demo has its own.
  static let shared = KitFeatures(
    offKey: FirstLaunch.key, defaults: ScreenshotDemo.isOn ? ScreenshotDemo.defaults : .standard)
}

/// Whether the features were ever chosen: the key of the turned-off ones is there, even when the list is empty. On a
/// fresh install it isn't, and the main window asks (`FeatureWelcomeView`). The first switch writes the key too.
struct FirstLaunch {
  static let key = "featureFlags.disabled"
  var defaults: UserDefaults = ScreenshotDemo.isOn ? ScreenshotDemo.defaults : .standard

  var needsSelection: Bool { defaults.object(forKey: Self.key) == nil }

  /// The welcome was passed: what is chosen now stands.
  func markConfigured() {
    if needsSelection { defaults.set([String](), forKey: Self.key) }
  }
}

// MARK: - What they are called

extension FeatureID {
  var title: String {
    switch self {
    case .recent: String(localized: "Recent")
    case .sessions: String(localized: "Sessions")
    case .monitoring: String(localized: "Monitoring")
    case .history: String(localized: "History")
    case .screen: String(localized: "Persistent Sessions")
    case .ssh: String(localized: "Remote")
    case .web: String(localized: "Web")
    case .database: String(localized: "Databases")
    case .notes: String(localized: "Notes")
    case .smartActions: String(localized: "Smart Actions")
    case .files: String(localized: "Files")
    case .actions: String(localized: "Actions")
    case .authorizedKeys: String(localized: "Authorized Keys")
    case .animations: String(localized: "Animations")
    }
  }

  /// What it does, in the list of features.
  @MainActor var help: String {
    switch self {
    case .recent: String(localized: "The servers and notes you opened last")
    case .sessions: String(localized: "The terminals open on this \(KitDevice.nameInSentence), in a list")
    case .monitoring: String(localized: "How busy this \(KitDevice.nameInSentence) is: CPU, GPU and power")
    case .history: String(localized: "The commands you ran on this \(KitDevice.nameInSentence)")
    case .screen: String(localized: "Terminals that go on after you close their window")
    case .ssh: String(localized: "Open a terminal on your servers, over SSH")
    case .web: String(localized: "Web pages, in tabs beside your terminals")
    case .database: String(localized: "Look into your databases, beside the terminal")
    case .notes: String(localized: "Encrypted notes, beside your terminals")
    case .smartActions: String(localized: "Buttons that build, test or run the folder you’re in")
    case .files: String(localized: "The files in the folder your terminal is in")
    #if os(iOS) || os(Android)
    case .actions: String(localized: "Commands you save once and run with a tap")
    case .authorizedKeys: String(localized: "Whose keys may sign in to a server")
    #else
    case .actions: String(localized: "Commands you save once and run with a click")
    case .authorizedKeys: String(localized: "Whose keys may sign in to your servers")
    #endif
    case .animations: String(localized: "Page, cursor and output animations")
    }
  }

  /// What is gone and what is kept while it is off.
  var offHelp: String {
    switch self {
    case .recent: String(localized: "The list is gone. What you open isn’t noted.")
    case .sessions: String(localized: "The list and its tabs are gone. What runs in them goes on.")
    case .monitoring: String(localized: "The gauges are gone. Nothing is measured.")
    case .history: String(localized: "The list is gone. New commands aren’t kept.")
    case .screen: String(localized: "They are out of the list. They keep running.")
    case .ssh: String(localized: "The list is gone and its connections are closed. Your servers are kept.")
    case .web: String(localized: "The list is gone. Your pages are kept.")
    case .database: String(localized: "The list is gone. Your connections are kept.")
    case .notes: String(localized: "The list is gone. Your notes are kept.")
    case .smartActions: String(localized: "The buttons are gone. Commands still work.")
    #if os(iOS) || os(Android)
    case .files: String(localized: "The button and the panel are gone. Your files stay.")
    #else
    case .files: String(localized: "The list, ⇧⌘F and ⇧⌘U are gone. Your files stay.")
    #endif
    case .actions: String(localized: "The list is gone. Your actions are kept.")
    case .authorizedKeys: String(localized: "The page is gone. Keys on servers stay.")
    case .animations: String(localized: "Shell stands still.")
    }
  }

  /// Its glyph and hue; the sidebar's where it has a section.
  var systemImage: String {
    switch self {
    case .recent: "clock"
    case .sessions: "terminal"
    case .monitoring: "gauge.with.needle"
    case .history: "clock.arrow.circlepath"
    case .screen: "square.stack"
    case .ssh: "server.rack"
    case .web: "globe"
    case .database: "cylinder.split.1x2"
    case .notes: "doc.text"
    case .smartActions: "wand.and.stars"
    case .files: "folder"
    case .actions: "bolt"
    case .authorizedKeys: "person.badge.key"
    case .animations: "sparkles"
    }
  }

  var hue: Hue {
    switch self {
    case .recent, .sessions: .gray
    case .monitoring: .green
    case .history, .authorizedKeys: .brown
    case .screen, .web: .teal
    case .ssh, .files: .blue
    case .database, .smartActions: .indigo
    case .notes: .orange
    case .actions: .purple
    case .animations: .pink
    }
  }
}
