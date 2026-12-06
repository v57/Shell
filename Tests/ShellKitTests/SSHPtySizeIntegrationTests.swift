import CryptoKit
import Foundation
import Testing
@testable import ShellKit

/// An SSH shell's pty is requested at the terminal's size, including a resize made while the login was still running,
/// so the shell's first prompt is drawn for the grid it lands on: zsh's PROMPT_SP leaves no "%" row on a 48-column
/// grid (an iPhone's) and `stty size` reports the grid. Needs an sshd whose login shell is zsh and that reads its
/// authorized keys from a file this test may write (a throwaway Secure Enclave key): `SHELL_SSH_CHANNEL_TEST_PORT`,
/// `SHELL_SSH_CHANNEL_TEST_KEYS` and optionally `SHELL_SSH_CHANNEL_TEST_USER`, as `SSHChannelStreamIntegrationTests`;
/// skipped otherwise. Host keys go to a scratch defaults suite, never the vault.
@MainActor
struct SSHPtySizeIntegrationTests {
  static let environment = ProcessInfo.processInfo.environment
  static let configured =
    environment["SHELL_SSH_CHANNEL_TEST_PORT"] != nil && environment["SHELL_SSH_CHANNEL_TEST_KEYS"] != nil
    && SecureEnclave.isAvailable

  @Test(.enabled(if: configured, "needs SHELL_SSH_CHANNEL_TEST_PORT and SHELL_SSH_CHANNEL_TEST_KEYS"))
  func theShellStartsAtTheGridsSize() async throws {
    let key = try SecureEnclave.P256.Signing.PrivateKey()
    let line = SSHKeychain.publicKeyOpenSSHLine(for: key, comment: "Shell pty test") + "\n"
    try line.write(toFile: Self.environment["SHELL_SSH_CHANNEL_TEST_KEYS"]!, atomically: true, encoding: .utf8)
    let config = SSHConfig(
      host: "127.0.0.1", user: Self.environment["SHELL_SSH_CHANNEL_TEST_USER"] ?? NSUserName(),
      port: Int(Self.environment["SHELL_SSH_CHANNEL_TEST_PORT"]!)!, authMethod: .keychainKey)
    let knownHosts = KnownHostsStore(defaults: UserDefaults(suiteName: "shell-test-\(UUID().uuidString)")!, store: nil)
    // Started at the default 80x24, then laid out at 48x20 while connecting, as a terminal on an iPhone is.
    let connection = Libssh2Connection(config: config, privateKey: key, knownHosts: knownHosts)
    let parser = TerminalOutputParser(sendResponse: { _ in })
    parser.resize(columns: 48, rows: 20)
    connection.onOutput = { parser.consume($0) }
    connection.onHostKeyChallenge = { $0.respond(true) }
    defer { connection.close() }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let once = PtyTestOnce()
      connection.onConnected = { if once.claim() { continuation.resume() } }
      connection.onTerminated = { message in
        if once.claim() { continuation.resume(throwing: Libssh2Connection.EngineError.remoteCommandFailed(message)) }
      }
      connection.start()
      connection.resize(columns: 48, rows: 20)
    }

    // The first prompt, then the size the shell sees.
    try await Task.sleep(for: .seconds(2))
    connection.write(Data("stty size\r".utf8))
    try await Task.sleep(for: .seconds(1))
    let s = parser.snapshot()
    let lines = (0..<s.totalLines).map { s.lineText(line: $0) }
    #expect(lines.contains("20 48"), "\(lines)")
    #expect(!lines.contains("%"), "\(lines)")
  }
}

private final class PtyTestOnce: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if done { return false }
    done = true
    return true
  }
}
