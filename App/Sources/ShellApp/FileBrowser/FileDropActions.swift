#if os(macOS)
#if os(macOS)
import AppKit
#endif
import Foundation
import ShellIntegrations
import ShellKit

/// Where files were dropped.
enum FileDropTarget: Equatable {
  /// A session: its sidebar row, or its terminal.
  case session(UUID)
  /// A saved SSH host's row (no session, so no folder to follow: uploads land in the home folder).
  case host(SSHConfig)
  /// The Notes section.
  case notes
}

/// What the drop dialog offers for files dropped on a target.
enum FileDropAction: Hashable {
  /// Copies the files into a local session's folder.
  case copy
  /// Uploads the files to an SSH session's folder (a host row: its home folder).
  case upload
  /// Types the files' paths into the terminal, as Terminal does for a Finder drop.
  case insertPath
  /// `cd`s the terminal into the folder (a file: the folder it is in).
  case goToFolder
  /// Copies text files into new encrypted notes (the vault's encrypted storage).
  case copyToNote
  /// Opens text files in the Text Files section, editing the originals.
  case linkFile
}

/// A drop waiting for the user to pick a `FileDropAction` (the drop menu, FileDropMenu.swift).
struct FileDropRequest: Identifiable {
  let id = UUID()
  let files: [ShellFile]
  let target: FileDropTarget
  /// Where the pointer was when the files were dropped, in screen coordinates: the menu opens there.
  var location: CGPoint = NSEvent.mouseLocation
  /// The Shell window the files were dropped on (the one that shows the menu); nil when unknown.
  var windowNumber: Int? = FileDrop.windowUnderPointer()
}

/// Files dropped on Shell's targets: the dialog's choices and what each one does.
///
/// The PATH actions (`insertPath`, `goToFolder`) are offered only when the session can reach the files where they
/// are: local files in a local session, a host's files in a session on that same host. Copying always works: a remote
/// file is downloaded first, a local one uploaded.
extension AppModel {
  /// Asks what to do with `files` dropped on `target`, when there is anything to do.
  func requestFileDrop(_ files: [ShellFile], on target: FileDropTarget) {
    let request = FileDropRequest(files: files, target: target)
    guard !files.isEmpty, !fileDropActions(for: request).isEmpty else { return }
    fileDropRequest = request
  }

  func fileDropActions(for request: FileDropRequest) -> [FileDropAction] {
    switch request.target {
    case .session(let id):
      guard let session = session(id) else { return [] }
      var actions: [FileDropAction] = []
      switch kind(of: session) {
      case .local: actions.append(.copy)
      case .ssh: actions.append(.upload)
      default: break
      }
      if canReach(request.files, from: session) {
        actions.append(.insertPath)
        if request.files.count == 1 { actions.append(.goToFolder) }
      }
      return actions
    case .host:
      return [.upload]
    case .notes:
      let files = request.files.filter { !$0.isDirectory }
      guard !files.isEmpty else { return [] }
      return files.allSatisfy { $0.remote == nil } ? [.copyToNote, .linkFile] : [.copyToNote]
    }
  }

  /// What was dropped: the file's name, or how many items.
  func fileDropSubject(for request: FileDropRequest) -> String {
    request.files.count == 1 ? request.files[0].name : String(localized: "\(request.files.count) items")
  }

  /// Where it was dropped: the session, host or Notes.
  func fileDropTargetName(for request: FileDropRequest) -> String {
    switch request.target {
    case .session(let id): session(id).map { displayName(for: $0) } ?? String(localized: "Session")
    case .host(let config): config.displayName
    case .notes: String(localized: "Notes")
    }
  }

  /// What was dropped where, in one line (the menu's accessibility label).
  func fileDropTitle(for request: FileDropRequest) -> String {
    let what = request.files.count == 1 ? "“\(request.files[0].name)”" : fileDropSubject(for: request)
    return String(localized: "\(what) on \(fileDropTargetName(for: request))")
  }

  func fileDropTitle(of action: FileDropAction, for request: FileDropRequest) -> String {
    let plural = request.files.count > 1
    switch action {
    case .copy, .upload:
      let verb = action == .copy ? String(localized: "Copy") : String(localized: "Upload")
      if case .host = request.target { return String(localized: "\(verb) to Home Folder") }
      guard case .session(let id) = request.target, let folder = sessionFolder(id) else { return String(localized: "\(verb) Here") }
      return String(localized: "\(verb) to “\((folder as NSString).lastPathComponent)”")
    case .insertPath:
      return plural ? String(localized: "Insert Paths") : String(localized: "Insert Path")
    case .goToFolder:
      return request.files.first?.isDirectory == true ? String(localized: "Go to Folder") : String(localized: "Go to Enclosing Folder")
    case .copyToNote:
      return plural ? String(localized: "Copy to Encrypted Notes") : String(localized: "Copy to Encrypted Note")
    case .linkFile:
      return plural ? String(localized: "Link Files") : String(localized: "Link File")
    }
  }

  /// What a choice will do, for the drop menu's panel while it's highlighted.
  func fileDropPreview(of action: FileDropAction, for request: FileDropRequest) -> String {
    let files = request.files
    let single = files.count == 1 ? files[0] : nil
    let subject = single?.name ?? String(localized: "the \(files.count) items")
    switch action {
    case .copy:
      return String(localized: "Copies \(subject) into the folder this session is in.")
    case .upload:
      let folders = files.contains(where: \.isDirectory) ? String(localized: " Folders can’t be uploaded yet.") : ""
      let host = fileDropTargetName(for: request)
      if case .session(let id) = request.target, sessionFolder(id) != nil {
        return String(localized: "Sends \(subject) to the folder this session is in on \(host).\(folders)")
      }
      return String(localized: "Sends \(subject) to your home folder on \(host).\(folders)")
    case .insertPath:
      return single.map { String(localized: "Types the path of \($0.name) into the terminal.") }
        ?? String(localized: "Types the paths of \(subject) into the terminal.")
    case .goToFolder:
      guard let single else { return String(localized: "Changes this session’s folder.") }
      return single.isDirectory
        ? String(localized: "Changes this session’s folder to \(single.name).")
        : String(localized: "Changes this session’s folder to the one \(single.name) is in.")
    case .copyToNote:
      return single.map { String(localized: "Copies the text of \($0.name) into a new encrypted note. The file stays as it is.") }
        ?? String(localized: "Copies each file’s text into a new encrypted note of its own. The files stay as they are.")
    case .linkFile:
      return single.map { String(localized: "Opens \($0.name) under Text Files. Your edits change the file itself.") }
        ?? String(localized: "Opens the files under Text Files. Your edits change the files themselves.")
    }
  }

  /// What the choices mean, where they need it: the drop menu's panel says it after what was dropped where.
  func fileDropMessage(for request: FileDropRequest) -> String? {
    guard case .notes = request.target else { return nil }
    let skipped = request.files.filter(\.isDirectory).count
    var lines: [String] = []
    if fileDropActions(for: request).contains(.linkFile) {
      lines.append(String(localized: "A copy is a new note, encrypted and synced. A link edits the original file."))
    } else {
      lines.append(String(localized: "Remote files can only be copied into notes."))
    }
    if skipped > 0 { lines.append(String(localized: "Folders are skipped.")) }
    return lines.joined(separator: " ")
  }

  func performFileDrop(_ action: FileDropAction, for request: FileDropRequest) {
    fileDropRequest = nil
    let files = request.files
    switch (action, request.target) {
    case (.copy, .session(let id)), (.upload, .session(let id)):
      guard let session = session(id) else { return }
      dropFiles(files, on: session)
    case (.upload, .host(let config)):
      uploadToRemote(files, config: config, remoteDirectory: nil)
    case (.insertPath, .session(let id)):
      guard let session = session(id) else { return }
      // A name with control characters is never typed: the terminal would read them as keys (security audit H5).
      let words = files.compactMap { FileCommandBuilder.terminalWord($0.url.path) }
      guard words.count == files.count else { return refuseControlCharacters(in: files.map(\.url.path)) }
      // A trailing space, so the next path or argument can follow straight away (Terminal does the same).
      session.paste(words.joined(separator: " ") + " ")
      selection = .session(id)
    case (.goToFolder, .session(let id)):
      guard let session = session(id), let file = files.first else { return }
      let folder = file.isDirectory ? file.url.path : file.url.deletingLastPathComponent().path
      // Below the home folder as `~/…`: shorter to read in the terminal and its history.
      let home = NSHomeDirectory()
      let relative = folder.hasPrefix(home + "/") ? String(folder.dropFirst(home.count + 1)) : nil
      guard let word = FileCommandBuilder.terminalWord(relative ?? folder) else {
        return refuseControlCharacters(in: [folder])
      }
      session.send("cd " + (folder == home ? "~" : relative != nil ? "~/" + word : word) + "\r")
      selection = .session(id)
    case (.copyToNote, .notes):
      copyToNotes(files.filter { !$0.isDirectory })
    case (.linkFile, .notes):
      for file in files where !file.isDirectory && file.remote == nil { linkFile(file.url) }
    default:
      return
    }
  }

  // MARK: - Files panel

  /// Copies files dropped on the Files panel into the folder it shows. Files already on that machine are copied
  /// there by the panel's own `rsync`; the rest are downloaded or uploaded first.
  func dropFiles(_ files: [ShellFile], into browser: DirectoryBrowserModel) {
    guard let context = browser.context, !files.isEmpty else { return }
    let folder = browser.path
    let refresh = { Task { await browser.refresh() } }
    if context.isLocal {
      browser.copyIn(urls: files.filter { $0.remote == nil }.map(\.url))
      let remote = files.filter { $0.remote != nil }
      if !remote.isEmpty { copyLocally(remote, into: folder, then: { _ in _ = refresh() }) }
    } else if let config = context.kind.sshConfig {
      browser.copyIn(urls: files.filter { $0.remote?.id == config.id }.map(\.url))
      let others = files.filter { $0.remote?.id != config.id }
      if !others.isEmpty { uploadToRemote(others, config: config, remoteDirectory: folder, then: { _ in _ = refresh() }) }
    }
  }

  // MARK: - Sessions

  /// Copies files dropped onto a session into its current directory: a local session's with `FileManager`, an SSH
  /// session's over SFTP. Remote files are downloaded first.
  func dropFiles(_ files: [ShellFile], on session: TerminalSession) {
    guard !files.isEmpty else { return }
    switch kind(of: session) {
    case .local:
      copyLocally(files, into: session.currentDirectory?.path ?? NSHomeDirectory())
    case .ssh(let config):
      uploadToRemote(files, config: config, remoteDirectory: session.remoteCurrentDirectory?.path)
    default:
      return
    }
  }

  /// Whether `session` sees `files` at their paths: local files from a local shell, a host's files from a shell on
  /// that host.
  private func canReach(_ files: [ShellFile], from session: TerminalSession) -> Bool {
    switch kind(of: session) {
    case .local:
      return files.allSatisfy { $0.remote == nil }
    case .screen:
      return files.allSatisfy { $0.remote?.id == kind(of: session).sshConfig?.id }
    case .action(let spec):
      return files.allSatisfy { $0.remote?.id == spec.config?.id }
    case .ssh(let config):
      return files.allSatisfy { $0.remote?.id == config.id }
    case .web, .database:
      return false
    }
  }

  /// The folder a copy into the session lands in, when the session knows it.
  private func sessionFolder(_ id: UUID) -> String? {
    guard let session = session(id) else { return nil }
    switch kind(of: session) {
    case .local: return session.currentDirectory?.path ?? NSHomeDirectory()
    case .ssh: return session.remoteCurrentDirectory?.path
    default: return nil
    }
  }

  /// Says why a dropped path wasn't typed into the terminal.
  private func refuseControlCharacters(in paths: [String]) {
    let name = paths.first { FileCommandBuilder.terminalWord($0) == nil }
      .map { ($0 as NSString).lastPathComponent.unicodeScalars.map { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) ? "?" : String($0) }.joined() }
      ?? ""
    fileDropError = String(localized: "“\(name)” has control characters in its name, so Shell didn’t type it into the terminal.")
  }

  // MARK: - Copying

  private func copyLocally(_ files: [ShellFile], into directory: String, then done: @escaping @MainActor (Bool) -> Void = { _ in }) {
    Task {
      for file in files {
        let local: URL
        do {
          local = try await file.download()
        } catch {
          fileDropError = "Could not copy \(file.name): \(error.localizedDescription)"
          return done(false)
        }
        let message = await Task.detached(priority: .userInitiated) { () -> String? in
          let fm = FileManager.default
          do {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let src = local.standardizedFileURL.path
            let dest = URL(fileURLWithPath: directory)
              .appendingPathComponent(file.name)
              .standardizedFileURL.path
            // Dropping a file onto the directory it already lives in is a no-op.
            guard src != dest else { return nil }
            if fm.fileExists(atPath: dest) { try fm.removeItem(atPath: dest) }
            try fm.copyItem(atPath: src, toPath: dest)
            return nil
          } catch {
            return "Could not copy \(file.name): \(error.localizedDescription)"
          }
        }.value
        if let message {
          fileDropError = message
          return done(false)
        }
      }
      done(true)
    }
  }

  private func uploadToRemote(
    _ files: [ShellFile], config: SSHConfig, remoteDirectory: String?,
    then done: @escaping @MainActor (Bool) -> Void = { _ in }
  ) {
    Task {
      do {
        // Dial ONE auth-only connection for the whole drop (Secure Enclave auth
        // is expensive, so never re-auth per file), resolve the remote cwd — or
        // the login dir when dropping on a saved connection with no running
        // session — then push each file over the SFTP subsystem.
        let session = try await SSHSession.connect(config: config)
        defer { session.close() }
        let dir: String
        if let remoteDirectory, !remoteDirectory.isEmpty {
          dir = remoteDirectory
        } else {
          dir = try await session.remoteHomeDirectory()
        }
        for file in files {
          if file.isDirectory {
            fileDropError = "Uploading the folder \(file.name) over SSH isn't supported yet."
            continue
          }
          do {
            let local = try await file.download()
            // A file from another app may arrive as a security-scoped URL whose access
            // must be held across the SFTP read (which runs on a background
            // queue, past the drop closure). No-op for ordinary local/temp URLs.
            let scoped = local.startAccessingSecurityScopedResource()
            defer { if scoped { local.stopAccessingSecurityScopedResource() } }
            let remotePath = (dir as NSString).appendingPathComponent(file.name)
            try await session.uploadFile(localURL: local, remotePath: remotePath)
          } catch {
            fileDropError = "Could not upload \(file.name): \(error.localizedDescription)"
            return done(false)
          }
        }
        done(true)
      } catch {
        fileDropError = "Could not upload to \(config.displayName): \(error.localizedDescription)"
        done(false)
      }
    }
  }

  // MARK: - Notes

  /// The largest file copied into a note (the Text Files editor's limit too).
  private static let maxNoteFileBytes = 2 * 1024 * 1024

  /// Copies text files into new encrypted notes, named after the files, and shows the last one.
  private func copyToNotes(_ files: [ShellFile]) {
    let limit = Self.maxNoteFileBytes
    Task {
      var last: NotesStore.NoteSummary?
      for file in files {
        do {
          let local = try await file.download()
          let text = try await Task.detached(priority: .userInitiated) { () throws -> String? in
            let data = try Data(contentsOf: local)
            guard data.count <= limit, !data.contains(0) else { return nil }
            return String(data: data, encoding: .utf8)
          }.value
          guard let text else {
            fileDropError = "\(file.name) isn't a text file (or is over 2 MB), so it wasn't copied into Notes."
            continue
          }
          last = notes.addNote(named: file.url.deletingPathExtension().lastPathComponent, text: text, encrypted: true)
        } catch {
          fileDropError = "Could not copy \(file.name) into Notes: \(error.localizedDescription)"
        }
      }
      if let last { selection = .note(last.id) }
    }
  }

  // MARK: - Linked files

  private static let linkedFilesKey = "linkedTextFiles"

  private var linkedFilePaths: [String] {
    get { UserDefaults.standard.stringArray(forKey: Self.linkedFilesKey) ?? [] }
    set { UserDefaults.standard.set(newValue, forKey: Self.linkedFilesKey) }
  }

  /// Opens a local text file in the Text Files section, where edits go to the file itself, and keeps it there
  /// across launches until it is closed.
  func linkFile(_ url: URL) {
    let path = url.standardizedFileURL.path
    if !linkedFilePaths.contains(path) { linkedFilePaths.append(path) }
    openFile(URL(fileURLWithPath: path))
  }

  /// Forgets a linked file (it was closed).
  func unlinkFile(_ url: URL) {
    linkedFilePaths.removeAll { $0 == url.standardizedFileURL.path }
  }

  /// Reopens the linked files that still exist, without selecting them (launch).
  func reopenLinkedFiles() {
    for path in linkedFilePaths where FileManager.default.fileExists(atPath: path) {
      openFile(URL(fileURLWithPath: path), select: false)
    }
  }
}
#endif
