import CryptoKit
import Foundation
import ShellDatabaseEngines
import ShellKit
import VaultKit

/// Debug builds: `--screenshot-demo` runs Shell on made-up hosts, databases and notes for the screenshots
/// (`.dev/screenshots.json`), never the user's. The vault opens a fresh store in a temporary folder and never syncs;
/// its keys, passwords and the encrypted files' key are in memory (`VaultSecrets.useInMemoryStore()`), so a demo run
/// never reads or writes the user's keychain;
/// actions, web pages and history are the demo's own (debug builds share the installed app's defaults); the
/// screen/tmux monitor stays off, since it lists the Mac's real sessions (`--persistent-sessions` turns it on; launch
/// with your own `XDG_RUNTIME_DIR` for a `session` daemon of its own). `.dev/screenshots.json` also gives the launch a
/// `ZDOTDIR` with a plain prompt. Logins sign with a Secure Enclave key made for the run and kept in memory
/// (`SSHKeychain.demoKey`), never this Mac's key, so the demo never reads the keychain.
///
///   --screenshot-demo         the demo
///   --run <command>           typed into the first terminal
///   --note <name>             shows a demo note
///   --actions / --settings    opens that overlay
///   --appearance              opens Settings › Terminal
///   --features-off <a,b>      those features (their raw values) are off; --first-launch asks for them, as a fresh
///                             install does
///   --no-session-tool         this Mac has no `session` tool, for Settings
///   --feature-test <folder>   opens one of everything and turns each feature off and on (`FeatureDriver`)
///   --insert / --new-action  opens the Insert into Terminal or New Action sheet
///   --files                   shows the Files panel for the terminal
///   --edit-file <path>        opens a file of this Mac's (the simulator's) in the iPhone and iPad's file editor, as
///                             if it came from a host (Save then fails: there's no host)
///   --new-database            opens the New Database Connection sheet
///   --new-ssh-connection      opens the New Connection (SSH) sheet (not `--new-connection`: Database's
///                             `DebugDriver` opens its own New Connection sheet for that)
///   --run-action <name>       runs that demo action and shows its run
///   --web <url>               opens a web session on that page
///   --echo-terminal           opens a terminal on an echo, for checking terminal input on iOS without a host
///   --database-link <link>    adds a database connection from a link (`sqlite:///path/shop.db`, a server's URL)
///   --ssh-host <user@host:port>  adds an SSH host named "Test host" in place of the made-up atlas-web-1 (and the
///                             made-up databases); the link's connection goes through it
///   --ssh-host-name <name>    names that host
///   --ssh-host-fingerprint <SHA256:…>  trusts that host key, so no "Untrusted host key" question comes up
///   --ssh-host-shown <user@host>  what the title and the host's tooltip show as the host's address (a recording's
///                             test server runs as the Mac's own account: this keeps that name out of the picture)
///   --ssh-public-key <path>   writes the run's key (an `authorized_keys` line) to that file, for a test server
///   --database-name <name>    names the link's connection
///   --action <name>=<commands>  an action of the demo's (repeatable; in place of the made-up ones), in the Atlas
///                             category, run locally
///   --action-web <name>=<address>    the page an `--action` opens once it runs
///   --action-needs <name>=<action>   an `--action` started first (one given before it)
///   --sync-action <name>=<local folder>=<folder on the host>  a folder sync action to the `--ssh-host` host
///
/// Database's own arguments then open its pages, as in the Database app (DatabaseUI's `DebugDriver`): `--select
/// "Name/main/orders"` (a path of tree titles), `--new-query "SELECT 1" [--run]`, `--view cards|json`, `--filter`,
/// `--mode aggregate`, `--select-row N`, `--no-inspector`, `--edit-connection "Name"` and the rest.
///
/// A capture takes every scene in one launch: the next scene's arguments arrive through `Screenshots` and `open`
/// shows them in place, after undoing what the scene before left open.
enum ScreenshotDemo {
  static let isOn: Bool = {
    #if DEBUG
      CommandLine.arguments.contains("--screenshot-demo")
    #else
      false
    #endif
  }()

  static func value(_ option: String, in arguments: [String] = CommandLine.arguments) -> String? {
    guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return nil }
    return arguments[index + 1]
  }

  /// Every value of an option given more than once.
  static func values(_ option: String, in arguments: [String] = CommandLine.arguments) -> [String] {
    arguments.indices.filter { arguments[$0] == option && $0 + 1 < arguments.count }.map { arguments[$0 + 1] }
  }

  static func flag(_ option: String, in arguments: [String] = CommandLine.arguments) -> Bool {
    isOn && arguments.contains(option)
  }

  private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ShellScreenshotDemo")

  /// Actions and web pages of the demo, apart from the user's.
  static let defaults: UserDefaults = {
    let name = "dev.v57.sh.screenshot-demo"
    let defaults = UserDefaults(suiteName: name) ?? .standard
    defaults.removePersistentDomain(forName: name)
    // Everything on, but for `--features-off history,notes`; `--first-launch` asks, as a fresh install does.
    if !CommandLine.arguments.contains("--first-launch") {
      let off = value("--features-off")?.split(separator: ",").map(String.init) ?? []
      defaults.set(off, forKey: FirstLaunch.key)
    }
    return defaults
  }()

  static var historyFile: URL { folder.appendingPathComponent("history.shellhistory") }

  /// Before anything opens the vault: a fresh, empty store of the demo's own, with its keys and secrets in memory (as
  /// `ReviewRecording` does): the vault's keys, the hosts' and databases' passwords (`SSHKeychain`) and the key the
  /// history and the scan cache are encrypted with (`SecureFileStore`) never reach the user's keychain.
  static func prepare() {
    VaultSecrets.useInMemoryStore()
    #if DEBUG
      if let key = try? SecureEnclave.P256.Signing.PrivateKey() {
        SSHKeychain.demoKey = key
        if let path = value("--ssh-public-key") {
          let line = SSHKeychain.publicKeyOpenSSHLine(for: key, comment: "shell-demo") + "\n"
          // "~/…" is the app's own container on iPhone and iPad, whose path isn't known before the launch (and
          // whose Documents folder may not exist yet).
          let file = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
          try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try? line.write(to: file, atomically: true, encoding: .utf8)
        }
      }
    #endif
    try? FileManager.default.removeItem(at: folder)
    let vault = folder.appendingPathComponent("Vault", isDirectory: true)
    try? FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    setenv("VAULT_DIRECTORY", vault.path, 1)
  }

  /// The `--ssh-host` host's id.
  nonisolated(unsafe) private static var testHostID: UUID?

  /// What a host's address shows as (the title's status line, the host's tooltip): `--ssh-host-shown` for the test
  /// host, nil for every other host and outside the demo.
  static func shownAddress(of config: SSHConfig) -> String? {
    guard isOn, config.id == testHostID else { return nil }
    return value("--ssh-host-shown")
  }

  /// The host part of `shownAddress` (what "Connecting to …" names).
  static func shownHost(of config: SSHConfig) -> String {
    guard let shown = shownAddress(of: config) else { return config.host }
    return shown.split(separator: "@").last.map(String.init) ?? shown
  }

  /// The demo's notes by name, for `--note`.
  @MainActor private static var noteIDs: [String: UUID] = [:]
  /// The arguments of the scene on screen, and whether it typed a command into the terminal.
  @MainActor private static var shown: [String]?
  @MainActor private static var ranCommand = false

  /// The demo's records (the scene itself is `open`'s).
  @MainActor static func apply(to model: AppModel) {
    // A test host takes the made-up atlas-web-1's place, and its databases'.
    let testHostAddress = value("--ssh-host")
    let atlas = SSHConfig(name: "atlas-web-1", host: "web1.atlas.example.com", user: "deploy")
    let staging = SSHConfig(name: "staging", host: "staging.atlas.example.com", user: "maya")
    let pi = SSHConfig(name: "Raspberry Pi", host: "pi.local", user: "pi")
    // The test host first, as the list's first host.
    var testHost: SSHConfig?
    if let address = testHostAddress, let at = address.firstIndex(of: "@") {
      let server = address[address.index(after: at)...].split(separator: ":")
      let config = SSHConfig(
        name: value("--ssh-host-name") ?? "Test host", host: String(server[0]), user: String(address[..<at]),
        port: server.count > 1 ? Int(server[1]) ?? 22 : 22)
      model.updateConnection(config)
      testHost = config
      testHostID = config.id
      if let fingerprint = value("--ssh-host-fingerprint"), let store = VaultStore.shared {
        if var host = try? store.record(VaultHost.self, id: config.vaultID) {
          host.hostname = config.host
          host.port = config.port
          try? store.trust(fingerprint: fingerprint, for: host)
        } else {
          try? store.trust(fingerprint: fingerprint, host: config.host, port: config.port)
        }
      }
    }
    for config in testHostAddress == nil ? [atlas, staging, pi] : [staging, pi] { model.updateConnection(config) }
    #if DEBUG
    // Devices on the user's Hub, as the Vault app keeps them: the Hub glyph and its tooltip.
    for name in ["studio-mac", "home-nas"] {
      model.saveDemoHubDevice(SSHConfig(name: name, host: "\(name).hub.internal", user: "maya"))
    }
    #endif

    #if DEBUG
    if testHostAddress == nil {
    // Two used lately (the cache saved twice, as an app and a duplicate can), one unused for weeks: the Databases
    // card lists the first two and keeps Catalog behind Show 1 More.
    let day: TimeInterval = 24 * 3600
    model.saveDemoDatabaseConnection(
      DatabaseConnection(
        engine: .postgres, name: "Atlas production", host: "db.atlas.example.com", port: 5432, database: "atlas",
        username: "readonly", sshConfigID: atlas.id),
      usedAgo: 2 * 3600)
    for usedAgo in [day, 3 * day] {
      model.saveDemoDatabaseConnection(
        DatabaseConnection(engine: .redis, name: "Sessions cache", host: "cache.atlas.example.com", port: 6379),
        usedAgo: usedAgo)
    }
    model.saveDemoDatabaseConnection(
      DatabaseConnection(engine: .mongodb, name: "Catalog", host: "localhost", port: 27017, database: "catalog"),
      usedAgo: 30 * day)
    }
    #endif

    let given = values("--action").compactMap { entry -> (String, String)? in
      guard let equals = entry.firstIndex(of: "=") else { return nil }
      return (String(entry[..<equals]), String(entry[entry.index(after: equals)...]))
    }
    // `--action-web <name>=<address>` and `--action-needs <name>=<other action>`: an action's page and dependency.
    func pairs(_ option: String) -> [String: String] {
      Dictionary(values(option).compactMap { entry in
        entry.firstIndex(of: "=").map { (String(entry[..<$0]), String(entry[entry.index(after: $0)...])) }
      }, uniquingKeysWith: { $1 })
    }
    let web = pairs("--action-web"), needs = pairs("--action-needs")
    var savedIDs: [String: UUID] = [:]
    for (name, commands) in given {
      let id = UUID()
      savedIDs[name] = id
      model.actions.save(
        Action(
          id: id, name: name, category: "Atlas", commands: commands, webAddress: web[name] ?? "",
          dependencies: needs[name].flatMap { savedIDs[$0] }.map { [$0] } ?? []))
    }
    for entry in values("--sync-action") {
      let parts = entry.split(separator: "=", maxSplits: 2).map(String.init)
      guard parts.count == 3, let testHost else { continue }
      model.actions.save(
        Action(
          name: parts[0], category: "Atlas", appliesToLocal: false, sshConnectionIDs: [testHost.id],
          folderSync: FolderSyncSettings(localPath: parts[1], remotePath: parts[2])))
    }
    for (name, category, commands) in given.isEmpty && values("--sync-action").isEmpty ? [
      ("Build", "Atlas", "swift build"), ("Test", "Atlas", "swift test"), ("Deploy", "Atlas", "atlas deploy --tag v2.0"),
      ("Tail logs", "Servers", "journalctl -u atlas -f"), ("Restart", "Servers", "sudo systemctl restart atlas"),
      ("Disk usage", "Servers", "df -h"), ("Postgres", "Daemons", "postgres -D /usr/local/var/postgres"),
      ("Redis", "Daemons", "redis-server"),
    ] : [] {
      model.actions.save(
        Action(name: name, category: category, appliesToFutureSSHConnections: category == "Servers", commands: commands))
    }

    for (name, text) in [("Deploy checklist", deployChecklist), ("Release 2.0", releaseNotes)] {
      noteIDs[name] = model.notes.addNote(named: name, text: text, encrypted: false).id
    }

    if let link = value("--database-link"), let parsed = ConnectionLink.parse(link) {
      var profile = parsed.profile
      if let name = value("--database-name") { profile.name = name }
      if profile.name.isEmpty { profile.name = profile.displayName }
      if let testHost {
        profile.ssh.enabled = true
        profile.ssh.host = testHost.host
        profile.ssh.port = testHost.port
        profile.ssh.user = testHost.user
      }
      model.databases.save(profile, password: parsed.password, sshPassword: nil)
    }
  }

  /// A scene, from its arguments: the first one's at launch, the later ones' in place. Closes what the scene before
  /// opened and clears the command it typed, then selects the terminal, types `--run`'s command, shows `--note`'s note
  /// and opens `--actions`, `--settings`, `--new-database` or `--new-ssh-connection`.
  @MainActor static func open(_ arguments: [String], in model: AppModel) async {
    // The same scene again (its other appearance) is already on screen.
    guard arguments != shown else { return }
    shown = arguments

    model.showingActions = false
    model.showingNewAction = false
    model.editingAction = nil
    model.showingSettings = false
    model.showingCommandInsert = false
    model.showingNewConnection = false
    model.databaseWindow.showsNewConnection = false
    model.databaseWindow.editingProfileID = nil
    model.directoryBrowser.editedFile = nil
    let terminal = model.sessions.first
    if ranCommand, let terminal {
      terminal.clearStdout()
      ranCommand = false
    }
    model.selection = terminal.map { .session($0.id) }
    // The shell's first prompt at launch, or the prompt it redrew after the clear.
    if let terminal { await settle(terminal) }

    if let command = value("--run", in: arguments), let terminal {
      model.insertCommandText(command + "\n", into: terminal)
      ranCommand = true
      // The command's output, down to the next prompt.
      await settle(terminal) { $0.components(separatedBy: "\n").count > 1 }
    }
    if let name = value("--note", in: arguments), let id = noteIDs[name] ?? noteIDs.values.first {
      model.selection = .note(id)
    }
    if flag("--actions", in: arguments) { model.showingActions = true }
    if flag("--settings", in: arguments) { model.showingSettings = true }
    if flag("--appearance", in: arguments) { model.showAppearanceSettings() }
    if flag("--insert", in: arguments) { model.showingCommandInsert = true }
    if flag("--new-action", in: arguments) { model.createAction() }
    model.directoryBrowser.visible = flag("--files", in: arguments)
    if isOn, let path = value("--edit-file", in: arguments), let data = FileManager.default.contents(atPath: path) {
      let limit = RemoteFileDocument.maxBytes
      let contents = RemoteFileContents(
        path: path, data: data.prefix(limit), isTruncated: data.count > limit,
        stamp: RemoteFileStamp(size: UInt64(data.count), modified: nil))
      model.directoryBrowser.editedFile = RemoteFileDocument(
        name: (path as NSString).lastPathComponent, contents: contents,
        config: SSHConfig(name: "atlas-web-1", host: "web1.atlas.example.com", user: "deploy"), session: nil)
    }
    if flag("--new-database", in: arguments) { model.newDatabaseConnection() }
    if flag("--new-ssh-connection", in: arguments) { model.showingNewConnection = true }
    if let address = value("--web", in: arguments) { model.openWebSession(WebSession(url: address)) }
    #if DEBUG
      if flag("--echo-terminal", in: arguments) {
        let terminal = TerminalSession(transport: EchoTransport())
        model.sessions.append(terminal)
        model.selection = .session(terminal.id)
      }
    #endif
    if let name = value("--run-action", in: arguments), let action = model.actions.all.first(where: { $0.name == name }) {
      model.runAction(action)
      // The run's session, once it has started and printed something.
      try? await Task.sleep(for: .seconds(3))
      if let run = model.actionSessions.last { model.selection = .session(run.id) }
    }
    #if DEBUG
      // Database's pages, from its own arguments.
      LaunchOptions.arguments = arguments
      await DebugDriver.run(model.databaseWindow)
      #if os(macOS)
        await FeatureDriver.run(model)
      #endif
    #endif
  }

  /// Until the terminal shows a prompt on its last line (and `condition` holds for its text), with no new output for
  /// a moment; at most 10 seconds.
  @MainActor private static func settle(
    _ terminal: TerminalSession, until condition: (String) -> Bool = { _ in true }
  ) async {
    let start = Date.now
    var generation = terminal.snapshotGeneration
    var quietSince = Date.now
    while Date.now.timeIntervalSince(start) < 10 {
      try? await Task.sleep(for: .milliseconds(100))
      if terminal.snapshotGeneration != generation {
        generation = terminal.snapshotGeneration
        quietSince = .now
        continue
      }
      let text = terminal.snapshot.fullPlainText
      let last = text.components(separatedBy: "\n").last?.trimmingCharacters(in: .whitespaces) ?? ""
      let prompt = ["%", "$", "#"].contains { last.hasSuffix($0) }
      if prompt, condition(text), Date.now.timeIntervalSince(quietSince) >= 0.4 { return }
    }
  }

  private static let deployChecklist = """
    # Deploy checklist

    - [x] Tag the release
    - [x] Run the migrations on staging
    - [ ] Warm the cache on atlas-web-1
    - [ ] Post in #releases
    """

  private static let releaseNotes = """
    # Release 2.0

    Trips start on the first screen, and sync is faster for large trips.

    ## Steps

    1. `ssh atlas-web-1`
    2. `sudo systemctl restart atlas`
    3. Check `journalctl -u atlas -f` for a minute

    > Roll back with `atlas deploy --previous`.
    """
}

#if DEBUG
  /// `--echo-terminal`: a terminal whose input comes straight back. `stty size` answers with the size the pty
  /// was last given ("rows columns"), as a shell would.
  final class EchoTransport: TerminalTransport {
    var onOutput: ((Data) -> Void)?
    var onConnected: (() -> Void)?
    var onTerminated: ((String) -> Void)?
    var onExit: ((Int32) -> Void)?
    private var size = (rows: 24, columns: 80)
    private var line = ""

    func start() {
      onConnected?()
      onOutput?(Data("echo $ ".utf8))
    }

    func write(_ data: Data) {
      var output = ""
      for character in String(decoding: data, as: UTF8.self) {
        if character == "\r" || character == "\n" || character == "\r\n" {
          output += line == "stty size" ? "\r\n\(size.rows) \(size.columns)\r\necho $ " : "\r\necho $ "
          line = ""
        } else {
          output.append(character)
          line.append(character)
        }
      }
      onOutput?(Data(output.utf8))
    }

    func resize(columns: Int, rows: Int) { size = (rows, columns) }
    func close() {}
  }
#endif
