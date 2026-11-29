import Foundation

/// The Git this Mac already has, asked for the credential it stored for a remote.
///
/// A folder the user already works in keeps its own HTTPS remote, and the app has no token for it. The
/// library cannot read the keychain's internet passwords, so the credential is obtained the way the
/// user's own tools obtain it: by running `git credential fill` and handing the answer to the library
/// (spike, 2026-11-29). Nothing is stored or written.
enum SystemGit {
    /// What asking the system Git produced.
    enum Answer {
        case credentials(Credentials)
        /// This Mac has no Git to ask (no command line developer tools).
        case noGit
        /// Git is there and has nothing stored for this remote, or did not answer in time.
        case none
    }

    /// How long asking may take. Answering may need a person to allow a keychain prompt, so the sync
    /// waits a little; with nobody there, the ask ends rather than hanging the notebook.
    static var timeout: TimeInterval = 20

    static func credentials(for url: String, environment: [String: String] = [:]) -> Answer {
        guard let query = query(for: url) else { return .none }
        guard let git = executable() else { return .noGit }
        let process = Process()
        process.executableURL = git
        process.arguments = ["credential", "fill"]
        var env = ProcessInfo.processInfo.environment
        // With no terminal to prompt in, a prompt would only hang.
        env["GIT_TERMINAL_PROMPT"] = "0"
        for (key, value) in environment { env[key] = value }
        process.environment = env
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        // Git's own complaints are not the user's business; the sync says what happened.
        process.standardError = Pipe()
        do { try process.run() } catch { return .none }
        input.fileHandleForWriting.write(Data(query.utf8))
        try? input.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            return .none
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard let credentials = parse(String(decoding: data, as: UTF8.self)) else { return .none }
        return .credentials(credentials)
    }

    /// What `git credential fill` is asked: where the remote is, so Git can match what it stored.
    static func query(for url: String) -> String? {
        guard let components = URLComponents(string: url), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else { return nil }
        var lines = ["protocol=https", "host=\(components.port.map { "\(host):\($0)" } ?? host)"]
        if let user = components.user, !user.isEmpty { lines.append("username=\(user)") }
        let path = components.path.hasPrefix("/") ? String(components.path.dropFirst()) : components.path
        if !path.isEmpty { lines.append("path=\(path)") }
        return lines.joined(separator: "\n") + "\n\n"
    }

    /// Git answers with `key=value` lines, among them `username` and `password`. Both are needed.
    static func parse(_ output: String) -> Credentials? {
        var username: String?, password: String?
        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("username=") { username = String(line.dropFirst("username=".count)) }
            if line.hasPrefix("password=") { password = String(line.dropFirst("password=".count)) }
        }
        guard let username, !username.isEmpty, let password, !password.isEmpty else { return nil }
        return Credentials(username: username, password: password)
    }

    /// `/usr/bin/git` without the command line developer tools is a stub that opens an installer dialog,
    /// which a sync must never do; the tools are checked for first, and Homebrew's Git used when there
    /// is one.
    static func executable() -> URL? {
        for path in ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        where FileManager.default.isExecutableFile(atPath: path) {
            if path == "/usr/bin/git", !developerToolsInstalled() { continue }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func developerToolsInstalled() -> Bool {
        let tools = Process()
        tools.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        tools.arguments = ["-p"]
        tools.standardOutput = Pipe()
        tools.standardError = Pipe()
        guard (try? tools.run()) != nil else { return false }
        tools.waitUntilExit()
        return tools.terminationStatus == 0
    }
}
