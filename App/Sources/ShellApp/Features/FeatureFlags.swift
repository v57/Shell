import Foundation
import Observation

/// The single registry of toggleable features in Shell.
///
/// A feature that is disabled is removed from BOTH the UI and from background
/// activity, but disabling NEVER deletes that feature's persisted data —
/// re-enabling restores the prior state. This enum enumerates every flag the
/// app can turn on/off; `FeatureFlagsStore` is the sole persistence/read layer
/// for it.
enum FeatureID: String, CaseIterable, Identifiable {
  /// Motion in the terminal and the pages: detail-page transitions, the
  /// gliding terminal cursor and output typing out (the sidebar and the other
  /// ComponentKit views follow the kit's own motion). First, so it leads the
  /// features list. Also off while the system's Reduce Motion is on.
  case animations
  /// The sidebar's Recent section: the hosts and notes opened last. Off, nothing opened is noted either.
  case recent
  case sessions
  case screen
  case ssh
  case notes
  case history
  case actions
  case smartActions
  case monitoring
  case files
  case authorizedKeys
  /// Reserved for a future built-in web-session/browser feature.
  case web
  /// Reserved for a future embedded database feature.
  case database

  var id: String { rawValue }

  /// The features this platform has, in list order. iOS has no local
  /// terminals (Sessions, Screen, History, Monitoring), Files panel or Smart
  /// Actions, so their toggles would do nothing there.
  static var available: [FeatureID] {
    #if os(iOS) || os(Android)
    allCases.filter { ![.sessions, .screen, .history, .smartActions, .monitoring, .files].contains($0) }
    #else
    allCases
    #endif
  }

  /// Human-readable name, for surfacing a toggle in settings/UI.
  var label: String {
    switch self {
    case .animations: return String(localized: "Animations")
    case .recent: return String(localized: "Recent")
    case .sessions: return String(localized: "Sessions")
    case .screen: return String(localized: "Screen sessions")
    case .ssh: return String(localized: "SSH")
    case .notes: return String(localized: "Notes")
    case .history: return String(localized: "History")
    case .actions: return String(localized: "Actions")
    case .smartActions: return String(localized: "Smart Actions")
    case .monitoring: return String(localized: "Monitoring")
    case .files: return String(localized: "Files")
    case .authorizedKeys: return String(localized: "Authorized Keys")
    case .web: return String(localized: "Web")
    case .database: return String(localized: "Database")
    }
  }

  /// A short, human-readable explanation of what the feature does, surfaceable
  /// alongside `label` on a settings toggle row.
  var description: String {
    switch self {
    case .animations: return String(localized: "Page, cursor and output animations")
    case .recent: return String(localized: "Hosts and notes opened last, at the top of the sidebar")
    case .sessions: return String(localized: "Local terminal sessions")
    case .screen: return String(localized: "GNU screen / tmux persistent sessions")
    case .ssh: return String(localized: "SSH connections and remote terminals")
    case .notes: return String(localized: "Encrypted notes")
    case .history: return String(localized: "Local command history")
    case .actions: return String(localized: "Saved commands and actions")
    case .smartActions: return String(localized: "Per-directory project actions")
    case .monitoring: return String(localized: "Live CPU / GPU / wattage stats")
    case .files: return String(localized: "Files panel and file browsing")
    case .authorizedKeys: return String(localized: "SSH authorized keys")
    case .web: return String(localized: "In-app web sessions")
    case .database: return String(localized: "Database connections")
    }
  }
}

/// Persists which features are disabled, backed by `UserDefaults`.
///
/// Every feature defaults to ON; only a deliberate opt-out is ever stored. A
/// `FeatureID` is written to the disabled set when turned off and removed when
/// turned back on. This store never touches anything else — in particular it
/// never deletes or mutates a feature's own persisted data (notes, sessions,
/// history, ...), so disabling a feature and re-enabling it restores the exact
/// prior state.
///
/// `@Observable` so UI observing the store re-evaluates `isEnabled` on every
/// flip. It is maintained on the main actor to match the app target's
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`; background work should hop to
/// the main actor to read feature state.
@MainActor
@Observable
final class FeatureFlagsStore {
  /// The shared instance used by UI and background work alike.
  static let shared = FeatureFlagsStore()

  private static let disabledKey = "featureFlags.disabled"
  private let defaults: UserDefaults

  /// Raw values of the features currently disabled. Stored (not derived) so
  /// the `@Observable` machinery notifies on every flip.
  private(set) var disabledRaw: Set<String> = []

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    reload()
  }

  /// The single public read point for feature state. True unless the feature
  /// has been explicitly disabled.
  func isEnabled(_ feature: FeatureID) -> Bool {
    !disabledRaw.contains(feature.rawValue)
  }

  /// Turns a feature on/off. Only the flag changes — never the feature's data.
  func setEnabled(_ enabled: Bool, for feature: FeatureID) {
    var next = disabledRaw
    if enabled {
      next.remove(feature.rawValue)
    } else {
      next.insert(feature.rawValue)
    }
    guard next != disabledRaw else { return }
    disabledRaw = next
    persist()
  }

  /// True on a fresh install, until the user has made a first feature
  /// selection (or dismissed the welcome once). "Unset" means the
  /// disabled-set key has never been written to `UserDefaults` — distinct
  /// from "all enabled", which still leaves the key unset until the first
  /// selection is committed.
  var needsFirstLaunchSelection: Bool {
    defaults.object(forKey: Self.disabledKey) == nil
  }

  /// Records that the user has seen and passed the first-launch "choose your
  /// features" welcome, so it does not reappear on every launch. Commits the
  /// CURRENT selection (even when empty) just by writing the disabled-set key;
  /// this never touches any feature's own persisted data.
  func markConfigured() {
    defaults.set(disabledRaw.sorted(), forKey: Self.disabledKey)
  }

  private func reload() {
    disabledRaw = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
  }

  private func persist() {
    defaults.set(disabledRaw.sorted(), forKey: Self.disabledKey)
  }
}
