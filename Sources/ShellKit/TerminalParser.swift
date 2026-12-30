import SwiftUI
import Foundation

// ANSI/VT terminal output parser (byte state machine) + grid model.
// Extracted from the Shell app (TerminalView.swift) into the Terminal library.

// MARK: - Parser

public final class TerminalOutputParser {
  private let sendResponse: (String) -> Void
  private var grid = TerminalGrid(rows: 24, columns: 80)
  private var alternateGrid = TerminalGrid(rows: 24, columns: 80)
  private var usingAlternateScreen = false
  private var state: ParserState = .ground
  private var pendingOSC = ""
  private var pendingCSI = ""
  private var utf8Buffer: [UInt8] = []
  private var utf8Remaining = 0
  /// The last character written, for REP.
  private var lastPrinted: Character?
  private(set) var bracketedPasteEnabled = false
  /// Bumped on content-invalidating events (full clears, RIS, alt-screen
  /// switches) so stale selections can be dropped (see TerminalSession).
  private(set) var selectionEpoch = 0
  /// Serializes parser mutation (consume on the parse queue) against the
  /// session's main-thread reads (snapshot, resize, clearStdout, paste
  /// mode). All mutation happens on ONE queue (the parse queue) so the
  /// lock is only contended by reads — cheap.
  private let lock = NSLock()
  /// The parse queue: background QoS so parsing lands on efficiency cores
  /// and never blocks the main thread. All parser mutation runs here.
  private let parseQueue = DispatchQueue(
    label: "ShellKit.TerminalOutputParser.parse",
    qos: .utility   // background-ish: efficiency cores
  )
  /// How many `consumeAsync` chunks the parse queue has finished. The
  /// session compares it with the chunks it handed over to tell whether a
  /// snapshot missed output that was still queued. Guarded by `lock`.
  private var parsedAsyncChunkCount = 0

  public init(sendResponse: @escaping (String) -> Void) {
    self.sendResponse = sendResponse
    // The alternate screen (1049) has no scrollback of its own. tmux's
    // pane history comes from region scrolls ON the alt screen, which we
    // capture into the alt grid's scrollback (see recordsRegionScroll).
    alternateGrid.recordsScrollback = false
    alternateGrid.reflowsOnResize = false
  }

  /// Consumes output asynchronously on the parse queue. The snapshot is
  /// published later by the session's coalescing timer; callers that need
  /// the result synchronously use `snapshot()` (which locks).
  public func consumeAsync(_ data: Data) {
    parseQueue.async { [self] in
      lock.lock()
      defer { lock.unlock() }
      consumeLocked(data)
      parsedAsyncChunkCount += 1
    }
  }

  /// The number of `consumeAsync` chunks parsed so far.
  public var parsedAsyncChunks: Int {
    lock.lock()
    defer { lock.unlock() }
    return parsedAsyncChunkCount
  }

  /// Blocks until every previously-enqueued `consumeAsync` block has run.
  /// Used by `flushPendingOutput` so a synchronous publish sees all the
  /// output that was already delivered. Safe from the main thread: the
  /// parse queue is a serial background queue, so `sync` from main never
  /// deadlocks (the parse blocks never hop back to main).
  public func drainParseQueue() {
    parseQueue.sync {}
  }

  /// Waits at most `timeout` for the previously-enqueued `consumeAsync`
  /// blocks; true when they all ran. For the main thread's interactive
  /// paths (resize, Cmd+K): while a command floods output the backlog can
  /// take seconds, and the session's publish picks up the rest on its next
  /// ticks (it publishes again while parsed and received chunks differ).
  @discardableResult
  public func drainParseQueue(timeout: DispatchTimeInterval) -> Bool {
    let drained = DispatchSemaphore(value: 0)
    parseQueue.async { drained.signal() }
    return drained.wait(timeout: .now() + timeout) == .success
  }

  /// Consumes output on the CALLING thread (used by tests and by
  /// synchronous paths). Serialized against other access via `lock`.
  public func consume(_ data: Data) {
    lock.lock()
    defer { lock.unlock() }
    consumeLocked(data)
  }

  private func consumeLocked(_ data: Data) {
    for byte in data {
      consume(byte: byte)
    }
  }

  public func resize(columns: Int, rows: Int) {
    lock.lock()
    defer { lock.unlock() }
    grid.resize(rows: rows, columns: columns)
    alternateGrid.resize(rows: rows, columns: columns)
  }

  public func snapshot() -> TerminalSnapshot {
    snapshot(clearDirty: true)
  }

  /// Snapshot of the active grid. When `clearDirty` is true (default), the
  /// grid's dirty-line set is consumed: the returned snapshot carries the
  /// lines that changed SINCE THE PREVIOUS snapshot, and the grid starts
  /// fresh. Callers that snapshot repeatedly without the session's
  /// coalescing (e.g. tests) pass `clearDirty: false` to accumulate.
  public func snapshot(clearDirty: Bool) -> TerminalSnapshot {
    lock.lock()
    defer { lock.unlock() }
    return snapshotLocked(clearDirty: clearDirty)
  }

  /// Snapshot the session's coalescing timer takes: consumes the dirty set
  /// AND reflects `bracketedPasteEnabled` (a parser field the session
  /// reads for paste wrapping) into the snapshot so the main thread never
  /// touches parser state unsynchronized.
  public func snapshotForPublish() -> TerminalSnapshot {
    lock.lock()
    defer { lock.unlock() }
    var s = snapshotLocked(clearDirty: true)
    s.bracketedPasteEnabled = bracketedPasteEnabled
    return s
  }

  private func snapshotLocked(clearDirty: Bool) -> TerminalSnapshot {
    let active = activeGrid
    let dirty = clearDirty ? consumeDirtyLinesLocked() : active.dirtyLines
    var s = TerminalSnapshot(
      rows: active.rows,
      columns: active.columns,
      cells: active.cells,
      scrollback: active.scrollback,
      scrollbackWrapped: active.scrollbackWrapped,
      scrolledLineCount: active.scrolledLineCount,
      gridWrapped: active.rowWrapped,
      cursor: active.cursor,
      showCursor: active.showCursor,
      cursorBackground: active.cursorBackground,
      message: nil,
      selectionEpoch: selectionEpoch,
      dirtyLines: dirty
    )
    // Every snapshot says which grid it shows: history capture numbers the
    // two screens' lines separately.
    s.usesAlternateScreen = usingAlternateScreen
    return s
  }

  /// Reads and clears the ACTIVE grid's dirty set (the snapshot consumes
  /// it so the next snapshot reports only what changed since). Must be
  /// called with `lock` held.
  private func consumeDirtyLinesLocked() -> Set<Int> {
    let dirty = activeGrid.dirtyLines
    mutateActiveGrid { $0.clearDirtyLines() }
    return dirty
  }

  /// Cmd+K "clean stdout": erase the scrollback and every row except the
  /// cursor's, keeping the current prompt line. Bumps the selection epoch
  /// so any selection (now pointing at erased content) is dropped.
  /// Locked: called from the main thread, serialized against the parse
  /// queue.
  func clearStdout() {
    lock.lock()
    defer { lock.unlock() }
    mutateActiveGrid { $0.clearStdout() }
    selectionEpoch += 1
  }
  
  var activeGrid: TerminalGrid {
    usingAlternateScreen ? alternateGrid : grid
  }
  
  /// Mutates the active grid IN PLACE. Copying it out and writing it back
  /// (`var g = activeGrid; update(&g); grid = g`) leaves two references to
  /// the cell/scrollback/dirty-set buffers during `update`, so every write
  /// copy-on-writes the whole grid — per byte of output.
  private func mutateActiveGrid(_ update: (inout TerminalGrid) -> Void) {
    if usingAlternateScreen {
      update(&alternateGrid)
    } else {
      update(&grid)
    }
  }
  
  private func consume(byte: UInt8) {
    switch state {
    case .ground:
      handleGround(byte: byte)
      
    case .escape:
      handleEscape(byte: byte)
      
    case .charset:
      // SCS designator byte (part of ESC ( X / ESC ) X): consume and drop.
      state = .ground
      
    case .csi:
      handleCSI(byte: byte)
      
    case .osc:
      handleOSC(byte: byte)

    case .controlString:
      // ESC starts the terminator (ST, ESC \) or a new sequence; CAN and SUB
      // abort the string.
      if byte == 0x1b {
        state = .escape
      } else if byte == 0x18 || byte == 0x1a {
        state = .ground
      }
    }
  }
  
  private func handleGround(byte: UInt8) {
    switch byte {
    case 0x1b:
      state = .escape
    case 0x07:
      break
    case 0x08:
      mutateActiveGrid { $0.backspace() }
    case 0x09:
      mutateActiveGrid { $0.tab() }
    case 0x0a:
      mutateActiveGrid { $0.lineFeed() }
    case 0x0d:
      mutateActiveGrid { $0.carriageReturn() }
    case 0x0c:
      mutateActiveGrid { $0.clearScreen() }
      selectionEpoch += 1
    case 0x0e, 0x0f:
      break
    default:
      if byte >= 0x80 {
        handleUTF8(byte: byte)
      } else if byte >= 0x20 && byte <= 0x7e {
        appendPrintable(byte: byte)
      }
    }
  }
  
  private func handleEscape(byte: UInt8) {
    switch byte {
    case UInt8(ascii: "["):
      pendingCSI = ""
      state = .csi
    case UInt8(ascii: "]"):
      pendingOSC = ""
      state = .osc
    case UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
      // DCS, APC, PM and SOS strings, e.g. the kitty graphics query Claude
      // Code sends once it knows the terminal's name. None is supported, and
      // their text is not output: drop everything up to the terminator.
      state = .controlString
    case UInt8(ascii: "("), UInt8(ascii: ")"):
      // SCS: character-set designation, e.g. ESC ( B = select ASCII into
      // G0. tmux emits these on every redraw; the designator byte is part
      // of the sequence, NOT a printable character — print it and stray
      // "B"s appear on screen. The app only renders ASCII, so consume
      // the designator and ignore the designation.
      state = .charset
    case UInt8(ascii: "7"):
      mutateActiveGrid { $0.saveCursor() }
      state = .ground
    case UInt8(ascii: "8"):
      mutateActiveGrid { $0.restoreCursor() }
      state = .ground
    case UInt8(ascii: "c"):
      mutateActiveGrid { $0.reset() }
      selectionEpoch += 1
      state = .ground
    case UInt8(ascii: "D"):
      mutateActiveGrid { $0.lineFeed() }
      state = .ground
    case UInt8(ascii: "M"):
      mutateActiveGrid { $0.reverseIndex() }
      state = .ground
    case UInt8(ascii: "E"):
      mutateActiveGrid { grid in
        grid.carriageReturn()
        grid.lineFeed()
      }
      state = .ground
    case UInt8(ascii: "H"):
      state = .ground
    default:
      state = .ground
    }
  }
  
  private func handleCSI(byte: UInt8) {
    // Parameter bytes (0x30-0x3f) AND intermediate bytes (0x20-0x2f) stay
    // inside the CSI sequence; only the final byte (0x40-0x7e) dispatches.
    // Intermediates matter for DECSCUSR "CSI Ps SP q" (cursor style, sent
    // by ink/prompt_toolkit TUIs): treating the space as the final byte
    // ended the sequence early and leaked its trailing "q" into the grid
    // as a literal character — the "random q on updated lines" bug.
    if byte >= 0x20 && byte <= 0x3f {
      let scalar = UnicodeScalar(byte)
      pendingCSI.append(Character(scalar))
      return
    }
    
    let parsed = parseCSI(pendingCSI)
    let params = parsed.params
    let marker = parsed.marker
    let privateMode = marker == "?"
    pendingCSI = ""
    state = .ground

    // A private marker (? > < =) makes a DIFFERENT sequence that only
    // shares its final byte with the plain one: CSI ? u is the kitty
    // keyboard query, CSI > 1 u / CSI < u push/pop kitty flags, CSI > 4 m
    // is xterm modifyOtherKeys, CSI ? s / CSI ? r are XTSAVE/XTRESTORE.
    // Dispatched as SCORC/SGR/SCOSC/DECSTBM they moved the cursor or
    // changed attributes — Claude Code's startup CSI ? u restored the
    // cursor its launch ESC 7 had saved, so every later relative redraw
    // landed rows too high. Only finals that read the marker get marked
    // sequences; DECSED/DECSEL (CSI ? J / CSI ? K) run as plain erases.
    if marker != nil, !Self.markerAwareFinals.contains(byte) {
      return
    }

    switch byte {
    case UInt8(ascii: "A"):
      mutateActiveGrid { $0.moveCursor(rowDelta: -max(params.first ?? 1, 1), columnDelta: 0) }
    case UInt8(ascii: "B"):
      mutateActiveGrid { $0.moveCursor(rowDelta: max(params.first ?? 1, 1), columnDelta: 0) }
    case UInt8(ascii: "C"):
      mutateActiveGrid { $0.moveCursor(rowDelta: 0, columnDelta: max(params.first ?? 1, 1)) }
    case UInt8(ascii: "D"):
      mutateActiveGrid { $0.moveCursor(rowDelta: 0, columnDelta: -max(params.first ?? 1, 1)) }
    case UInt8(ascii: "E"):
      mutateActiveGrid { grid in
        grid.moveCursor(rowDelta: max(params.first ?? 1, 1), columnDelta: -grid.cursor.column)
      }
    case UInt8(ascii: "F"):
      mutateActiveGrid { grid in
        grid.moveCursor(rowDelta: -max(params.first ?? 1, 1), columnDelta: -grid.cursor.column)
      }
    case UInt8(ascii: "G"), UInt8(ascii: "`"):
      // CHA, HPA
      mutateActiveGrid { $0.setCursor(column: max((params.first ?? 1) - 1, 0)) }
    case UInt8(ascii: "d"):
      // VPA: the row alone; the column stays. macOS's top places every line with it.
      mutateActiveGrid { $0.setCursor(row: max((params.first ?? 1) - 1, 0)) }
    case UInt8(ascii: "a"):
      // HPR
      mutateActiveGrid { $0.moveCursor(rowDelta: 0, columnDelta: max(params.first ?? 1, 1)) }
    case UInt8(ascii: "e"):
      // VPR
      mutateActiveGrid { $0.moveCursor(rowDelta: max(params.first ?? 1, 1), columnDelta: 0) }
    case UInt8(ascii: "H"), UInt8(ascii: "f"):
      let row = max((params.first ?? 1) - 1, 0)
      let column = max((params.dropFirst().first ?? 1) - 1, 0)
      mutateActiveGrid { $0.setCursor(row: row, column: column) }
    case UInt8(ascii: "b"):
      // REP: Linux's terminfo for xterm draws rules and bars with it.
      if let lastPrinted {
        mutateActiveGrid { grid in
          for _ in 0..<min(max(params.first ?? 1, 1), grid.rows * grid.columns) { grid.put(lastPrinted) }
        }
      }
    case UInt8(ascii: "J"):
      mutateActiveGrid { $0.eraseDisplay(mode: params.first ?? 0) }
      // ED 2/3 clear the whole screen: any selection is stale.
      if (params.first ?? 0) >= 2 { selectionEpoch += 1 }
    case UInt8(ascii: "K"):
      mutateActiveGrid { $0.eraseLine(mode: params.first ?? 0) }
    case UInt8(ascii: "X"):
      mutateActiveGrid { $0.eraseChars(max(params.first ?? 1, 1)) }
    case UInt8(ascii: "P"):
      mutateActiveGrid { $0.deleteChars(max(params.first ?? 1, 1)) }
    case UInt8(ascii: "@"):
      mutateActiveGrid { $0.insertChars(max(params.first ?? 1, 1)) }
    case UInt8(ascii: "L"):
      mutateActiveGrid { $0.insertLines(max(params.first ?? 1, 1)) }
    case UInt8(ascii: "M"):
      mutateActiveGrid { $0.deleteLines(max(params.first ?? 1, 1)) }
    case UInt8(ascii: "S"):
      // SU: scroll the screen up (pushes lines into the scrollback).
      mutateActiveGrid { $0.scrollUp(count: max(params.first ?? 1, 1)) }
    case UInt8(ascii: "T"):
      // SD: scroll the screen down (blank lines appear at the top).
      mutateActiveGrid { $0.scrollDown(count: max(params.first ?? 1, 1)) }
    case UInt8(ascii: "m"):
      mutateActiveGrid { $0.applySGR(params) }
    case UInt8(ascii: "s"):
      mutateActiveGrid { $0.saveCursor() }
    case UInt8(ascii: "u"):
      mutateActiveGrid { $0.restoreCursor() }
    case UInt8(ascii: "c"):
      // Device Attributes: DA1 (CSI c / CSI ? c) and DA2 (CSI > c)
      if marker == ">" {
        sendResponse("\u{1b}[>1;95;0c")
      } else {
        sendResponse("\u{1b}[?1;2c")
      }
    case UInt8(ascii: "q"):
      // XTVERSION (CSI > q or CSI > 0 q, with or without the intermediate
      // space) — answered with a DCS string (DCS > | text ST): any other
      // shape reaches the program as typed text. DECSCUSR (CSI Ps SP q,
      // cursor style) — deliberately ignored: the view draws its own cursor,
      // and consuming the sequence without rendering is correct for shaped
      // cursors.
      if marker == ">", (params.first ?? 0) == 0 {
        sendResponse("\u{1b}P>|Shell 1.0\u{1b}\\")
      }
    case UInt8(ascii: "n"):
      if params.first == 6 {
        let grid = activeGrid
        let response = "\u{1b}[\(grid.cursor.row + 1);\(grid.cursor.column + 1)R"
        sendResponse(response)
      }
    case UInt8(ascii: "h"):
      handleModeChange(params: params, privateMode: privateMode, enabled: true)
    case UInt8(ascii: "l"):
      handleModeChange(params: params, privateMode: privateMode, enabled: false)
    case UInt8(ascii: "r"):
      // DECSTBM: set scrolling region
      let top = max((params.first ?? 1) - 1, 0)
      // A 0 or missing bottom means the last row.
      let bottom = params.count > 1 && params[1] > 0 ? params[1] - 1 : nil
      mutateActiveGrid { $0.setScrollRegion(top: top, bottom: bottom) }
    default:
      break
    }
  }
  
  /// CSI finals whose handlers accept a private marker (see `handleCSI`).
  private static let markerAwareFinals: Set<UInt8> = [
    UInt8(ascii: "c"), UInt8(ascii: "q"), UInt8(ascii: "n"),
    UInt8(ascii: "h"), UInt8(ascii: "l"), UInt8(ascii: "J"), UInt8(ascii: "K"),
  ]

  private func handleOSC(byte: UInt8) {
    if byte == 0x07 {
      handleOSCString(pendingOSC)
      pendingOSC = ""
      state = .ground
      return
    }
    
    if byte == 0x1b {
      state = .escape
      return
    }
    
    let scalar = UnicodeScalar(byte)
    pendingOSC.append(Character(scalar))
  }
  
  private func handleOSCString(_ string: String) {
    // Title and other OSC sequences are ignored for now.
    if string.hasPrefix("0;") || string.hasPrefix("2;") {
      return
    }
  }
  
  private func appendPrintable(byte: UInt8) {
    let character = Character(UnicodeScalar(byte))
    lastPrinted = character
    mutateActiveGrid { $0.put(character) }
  }
  
  /// Incremental UTF-8 decoder. Multibyte sequences (>= 0x80) are buffered in
  /// the ground state and only written to the grid once complete; invalid
  /// sequences are discarded so the grid never shows mojibake.
  private func handleUTF8(byte: UInt8) {
    if byte >= 0xc2 && byte <= 0xf4 {
      utf8Buffer = [byte]
      if byte <= 0xdf {
        utf8Remaining = 1
      } else if byte <= 0xef {
        utf8Remaining = 2
      } else {
        utf8Remaining = 3
      }
      return
    }
    
    if byte >= 0x80 && byte <= 0xbf, !utf8Buffer.isEmpty {
      utf8Buffer.append(byte)
      utf8Remaining -= 1
      if utf8Remaining == 0 {
        if let string = String(bytes: utf8Buffer, encoding: .utf8),
           let scalar = string.unicodeScalars.first {
          lastPrinted = Character(scalar)
          mutateActiveGrid { $0.put(Character(scalar)) }
        }
        utf8Buffer = []
      }
      return
    }
    
    // Stray continuation byte or invalid lead byte.
    utf8Buffer = []
    utf8Remaining = 0
  }
  
  private func parseCSI(_ raw: String) -> (marker: Character?, params: [Int]) {
    var string = raw
    var marker: Character?
    if let first = string.first, first == "?" || first == ">" || first == "<" || first == "=" {
      marker = first
      string.removeFirst()
    }
    // Strip intermediate bytes (0x20-0x2f, e.g. the space in "2 ") that
    // were accumulated alongside parameters so they still parse:
    // DECSCUSR "2 " -> [2], XTVERSION ">0 " -> marker ">", [0].
    string.removeAll { $0.asciiValue.map { $0 >= 0x20 && $0 <= 0x2f } ?? false }
    guard !string.isEmpty else { return (marker, []) }
    let params = string.split(separator: ";").compactMap { Int($0) }
    return (marker, params)
  }
  
  private func handleModeChange(params: [Int], privateMode: Bool, enabled: Bool) {
    guard privateMode else { return }
    for param in params {
      switch param {
      case 25:
        mutateActiveGrid { $0.showCursor = enabled }
      case 47, 1047, 1049:
        // Alternate screen. 1049 additionally saves/restores the cursor.
        if enabled {
          if param == 1049 {
            if usingAlternateScreen {
              alternateGrid.saveCursor()
            } else {
              grid.saveCursor()
            }
          }
          usingAlternateScreen = true
          alternateGrid.reset()
          // tmux (and other apps that scroll the WHOLE pane with a
          // top-aligned region) drives its pane history through region
          // scrolls on the alt screen; capture those lines into the
          // scrollback so tmux sessions get real scrolling.
          alternateGrid.recordsRegionScroll = true
        } else {
          usingAlternateScreen = false
          if param == 1049 {
            grid.restoreCursor()
          }
        }
        // Screen switch replaces the visible content: selections are stale.
        selectionEpoch += 1
      case 2004:
        bracketedPasteEnabled = enabled
      default:
        break
      }
    }
  }
}

private enum ParserState {
  case ground
  case escape
  /// Inside a character-set designation (SCS): ESC ( X / ESC ) X.
  /// The designator byte is consumed and dropped (the app renders ASCII).
  case charset
  case csi
  case osc
  /// Inside a DCS, APC, PM or SOS string, whose bytes are dropped.
  case controlString
}

struct TerminalGrid {
  var rows: Int
  var columns: Int
  var cells: [TerminalCell]
  var cursor: TerminalCursor
  var savedCursor: TerminalCursor?
  var currentAttributes: TerminalCell
  var showCursor: Bool
  var cursorBackground: Color
  var scrollTop: Int
  var scrollBottom: Int
  /// xterm (xenl) "wrap pending" state: a character written at the last
  /// column does not wrap until the next printable character is written.
  /// A CR (or other non-printing cursor movement) cancels the pending wrap.
  var wrapPending: Bool

  /// Per-screen-row flag: `rowWrapped[r]` is true when row `r`'s content
  /// arrived as a soft-wrap continuation of the row above it (i.e. the row
  /// above hit the last column and wrapped). This is what distinguishes a
  /// line broken by autowrap (one long logical line) from a real newline
  /// (two separate lines). It alone lets resize re-flow wrapped lines and
  /// lets copy/history re-join them — the grid keeps every other operation
  /// physical. Maintained in `put`, `scrollUp`/`scrollDown`/`eraseRow`, and
  /// shift by `insertLines`/`deleteLines`.
  private(set) var rowWrapped: [Bool]

  /// True when lines scrolled off the top should be kept in `scrollback`.
  /// The alternate screen (1049) has no scrollback, so its grid sets false.
  var recordsScrollback = true
  /// True when lines that scroll off the top in a REGION scroll (scroll
  /// region narrower than the full screen) should be kept in `scrollback`.
  /// tmux scrolls its pane with a top-aligned region (rows 1..N-1, the
  /// status line excluded) — that scrolling IS the tmux history, so the
  /// alt screen captures it into the scrollback (giving tmux sessions
  /// real scrollback). Ordinary apps that use mid-screen regions (vim,
  /// less) keep their old behavior: those lines are not terminal history.
  var recordsRegionScroll = false
  /// False for the alternate screen: a resize crops and pads its rows (as
  /// xterm does) instead of re-flowing them, since the full-screen program on
  /// it redraws at the new size. A re-flow there moved the rows a narrower
  /// screen wrapped into a scrollback the alt screen doesn't have.
  var reflowsOnResize = true
  /// Screen rows whose VISIBLE content changed since the last snapshot
  /// (the snapshot consumes the set). Only cell-writing operations mark
  /// rows — pure cursor movement and SGR changes do not (nothing paints).
  /// Used by the session to skip no-op publishes and by the renderer to
  /// rebuild only changed lines.
  fileprivate(set) var dirtyLines: Set<Int> = []
  /// Scrollback lines, oldest first. Each row keeps its historical width;
  /// trailing blank/clear-background cells are trimmed to save memory.
  private(set) var scrollback: [[TerminalCell]] = []
  /// Per-scrollback-row version of `rowWrapped`, kept in sync with
  /// `scrollback` (same index, either may hold the flag across the
  /// scrollback/grid seam).
  private(set) var scrollbackWrapped: [Bool] = []
  /// Ordinal of the next logical line to begin below the scrollback: the
  /// number of logical lines that ever started in the scrollback, including
  /// ones since trimmed at `scrollbackLimit` or cleared. It keeps growing
  /// once the scrollback is full (where `scrollback.count` stays constant),
  /// and counts LOGICAL lines so a resize re-flow keeps every line's
  /// ordinal (see `TerminalSnapshot.scrolledLineCount`).
  private(set) var scrolledLineCount = 0
  /// Matches Terminal.app's default scrollback size.
  static let scrollbackLimit = 10_000
  /// Lines the scrollback may grow past `scrollbackLimit` before its head is
  /// trimmed back to the limit in one go. Trimming one line per line pushed
  /// shifted all 10,000 rows each time: a long output parsed in quadratic time.
  static let scrollbackSlack = 1_000

  init(rows: Int, columns: Int) {
    self.rows = rows
    self.columns = columns
    self.cells = Array(repeating: TerminalCell.space, count: max(rows, 1) * max(columns, 1))
    self.rowWrapped = Array(repeating: false, count: max(rows, 1))
    self.cursor = .zero
    self.savedCursor = nil
    self.currentAttributes = TerminalCell.space
    self.showCursor = true
    self.cursorBackground = TerminalPalette.selectionBackground
    self.scrollTop = 0
    self.scrollBottom = max(rows - 1, 0)
    self.wrapPending = false
  }
  
  mutating func resize(rows newRows: Int, columns newColumns: Int) {
    guard newRows > 0, newColumns > 0 else { return }
    // A view remounting on a tab switch asks for the size the grid already
    // has. Re-flowing then would close the gaps above the cursor and move it,
    // out of step with the program drawing there.
    guard newRows != rows || newColumns != columns else { return }
    guard reflowsOnResize else {
      resizeCropping(rows: newRows, columns: newColumns)
      return
    }
    let oldRows = self.rows
    let oldColumns = self.columns
    let oldCells = cells
    let oldRowWrapped = rowWrapped
    let oldScrollback = scrollback
    let oldCursor = cursor
    // Logical lines that left the scrollback's head (trimmed/cleared). Row 0
    // always starts a line in the re-flow below (step 2), so it is counted
    // as a start on both sides — a partial head line keeps its ordinal.
    let droppedLines = scrolledLineCount - Self.lineStarts(in: scrollbackWrapped[...])

    // 1. Gather the old buffer as ONE ordered sequence of physical rows
    //    (scrollback first, then the grid), each with its wrapped flag.
    var rowsSeq: [[TerminalCell]] = []
    rowsSeq.reserveCapacity(oldScrollback.count + oldRows)
    rowsSeq.append(contentsOf: oldScrollback)
    for r in 0..<oldRows {
      rowsSeq.append(Array(oldCells[(r * oldColumns)..<((r + 1) * oldColumns)]))
    }
    var wrappedSeq: [Bool] = []
    wrappedSeq.reserveCapacity(oldScrollback.count + oldRows)
    wrappedSeq.append(contentsOf: scrollbackWrapped)
    wrappedSeq.append(contentsOf: oldRowWrapped)

    // 2. Split into logical lines (each a contiguous cell array). The first
    //    row always starts a line; a row whose wrapped flag is set continues
    //    the line above it.
    var lines: [[TerminalCell]] = []
    var lineStarts: [Int] = []   // index into rowsSeq where each logical line begins
    var current: [TerminalCell] = []
    var currentStart = -1
    for i in 0..<rowsSeq.count {
      let row = rowsSeq[i]
      if currentStart == -1 {
        currentStart = i
        current = row
      } else if i < wrappedSeq.count && wrappedSeq[i] {
        current.append(contentsOf: row)
      } else {
        lines.append(Self.trimmed(current[...]))
        lineStarts.append(currentStart)
        currentStart = i
        current = row
      }
    }
    if currentStart != -1 {
      lines.append(Self.trimmed(current[...]))
      lineStarts.append(currentStart)
    }

    // 3. Locate the cursor's logical line and its column offset within it.
    //    Absolute cell index of the cursor = cells before its physical row +
    //    the column; the line's absolute start is subtracted to get the
    //    offset inside the logical line.
    var prefix: [Int] = [0]
    prefix.reserveCapacity(rowsSeq.count + 1)
    var acc = 0
    for row in rowsSeq { acc += row.count; prefix.append(acc) }
    // The saved cursor (DECSC, or the main screen's cursor saved by 1049
    // while a full-screen program runs) moves with its line too: left at its
    // old row, a smaller screen restored it below the last row.
    func locate(_ position: TerminalCursor) -> (line: Int, offset: Int) {
      let physical = oldScrollback.count + min(max(position.row, 0), oldRows - 1)
      let absCell = prefix[physical] + min(max(position.column, 0), oldColumns - 1)
      var line = 0
      for (idx, start) in lineStarts.enumerated() where start <= physical {
        line = idx
      }
      return (line, absCell - prefix[lineStarts[line]])
    }
    let (cursorLine, cursorOffsetInLine) = locate(oldCursor)
    let savedLocation = savedCursor.map(locate)

    // Drop grid filler: trailing EMPTY logical lines below the cursor's line
    // and the last content line are just unused screen space (the blank rows
    // a grid holds below the prompt), not real history — they must not
    // re-wrap into a phantom scrollback on a resize from the default grid.
    // Keep everything up to and including the last non-empty line and the
    // cursor's line (the cursor may be sitting on a blank prompt line).
    var lastNonEmpty = lines.count - 1
    while lastNonEmpty >= 0 && lines[lastNonEmpty].isEmpty { lastNonEmpty -= 1 }
    let contentWatermark = max(lastNonEmpty, cursorLine)
    if contentWatermark < lines.count - 1 {
      lines = Array(lines[0...contentWatermark])
      lineStarts = Array(lineStarts[0...contentWatermark])
    }

    // 4. Re-wrap every logical line at the new width into physical rows,
    //    remembering where the cursor's line lands (global row index).
    var newRowsSeq: [[TerminalCell]] = []
    var newWrapped: [Bool] = []
    var cursorLineGlobalStart = -1
    var savedLineGlobalStart = -1
    for (li, line) in lines.enumerated() {
      if li == cursorLine { cursorLineGlobalStart = newRowsSeq.count }
      if li == savedLocation?.line { savedLineGlobalStart = newRowsSeq.count }
      let rw = Self.rewrap(line, width: newColumns)
      newRowsSeq.append(contentsOf: rw)
      // First row of a logical line is a hard start (false); the rest wrap.
      for j in 0..<rw.count { newWrapped.append(j > 0) }
    }

    // 5. Grid = the last newRows physical rows; scrollback = the rest.
    let gridCount = min(newRows, newRowsSeq.count)
    let gridStart = newRowsSeq.count - gridCount

    var newCells = Array(repeating: TerminalCell.space, count: newRows * newColumns)
    var newRowWrapped = Array(repeating: false, count: newRows)
    for j in 0..<gridCount {
      let srcRow = newRowsSeq[gridStart + j]
      for c in 0..<srcRow.count where c < newColumns {
        newCells[j * newColumns + c] = srcRow[c]
      }
      newRowWrapped[j] = newWrapped[gridStart + j]
    }

    var newScrollback = Array(newRowsSeq[0..<gridStart])
    var newScrollbackWrapped = Array(newWrapped[0..<gridStart])
    // Counted before the limit trim below: trimmed lines still happened.
    let newScrolledLineCount = droppedLines + Self.lineStarts(in: newScrollbackWrapped[...])
    for i in newScrollback.indices { newScrollback[i] = Self.trimmed(newScrollback[i][...]) }
    if newScrollback.count > Self.scrollbackLimit {
      let overflow = newScrollback.count - Self.scrollbackLimit
      newScrollback.removeFirst(overflow)
      newScrollbackWrapped.removeFirst(overflow)
    }

    // 6. Recompute the cursor's position relative to the grid.
    var newCursorRow: Int
    var newCursorCol: Int
    if cursorLineGlobalStart >= 0 {
      newCursorRow = cursorLineGlobalStart + cursorOffsetInLine / newColumns - gridStart
      newCursorCol = cursorOffsetInLine % newColumns
    } else {
      newCursorRow = gridCount - 1
      newCursorCol = 0
    }

    // 7. Commit.
    self.rows = newRows
    self.columns = newColumns
    self.cells = newCells
    self.rowWrapped = newRowWrapped
    self.scrollback = newScrollback
    self.scrollbackWrapped = newScrollbackWrapped
    self.scrolledLineCount = newScrolledLineCount
    self.scrollTop = 0
    self.scrollBottom = newRows - 1
    self.wrapPending = false
    self.cursor = TerminalCursor(
      row: min(max(0, newCursorRow), newRows - 1),
      column: min(max(0, newCursorCol), newColumns - 1)
    )
    if let savedLocation {
      // A saved line below the content was dropped as filler: the last row.
      let row = savedLineGlobalStart >= 0
        ? savedLineGlobalStart + savedLocation.offset / newColumns - gridStart
        : gridCount - 1
      let column = savedLineGlobalStart >= 0 ? savedLocation.offset % newColumns : 0
      savedCursor = TerminalCursor(
        row: min(max(0, row), newRows - 1),
        column: min(max(0, column), newColumns - 1)
      )
    }
    markAllDirty()
  }

  /// The alternate screen's resize: rows keep their place from the top and
  /// are cut or padded on the right and at the bottom. When the cursor would
  /// fall below the new last row, the top rows go instead so it stays on its
  /// line. Nothing enters a scrollback.
  private mutating func resizeCropping(rows newRows: Int, columns newColumns: Int) {
    let shift = max(0, cursor.row - (newRows - 1))
    var newCells = Array(repeating: TerminalCell.space, count: newRows * newColumns)
    var newRowWrapped = Array(repeating: false, count: newRows)
    let keptColumns = min(columns, newColumns)
    for row in 0..<newRows {
      let source = row + shift
      guard source < rows else { break }
      for column in 0..<keptColumns {
        newCells[row * newColumns + column] = cells[source * columns + column]
      }
      // A row cut at another width no longer wraps into the next one.
      newRowWrapped[row] = newColumns == columns && rowWrapped[source]
    }
    func moved(_ position: TerminalCursor) -> TerminalCursor {
      TerminalCursor(
        row: min(max(0, position.row - shift), newRows - 1),
        column: min(max(0, position.column), newColumns - 1)
      )
    }
    rows = newRows
    columns = newColumns
    cells = newCells
    rowWrapped = newRowWrapped
    scrollTop = 0
    scrollBottom = newRows - 1
    wrapPending = false
    cursor = moved(cursor)
    savedCursor = savedCursor.map(moved)
    markAllDirty()
  }

  /// Logical lines starting in a run of scrollback rows: row 0 plus every
  /// row that is not a soft-wrap continuation.
  private static func lineStarts(in wrapped: ArraySlice<Bool>) -> Int {
    guard !wrapped.isEmpty else { return 0 }
    return 1 + wrapped.dropFirst().lazy.filter { !$0 }.count
  }

  /// Re-wraps one logical line (a contiguous cell array with no wrap markers)
  /// into physical rows of `width` columns, reproducing the xenl autowrap
  /// rule used by `put`. Every row but the last is exactly `width` cells; the
  /// last row may be shorter. Because a new row is created only when the
  /// previous row reached the last column, every row after the first of a
  /// line is a soft-wrap continuation.
  private static func rewrap(_ line: [TerminalCell], width: Int) -> [[TerminalCell]] {
    guard width > 0 else { return [[]] }
    if line.isEmpty {
      return [[]]
    }
    if line.count <= width { return [line] }
    return stride(from: 0, to: line.count, by: width).map { Array(line[$0..<min($0 + width, line.count)]) }
  }

  /// Strips trailing blank cells that carry no background (the padding the
  /// grid stores to fill a full-width row). A logical line's real content ends
  /// at its last non-blank (or BCE) cell; the padding must not be re-wrapped
  /// or it becomes phantom continuation rows.
  ///
  /// Copied at its length: an array cut down with `removeLast` keeps the room of the whole row, many times what a short
  /// line needs, in every line of the scrollback.
  private static func trimmed(_ cells: ArraySlice<TerminalCell>) -> [TerminalCell] {
    var end = cells.endIndex
    while end > cells.startIndex, cells[end - 1].isBlank, cells[end - 1].background == .clear { end -= 1 }
    return Array(cells[cells.startIndex..<end])
  }
  
  mutating func reset() {
    cells = Array(repeating: TerminalCell.space, count: rows * columns)
    rowWrapped = Array(repeating: false, count: rows)
    cursor = .zero
    savedCursor = nil
    currentAttributes = TerminalCell.space
    showCursor = true
    scrollTop = 0
    scrollBottom = max(rows - 1, 0)
    wrapPending = false
    scrollback.removeAll()
    scrollbackWrapped.removeAll()
    recordsRegionScroll = false
    markAllDirty()
  }
  
  mutating func saveCursor() {
    savedCursor = cursor
  }
  
  /// The saved position is clamped to the grid: a cursor saved on a bigger
  /// screen must not land past its last row or column (htop's F10, S-002).
  mutating func restoreCursor() {
    if let savedCursor {
      wrapPending = false
      cursor = savedCursor
      clampCursor()
    }
  }

  /// Keeps the cursor on the grid. Every row-indexed write relies on it.
  private mutating func clampCursor() {
    cursor.row = clamp(cursor.row, min: 0, max: max(rows - 1, 0))
    cursor.column = clamp(cursor.column, min: 0, max: max(columns - 1, 0))
  }

  /// Moves the cursor down one row as a line feed does (xterm IND): at the
  /// scroll region's bottom the region scrolls; below the region the cursor
  /// moves down to the last row and stops, without scrolling.
  private mutating func moveDownOrScroll() {
    if cursor.row == scrollBottom {
      scrollUp()
    } else if cursor.row < rows - 1 {
      cursor.row += 1
    }
  }

  /// Sets the scroll region (DECSTBM, rows from 0). A region that isn't at
  /// least two rows, or that starts below the screen, is ignored as xterm
  /// ignores it; a bottom past the screen ends at the last row.
  mutating func setScrollRegion(top: Int, bottom: Int?) {
    let last = rows - 1
    let top = max(top, 0)
    let bottom = min(bottom ?? last, last)
    guard top < bottom else { return }
    scrollTop = top
    scrollBottom = bottom
    setCursor(row: 0, column: 0)
  }
  
  mutating func setCursor(row: Int? = nil, column: Int? = nil) {
    wrapPending = false
    if let row {
      cursor.row = clamp(row, min: 0, max: rows - 1)
    }
    if let column {
      cursor.column = clamp(column, min: 0, max: columns - 1)
    }
  }
  
  mutating func moveCursor(rowDelta: Int, columnDelta: Int) {
    setCursor(row: cursor.row + rowDelta, column: cursor.column + columnDelta)
  }
  
  mutating func put(_ character: Character) {
    guard rows > 0, columns > 0 else { return }
    // A cursor off the grid (a stale saved position, a region from another
    // size) would index past `rowWrapped` and `cells` below.
    if cursor.row < 0 || cursor.row >= rows || cursor.column < 0 { clampCursor() }
    var byWrap = false
    if wrapPending {
      // The wrap deferred by the previous last-column write happens now.
      wrapPending = false
      cursor.column = 0
      moveDownOrScroll()
      byWrap = true
    }
    if cursor.column >= columns {
      cursor.column = 0
      moveDownOrScroll()
      byWrap = false
    }

    // The row we're about to write on is a soft-wrap continuation when the
    // cursor arrived here through a deferred wrap; otherwise a write at the
    // first column (after a newline / CR / explicit move) starts a fresh
    // logical line. Writing mid-row (col > 0) leaves the row's structure
    // flag untouched — a wrapped line being partially overwritten is still a
    // wrapped line.
    if byWrap {
      rowWrapped[cursor.row] = true
    } else if cursor.column == 0 {
      rowWrapped[cursor.row] = false
    }

    let index = cursor.row * columns + cursor.column
    guard index >= 0, index < cells.count else { return }
    var cell = currentAttributes
    cell.character = character
    cells[index] = cell
    markDirty(cursor.row)
    if cursor.column < columns - 1 {
      cursor.column += 1
    } else {
      // Reached the last column: enter the wrap-pending state instead of
      // wrapping eagerly. A CR at this point cancels the wrap (this is what
      // makes zsh's PROMPT_SP padding overwrite its % marker instead of
      // leaving it stranded on its own line).
      wrapPending = true
    }
  }
  
  mutating func backspace() {
    wrapPending = false
    cursor.column = max(0, cursor.column - 1)
  }
  
  mutating func tab() {
    wrapPending = false
    let next = ((cursor.column / 8) + 1) * 8
    cursor.column = min(columns - 1, next)
  }
  
  mutating func carriageReturn() {
    wrapPending = false
    cursor.column = 0
  }
  
  mutating func lineFeed() {
    // A line feed keeps the column but cancels a pending wrap, as xterm's
    // index does (CursorDown resets it) and xterm.js's: after a last-column
    // write and a bare LF, the next character lands in the last column of
    // the row below instead of wrapping to the row after it.
    wrapPending = false
    moveDownOrScroll()
  }
  
  mutating func reverseIndex() {
    wrapPending = false
    if cursor.row == scrollTop {
      scrollDown()
    } else if cursor.row > 0 {
      // Above the region the cursor moves up to the first row (xterm RI).
      cursor.row -= 1
    }
  }
  
  mutating func clearScreen() {
    for index in 0..<cells.count {
      cells[index] = erasedCell()
    }
    rowWrapped = Array(repeating: false, count: rows)
    cursor = .zero
    markAllDirty()
  }

  /// Cmd+K "clean stdout": erase the scrollback and every row except the
  /// cursor's, keeping the prompt line and the cursor position untouched.
  /// The shell's line editor model of the screen stays valid (only rows it
  /// never redraws are blanked), so no escape sequence needs to go to the
  /// shell.
  mutating func clearStdout() {
    scrollback.removeAll()
    scrollbackWrapped.removeAll()
    let keepRow = cursor.row
    for row in 0..<rows where row != keepRow {
      eraseRow(row)
    }
  }  
  mutating func eraseDisplay(mode: Int) {
    switch mode {
    case 0:
      eraseLineFromCursor()
      if cursor.row + 1 < rows {
        for row in (cursor.row + 1)..<rows {
          eraseRow(row)
        }
      }
    case 1:
      if cursor.row > 0 {
        for row in 0..<cursor.row {
          eraseRow(row)
        }
      }
      eraseLineToCursor()
    case 2:
      clearScreen()
    case 3:
      // CSI 3 J: erase the scrollback (xterm). The visible screen is
      // untouched.
      scrollback.removeAll()
      scrollbackWrapped.removeAll()
    default:
      break
    }
  }
  
  mutating func eraseLine(mode: Int) {
    switch mode {
    case 0:
      eraseLineFromCursor()
    case 1:
      eraseLineToCursor()
    case 2:
      eraseRow(cursor.row)
    default:
      break
    }
  }
  
  mutating func applySGR(_ params: [Int]) {
    let codes = params.isEmpty ? [0] : params
    var index = 0
    while index < codes.count {
      let code = codes[index]
      switch code {
      case 0:
        currentAttributes = TerminalCell.space
      case 1:
        currentAttributes.bold = true
      case 2:
        currentAttributes.dim = true
      case 3:
        currentAttributes.italic = true
      case 4:
        currentAttributes.underline = true
      case 7:
        currentAttributes.inverse = true
      case 22:
        currentAttributes.bold = false
        currentAttributes.dim = false
      case 23:
        currentAttributes.italic = false
      case 24:
        currentAttributes.underline = false
      case 27:
        currentAttributes.inverse = false
      case 30...37:
        currentAttributes.foreground = .ansi(UInt8(code - 30))
      case 39:
        currentAttributes.foreground = .default
      case 40...47:
        currentAttributes.background = .ansi(UInt8(code - 40))
      case 49:
        currentAttributes.background = .clear
      case 90...97:
        currentAttributes.foreground = .ansi(UInt8(code - 90 + 8))
      case 100...107:
        currentAttributes.background = .ansi(UInt8(code - 100 + 8))
      case 38, 48:
        let isForeground = code == 38
        if index + 1 < codes.count {
          switch codes[index + 1] {
          case 5 where index + 2 < codes.count:
            let color = UInt8(exactly: codes[index + 2]).map(TerminalColor.ansi) ?? .default
            if isForeground {
              currentAttributes.foreground = color
            } else {
              currentAttributes.background = color
            }
            index += 2
          case 2 where index + 4 < codes.count:
            let red = CGFloat(codes[index + 2]) / 255
            let green = CGFloat(codes[index + 3]) / 255
            let blue = CGFloat(codes[index + 4]) / 255
            if isForeground {
              currentAttributes.foreground = .rgb(red: red, green: green, blue: blue)
            } else {
              currentAttributes.background = .rgb(red: red, green: green, blue: blue)
            }
            index += 4
          default:
            break
          }
        }
      default:
        break
      }
      index += 1
    }
  }
  
  mutating func eraseLineFromCursor() {
    guard cursor.row >= 0, cursor.row < rows else { return }
    let start = cursor.row * columns + cursor.column
    let end = cursor.row * columns + columns
    guard start < end else { return }
    for index in start..<end {
      cells[index] = erasedCell()
    }
  }
  
  mutating func eraseLineToCursor() {
    guard cursor.row >= 0, cursor.row < rows else { return }
    let start = cursor.row * columns
    let end = cursor.row * columns + min(cursor.column, columns - 1) + 1
    guard start < end else { return }
    for index in start..<end {
      cells[index] = erasedCell()
    }
  }
  
  mutating func scrollUp() {
    guard rows > 0, columns > 0, scrollTop < scrollBottom else { return }
    // Only full-screen scrolls enter the scrollback, plus top-aligned
    // region scrolls when the grid wants them (tmux's pane history on the
    // alt screen).
    let recordsHistory = recordsScrollback && scrollTop == 0 && (scrollBottom == rows - 1 || recordsRegionScroll)
    if recordsHistory {
      pushScrollbackRow()
    }
    // Drop the top row and insert a blank one at the bottom: Array moves
    // the rows in between with a memmove instead of a per-cell
    // copy + retain/release (this runs on every line feed of bulk output).
    // The wrapped flag travels with the row's content.
    cells.removeSubrange((scrollTop * columns)..<((scrollTop + 1) * columns))
    cells.insert(contentsOf: repeatElement(erasedCell(), count: columns), at: scrollBottom * columns)
    rowWrapped.remove(at: scrollTop)
    rowWrapped.insert(false, at: scrollBottom)
    if scrollTop > 0 {
      for row in scrollTop...scrollBottom {
        markDirty(row)
      }
    } else {
      // Full-screen scroll: every row shifted up one, all dirty.
      markAllDirty()
    }
  }
  
  mutating func scrollUp(count: Int) {
    guard count > 0 else { return }
    for _ in 0..<count {
      scrollUp()
    }
  }
  
  mutating func scrollDown(count: Int) {
    guard count > 0 else { return }
    for _ in 0..<count {
      scrollDown()
    }
  }
  
  mutating func scrollDown() {
    guard rows > 0, columns > 0, scrollTop < scrollBottom else { return }
    // Mirror of scrollUp: bulk-move the rows instead of copying per cell.
    cells.removeSubrange((scrollBottom * columns)..<((scrollBottom + 1) * columns))
    cells.insert(contentsOf: repeatElement(erasedCell(), count: columns), at: scrollTop * columns)
    rowWrapped.remove(at: scrollBottom)
    rowWrapped.insert(false, at: scrollTop)
    for row in scrollTop...scrollBottom {
      markDirty(row)
    }
  }
  
  // MARK: Character / line editing (ECH, DCH, ICH, IL, DL)
  
  mutating func eraseChars(_ count: Int) {
    guard count > 0, cursor.column < columns else { return }
    let n = min(count, columns - cursor.column)
    let start = cursor.row * columns + cursor.column
    for index in start..<(start + n) {
      cells[index] = erasedCell()
    }
    markDirty(cursor.row)
  }
  
  mutating func deleteChars(_ count: Int) {
    guard count > 0, cursor.column < columns else { return }
    let n = min(count, columns - cursor.column)
    let rowStart = cursor.row * columns
    for column in cursor.column..<(columns - n) {
      cells[rowStart + column] = cells[rowStart + column + n]
    }
    for column in (columns - n)..<columns {
      cells[rowStart + column] = erasedCell()
    }
    markDirty(cursor.row)
  }
  
  mutating func insertChars(_ count: Int) {
    guard count > 0, cursor.column < columns else { return }
    let n = min(count, columns - cursor.column)
    let rowStart = cursor.row * columns
    for column in stride(from: columns - 1, through: cursor.column + n, by: -1) {
      cells[rowStart + column] = cells[rowStart + column - n]
    }
    for column in cursor.column..<(cursor.column + n) {
      cells[rowStart + column] = erasedCell()
    }
    markDirty(cursor.row)
  }
  
  mutating func insertLines(_ count: Int) {
    guard count > 0, cursor.row >= scrollTop, cursor.row <= scrollBottom else { return }
    let n = min(count, scrollBottom - cursor.row + 1)
    for row in stride(from: scrollBottom, through: cursor.row + n, by: -1) {
      for column in 0..<columns {
        cells[row * columns + column] = cells[(row - n) * columns + column]
      }
      rowWrapped[row] = rowWrapped[row - n]
    }
    for row in cursor.row..<(cursor.row + n) {
      eraseRow(row)
    }
    for row in cursor.row...scrollBottom {
      markDirty(row)
    }
  }
  
  mutating func deleteLines(_ count: Int) {
    guard count > 0, cursor.row >= scrollTop, cursor.row <= scrollBottom else { return }
    let n = min(count, scrollBottom - cursor.row + 1)
    // Deleting lines at the top of the full screen is a scroll: the lines
    // that leave the screen enter the scrollback like a line feed would.
    if recordsScrollback, cursor.row == 0, scrollTop == 0, scrollBottom == rows - 1 {
      scrollUp(count: n)
      return
    }
    for row in cursor.row...(scrollBottom - n) {
      for column in 0..<columns {
        cells[row * columns + column] = cells[(row + n) * columns + column]
      }
      rowWrapped[row] = rowWrapped[row + n]
    }
    for row in (scrollBottom - n + 1)...scrollBottom {
      eraseRow(row)
    }
    for row in cursor.row...scrollBottom {
      markDirty(row)
    }
  }
  
  mutating func eraseRow(_ row: Int) {
    guard row >= 0, row < rows else { return }
    let start = row * columns
    let end = start + columns
    for index in start..<end {
      cells[index] = erasedCell()
    }
    // A blanked row is not a continuation of the row above.
    rowWrapped[row] = false
    markDirty(row)
  }
  
  /// A blank cell carrying the current SGR attributes (background color
  /// preservation, aka "bce"). Erasures use this so colored editors keep
  /// their background fills across EL/ED/DL/IL operations.
  private func erasedCell() -> TerminalCell {
    var cell = currentAttributes
    cell.character = " "
    return cell
  }

  // MARK: Dirty-line tracking

  fileprivate mutating func markDirty(_ row: Int) {
    guard row >= 0, row < rows else { return }
    dirtyLines.insert(row)
  }

  fileprivate mutating func markAllDirty() {
    guard rows > 0 else { return }
    dirtyLines.formUnion(0..<rows)
  }

  /// Consumed by `TerminalOutputParser.snapshot(clearDirty:)`.
  fileprivate mutating func clearDirtyLines() {
    dirtyLines.removeAll()
  }

  /// Pushes the current top row into the scrollback, trimming trailing
  /// blanks that carry no background (BCE rows keep their colored blanks
  /// so fills don't leave gaps when redrawn).
  private mutating func pushScrollbackRow() {
    scrollback.append(Self.trimmed(cells[0..<columns]))
    // The row keeps its wrapped flag with it as it moves off-screen.
    scrollbackWrapped.append(rowWrapped[0])
    if !rowWrapped[0] { scrolledLineCount += 1 }
    if scrollback.count > Self.scrollbackLimit + Self.scrollbackSlack {
      let overflow = scrollback.count - Self.scrollbackLimit
      scrollback.removeFirst(overflow)
      scrollbackWrapped.removeFirst(overflow)
    }
  }
  
  private func clamp(_ value: Int, min: Int, max: Int) -> Int {
    Swift.max(min, Swift.min(max, value))
  }
}

