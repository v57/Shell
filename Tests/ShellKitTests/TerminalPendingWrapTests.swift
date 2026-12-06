import Foundation
import Testing
@testable import ShellKit

/// The grid's autowrap follows xterm's DECAWM with a pending wrap (terminfo `xenl`): a character written in the last
/// column leaves the cursor there, and the wrap happens only when the next printable character arrives. CR, BS, LF,
/// tab and cursor moves cancel it. zsh's PROMPT_SP relies on exactly this to erase its "%" marker after output that
/// ended in a newline.
struct TerminalPendingWrapTests {
  private func parser(columns: Int, rows: Int = 6) -> TerminalOutputParser {
    let p = TerminalOutputParser(sendResponse: { _ in })
    p.resize(columns: columns, rows: rows)
    return p
  }

  /// The bytes zsh's `preprompt` prints for PROMPT_SP on a terminal `columns` wide: the standout marker, `columns - 1`
  /// spaces (a full row with xenl), CR, a space over the marker, CR; then the prompt.
  private func promptSP(columns: Int, prompt: String = "v57@mac ~ % ") -> Data {
    var text = "\u{1b}[1m\u{1b}[7m%\u{1b}[27m\u{1b}[1m\u{1b}[0m"
    text += String(repeating: " ", count: columns - 1)
    text += "\r \r\r\u{1b}[0m\u{1b}[27m\u{1b}[24m\u{1b}[J"
    text += prompt + "\u{1b}[K"
    return Data(text.utf8)
  }

  /// The screen's lines, scrollback first, without the blank rows below the last text.
  private func lines(_ p: TerminalOutputParser) -> [String] {
    let s = p.snapshot()
    var lines = (0..<s.totalLines).map { s.lineText(line: $0) }
    while lines.last?.isEmpty == true { lines.removeLast() }
    return lines
  }

  @Test func aFullRowThenCRLFMakesNoBlankLine() {
    let p = parser(columns: 8)
    p.consume(Data("ABCDEFGH\r\nxy".utf8))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "ABCDEFGH")
    #expect(s.lineText(line: 1) == "xy")
    #expect(s.cursor.row == 1)
    #expect(s.cursor.column == 2)
    #expect(!s.gridWrapped[1])
  }

  @Test func theWrapWaitsForTheNextCharacter() {
    let p = parser(columns: 8)
    p.consume(Data("ABCDEFGH".utf8))
    var s = p.snapshot()
    #expect(s.cursor.row == 0)
    #expect(s.cursor.column == 7)

    p.consume(Data("I".utf8))
    s = p.snapshot()
    #expect(s.lineText(line: 1) == "I")
    #expect(s.gridWrapped[1])
  }

  @Test func carriageReturnCancelsThePendingWrap() {
    let p = parser(columns: 8)
    p.consume(Data("ABCDEFGH\rx".utf8))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "xBCDEFGH")
    #expect(s.cursor.row == 0)
  }

  @Test func backspaceCancelsThePendingWrap() {
    let p = parser(columns: 8)
    p.consume(Data("ABCDEFGH\u{08}x".utf8))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "ABCDEFxH")
    #expect(s.cursor.row == 0)
  }

  @Test func aCursorMoveCancelsThePendingWrap() {
    let p = parser(columns: 8)
    p.consume(Data("ABCDEFGH\u{1b}[1;3Hx".utf8))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "ABxDEFGH")
    #expect(s.cursor.row == 0)
  }

  /// xterm (and xterm.js): a bare LF keeps the column but drops the pending wrap, so the next character lands in the
  /// last column of the next row.
  @Test func lineFeedCancelsThePendingWrap() {
    let p = parser(columns: 8)
    p.consume(Data("ABCDEFGH\nx".utf8))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "ABCDEFGH")
    #expect(s.lineText(line: 1) == "       x")
    #expect(s.cursor.row == 1)
    #expect(!s.gridWrapped[1])
  }

  /// zsh's PROMPT_SP after output that ended in a newline: the marker and its padding fill the row exactly, the CR
  /// comes back to the same row and the space erases the marker.
  @Test func promptSPAfterANewlineLeavesNoMarker() {
    let p = parser(columns: 48)
    p.consume(Data("Last login: Sun Dec  6 13:11:37 2026 from fe80::\r\n".utf8))
    p.consume(promptSP(columns: 48))
    #expect(lines(p) == ["Last login: Sun Dec  6 13:11:37 2026 from fe80::", "v57@mac ~ %"])
    #expect(p.snapshot().cursor.row == 1)
  }

  /// Bytes captured from `zsh -f -i` on a 48-column pty (PS1 `p% `) running `printf '%048d\n' 0`: a row of exactly
  /// 48 characters, CR LF, then PROMPT_SP. No blank row and no "%" between the output and the prompt.
  @Test func capturedZshFullRowThenPromptSP() {
    let p = parser(columns: 48)
    let marker = "\u{1b}[1m\u{1b}[7m%\u{1b}[27m\u{1b}[1m\u{1b}[0m" + String(repeating: " ", count: 47)
      + "\r \r\r\u{1b}[0m\u{1b}[27m\u{1b}[24m\u{1b}[J"
    var text = marker + "p% \u{1b}[K\u{1b}[?2004hp\u{08}printf '%048d\\n' 0\u{1b}[?2004l\r\r\n"
    text += String(repeating: "0", count: 48) + "\r\n"
    text += marker + "p% \u{1b}[K\u{1b}[?2004h"
    p.consume(Data(text.utf8))
    #expect(lines(p) == ["p% printf '%048d\\n' 0", String(repeating: "0", count: 48), "p%"])
    #expect(p.snapshot().cursor.row == 2)
  }

  /// The App Review screen: a login line longer than the row wraps, ends in a newline, and the prompt follows on the
  /// next row with no "%" line between them.
  @Test func promptSPAfterAWrappedLineLeavesNoMarker() {
    let p = parser(columns: 48)
    p.consume(Data("Last login: Sun Dec  6 13:11:37 2026 from fe80::4c6d:a4ff:fefe:86e3%anri0\r\n".utf8))
    p.consume(promptSP(columns: 48))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "Last login: Sun Dec  6 13:11:37 2026 from fe80::")
    #expect(s.lineText(line: 1) == "4c6d:a4ff:fefe:86e3%anri0")
    #expect(s.lineText(line: 2) == "v57@mac ~ %")
    #expect(s.cursor.row == 2)
  }

  /// PROMPT_SP after output with no newline: the padding wraps, the marker stays after the output and the prompt
  /// starts on a fresh row — the marker is meant to show here.
  @Test func promptSPAfterAPartialLineKeepsItsMarker() {
    let p = parser(columns: 48)
    p.consume(Data("no newline".utf8))
    p.consume(promptSP(columns: 48))
    let s = p.snapshot()
    #expect(s.lineText(line: 0) == "no newline%")
    #expect(s.lineText(line: 1) == "v57@mac ~ %")
  }

  /// What the App Review screen showed: the shell drew PROMPT_SP for an 80-column pty (the size an SSH pty used to be
  /// requested at) into a 48-column grid, which strands the marker on its own row. Pinned so the pty-size invariant
  /// (`TerminalPromptMarkerTests`' SSH tests) stays the thing that prevents it.
  @Test func promptSPForAWiderPtyStrandsTheMarker() {
    let p = parser(columns: 48)
    p.consume(Data("Last login\r\n".utf8))
    p.consume(promptSP(columns: 80))
    let s = p.snapshot()
    #expect(s.lineText(line: 1) == "%")
    #expect(s.lineText(line: 2) == "v57@mac ~ %")
  }
}
