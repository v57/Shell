import ComponentKit
import Foundation
import SwiftUI
import ShellKit
import ShellIntegrations

/// The Remote section: saved SSH hosts, each emitting its running sessions and
/// its persistent sessions as indented sub-rows. Web pages and database connections tunneled through a
/// host are in the Web and Databases sections, their tooltips naming the host.
/// Hidden entirely while the ssh feature is off (this section's own gate).
///
/// The Edit… sheet for a saved connection and the collapse state are local to
/// this section; the session rename, the database rename sheet and the filter
/// stay with the sidebar (`SidebarState` in SidebarChrome.swift — the Local
/// section shares them) and are handed in as `state`.
struct RemoteSectionView: View {
  @Environment(AppModel.self) private var model
  /// The sidebar's shared state (SidebarChrome.swift).
  let state: SidebarState
  /// Collapse state for this section, persisted across launches.
  @KitStorage("sidebar.remote.collapsed") private var remoteCollapsed = false
  /// The saved SSH connection currently being edited (opens the edit sheet).
  @State private var editingConfig: SSHConfig?

  private var flags: FeatureFlagsStore { .shared }

  var body: some View {
    sectionContent
      // The Edit… action on a saved SSH connection: the same form as new
      // connections, prefilled, saving in place (same id).
      .kitSheet(item: $editingConfig) { config in
        NewConnectionView(config: config)
      }
  }

  /// This section's card; the gate is the section's own.
  @ViewBuilder
  private var sectionContent: some View {
    if flags.isEnabled(.ssh) {
      let online = model.connections.filter { model.sessionID(for: $0) != nil }.count
      let offline = model.connections.count - online
      KitSection("Remote", systemImage: "globe", hue: .blue, isExpanded: .expanded(collapsed: $remoteCollapsed)) {
        // Each host drags with its sub-rows as one group; a file dropped on the
        // host uploads to its home folder (FileDropActions.swift).
        let shown = model.connections.filter { SSHConfigGroup.isShown($0, model: model, state: state) }
        ReorderableSection(shown, move: { source, destination in
          let move = FilteredMove(source, destination, shown: shown, in: model.connections)
          model.moveConnection(from: move.source, to: move.destination)
        }) { config in
          SSHConfigGroup(config: config, state: state, onEdit: { editingConfig = $0 })
        }
        .dragsAsGroup()
        .alsoAccepts(sidebarFileTypes) { config, _ in
          #if os(macOS)
          FileDrop.perform { model.requestFileDrop($0, on: .host(config)) }
          #else
          false
          #endif
        }
        if model.connections.isEmpty {
          // The first steps, the same as the + above and a host's Copy Public Key.
          SectionEmptyActions("Terminals on your servers, over SSH.") {
            Button("Add a Host", systemImage: "plus") { model.showingNewConnection = true }
            Button("Copy Public Key", systemImage: "key") { model.copyPublicKey() }
          }
        }
      } meta: {
        if model.connections.isEmpty {
          MetaLine("No hosts")
        } else {
          HStack(spacing: 4) {
            if online > 0 {
              StatusDot(hue: .green, size: 6)
              Text("\(online) online")
            }
            if online > 0, offline > 0 {
              Text("·").foregroundStyle(.kitTertiary)
            }
            if offline > 0 {
              StatusDot(hue: .gray, size: 6)
              Text("\(offline) offline")
            }
          }
        }
      } accessory: {
        Button("New SSH Connection", systemImage: "plus") {
          model.showingNewConnection = true
        }
        .kitHelp("New SSH connection")
      }
    } // end if (ssh section gate)
  }
}

/// A saved SSH connection (server) plus its running connections and its
/// persistent sessions. Emits one sidebar row per session, so the sidebar shows them all.
private struct SSHConfigGroup: View {
  @Environment(AppModel.self) private var model
  let config: SSHConfig
  /// The sidebar's shared state (SidebarChrome.swift): the session rename, the
  /// database rename sheet and the filter.
  let state: SidebarState
  let onEdit: (SSHConfig) -> Void
  private var flags: FeatureFlagsStore { .shared }

  /// The host's sub-rows pass the filter by their own name, or all of them when
  /// the host's name matches.
  private func shows(_ name: String) -> Bool {
    Self.shows(name, of: config, state: state)
  }

  private static func shows(_ name: String, of config: SSHConfig, state: SidebarState) -> Bool {
    state.matches(config.displayName) || state.matches(name)
  }

  /// Whether the host shows while the filter is on: its name matches, or one of its sub-rows' does.
  static func isShown(_ config: SSHConfig, model: AppModel, state: SidebarState) -> Bool {
    if state.matches(config.displayName)
      || model.shellSessions(for: config).contains(where: { state.matches(model.displayName(for: $0)) }) { return true }
    #if os(macOS) || os(Windows) || os(Linux)
    return model.persistentSessions(on: config).contains { state.matches(model.displayName(forScreen: $0)) }
    #else
    return false
    #endif
  }

  private var shellSessions: [TerminalSession] { model.shellSessions(for: config) }

  /// The host row and its sub-rows; the Remote section shows the group only when `isShown`.
  var body: some View {
    let sessions = shellSessions
    let shown = sessions.filter { shows(model.displayName(for: $0)) }
    hostRow
    // Only SSH SHELL sessions get a terminal row here (a host-bound web page or
    // database connection is in its own section). They are a reorderable list
    // of their own, so dragging a session never moves the host.
    ReorderableSection(shown, move: { source, destination in
      let move = FilteredMove(source, destination, shown: shown, in: sessions)
      model.moveSSHSession(for: config, from: move.source, to: move.destination)
    }) { session in
      SessionRow(
        session: session,
        defaultLabel: model.displayName(for: session),
        place: "On \(config.displayName)", hue: .blue,
        isRenaming: state.isRenamingSession(session.id),
        onRename: { model.renameSession(session.id, to: $0) }
      )
      .kitRowIndent(1)
      .kitContextMenu {
        Button("Rename…") { state.renamingSessionID = session.id }
        Divider()
        Button("Close Connection", role: .destructive) {
          model.removeSession(session.id)
        }
        .kitMenuPreview("Closes this connection to \(config.displayName). The host stays in your list.")
      }
    }
    // A file dropped on a running SSH session's row: ask whether to upload it
    // to the session's remote cwd or, for a file on this same host, to type
    // its path or go to its folder (FileDropActions.swift).
    .alsoAccepts(sidebarFileTypes) { session, _ in
      #if os(macOS)
      FileDrop.perform { model.requestFileDrop($0, on: .session(session.id)) }
      #else
      false
      #endif
    }
    #if os(macOS) || os(Windows) || os(Linux)
    ForEach(model.persistentSessions(on: config).filter { shows(model.displayName(forScreen: $0)) }) { info in
      // No Rename: it would have to run on the host.
      ScreenSessionRow(info: info, isRenaming: .constant(false), onRename: { _ in })
        .kitRowIndent(1)
        .kitContextMenu {
          if model.attachedSession(toScreen: info) == nil {
            Button("Attach") { model.attach(toRemoteScreen: info, on: config) }
          }
          Button("Close Session", role: .destructive) {
            model.closeRemoteScreenSession(info)
          }
          .kitMenuPreview("Ends the session on \(config.displayName) and anything still running in it.")
        }
    }
    #endif
  }

  /// The saved connection. A file dropped on it (the group's drop, in the Remote
  /// section) has no terminal cwd to follow, so it uploads to the server's home
  /// directory (~), once confirmed.
  private var hostRow: some View {
    SSHConfigRow(config: config)
      .kitContextMenu {
        Button("Connect") { model.connect(to: config) }
        Divider()
        // New-session entries bound to this host: the same preset actions the
        // row's trailing + menu offers while connected, but reachable from the
        // right-click menu even when the connection is closed. A web session
        // opens IMMEDIATELY (no setup sheet) with the URL field empty — the
        // user types the host's address and the page names itself.
        if flags.isEnabled(.web) {
          Button("Web Session", systemImage: "globe") {
            model.openNewWebSession(on: config)
          }
        }
        if flags.isEnabled(.database) {
          Button("Database", systemImage: "cylinder.split.1x2") {
            model.newDatabaseConnection(through: config)
          }
        }
        #if os(macOS) || os(Windows) || os(Linux)
        if flags.isEnabled(.screen) {
          Button("Persistent Session", systemImage: "shield.fill") {
            model.createRemoteScreenSession(on: config)
          }
          // A remote create must exec on the host's LIVE connection; it is
          // the only entry here that requires the host to be connected.
          .disabled(!model.hasLiveSSHConnection(to: config))
          .kitMenuPreview("Starts a session on \(config.displayName) that keeps running after you disconnect.")
          Button("Refresh Sessions", systemImage: "arrow.clockwise") {
            model.refreshPersistentSessions()
          }
        }
        #endif
        Divider()
        Button("Edit…") { onEdit(config) }
        Button("Copy Public Key") { model.copyPublicKey() }
        if flags.isEnabled(.authorizedKeys) {
          Button("Authorized Keys", systemImage: "key.2.on.ring") {
            model.showAuthorizedKeys(for: .ssh(config))
          }
          .help("Manage the selected connection's authorized keys")
          .accessibilityIdentifier("ssh-cell-\(config.host)")
        }
        Divider()
        Button("Delete Connection", role: .destructive) {
          model.deleteConnection(config)
        }
      }
  }
}

/// A saved SSH connection (server) in the sidebar. Clicking it opens a
/// new connection to that server.
private struct SSHConfigRow: View {
  @Environment(AppModel.self) private var model
  let config: SSHConfig
  private var flags: FeatureFlagsStore { .shared }

  var body: some View {
    let isConnected = model.sessionID(for: config) != nil
    // A device on the user's Hub, reached at its Hub Network address.
    let hub = model.hubDeviceName(for: config)
    SidebarRow(
      value: AppModel.Selection.ssh(config.id), config.displayName,
      systemImage: hub == nil ? "network" : "point.3.connected.trianglepath.dotted"
    ) {
      if isConnected {
        StatusDot(hue: .green)
          .accessibilityLabel("Connected")
          .transition(.scale.combined(with: .opacity))
        // Trailing + menu: create an ssh-tunnelled Web/Database session for
        // this connected host. Visible only while connected, items gated by
        // their feature flag. A web session opens immediately (no sheet).
        if flags.isEnabled(.web) || flags.isEnabled(.database) {
          KitMenuButton("New Session for This Host", systemImage: "plus", style: .button) {
            if flags.isEnabled(.web) {
              Button("Web Session", systemImage: "globe") {
                model.openNewWebSession(on: config)
              }
              .kitMenuPreview("Opens a web page through \(config.displayName).")
            }
            if flags.isEnabled(.database) {
              Button("Database", systemImage: "cylinder.split.1x2") {
                model.newDatabaseConnection(through: config)
              }
            }
          }
          .buttonStyle(.kitIcon)
          .kitHelp("New session for this host")
          .transition(.scale.combined(with: .opacity))
        }
      }
    }
    .animation(.kit, value: isConnected)
    // The tooltip: the address; a Hub device's, the device reached at its Hub Network address.
    .kitHelp(
      hub.map { "\($0) via Hub" } ?? "\(config.displayName)", meta: hub == nil ? "\(address)" : "At its Hub Network address",
      systemImage: hub == nil ? "network" : "point.3.connected.trianglepath.dotted", hue: hub == nil ? .blue : .gray)
  }

  /// "deploy@atlas.example.com:2222", the port only when it isn't 22.
  private var address: String {
    if let shown = ScreenshotDemo.shownAddress(of: config) { return shown }
    return (config.user.isEmpty ? config.host : "\(config.user)@\(config.host)") + (config.port == 22 ? "" : ":\(config.port)")
  }
}
