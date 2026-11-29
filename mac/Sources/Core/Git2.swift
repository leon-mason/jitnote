import CGit2
import Foundation

/// A libgit2 failure with libgit2's own message.
struct GitError: Error, CustomStringConvertible {
    let code: Int32
    let message: String

    var description: String { message }
}

/// Small helpers over the libgit2 C API. Only `NotebookGit` uses these.
enum Git2 {
    private static let setUp: Void = {
        git_libgit2_init()
        _ = gn_isolate_config()
        _ = gn_set_timeouts(60_000)
        _ = gn_use_system_certificates()
    }()

    /// Call once before any other libgit2 function.
    static func initialize() { _ = setUp }

    @discardableResult
    static func check(_ code: Int32) throws -> Int32 {
        guard code < 0 else { return code }
        let message = git_error_last().flatMap { $0.pointee.message.map { String(cString: $0) } } ?? "libgit2 error \(code)"
        throw GitError(code: code, message: message)
    }

    static func oid(_ string: String) throws -> git_oid {
        var oid = git_oid()
        try check(git_oid_fromstr(&oid, string))
        return oid
    }

    static func string(_ oid: git_oid) -> String {
        var copy = oid
        return String(cString: git_oid_tostr_s(&copy))
    }

    /// Runs [body] with a `git_strarray` holding [strings].
    static func withStrArray<T>(_ strings: [String], _ body: (inout git_strarray) throws -> T) rethrows -> T {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        return try pointers.withUnsafeMutableBufferPointer { buffer in
            var array = git_strarray(strings: buffer.baseAddress, count: buffer.count)
            return try body(&array)
        }
    }
}

/// Credentials and progress for one network operation, handed to libgit2 callbacks as their payload.
///
/// An HTTPS remote gets the account's token, offered once. An SSH remote gets what this Mac already has,
/// in the order the 2026-11-29 spike found to work: the running ssh-agent first, then the usual private
/// keys in `~/.ssh`, each exactly once. The callback must always stop by itself — the library asks again
/// and again for a key that needs a passphrase, or when there is no key at all.
final class TransferContext {
    /// The names libgit2's own default would try, in the same order. `~/.ssh/config` is not read by this
    /// library, so a key under another name or behind a `Host` alias is never found.
    static let sshKeyNames = ["id_ed25519", "id_ecdsa", "id_rsa", "id_dsa"]
    /// One agent try plus every key, and then some: a login that got this far will not work.
    static let maxAttempts = 8

    let credentials: Credentials?
    let sshDirectory: URL
    let onProgress: ((Int, Int) -> Void)?
    var authAttempts = 0
    private var offeredAgent = false
    private var nextKey = 0
    var pushRejections: [String] = []

    init(credentials: Credentials?, sshDirectory: URL = TransferContext.defaultSSHDirectory,
         onProgress: ((Int, Int) -> Void)? = nil) {
        self.credentials = credentials
        self.sshDirectory = sshDirectory
        self.onProgress = onProgress
    }

    static var defaultSSHDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")

    /// Whether a remote is reached over SSH: `ssh://…`, or the `user@host:path` form (which has no scheme).
    static func isSSH(_ url: String) -> Bool {
        if url.hasPrefix("ssh://") { return true }
        guard !url.contains("://") else { return false }
        let head = url.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        return head.contains("@") && !head.contains("/")
    }

    func install(_ callbacks: inout git_remote_callbacks) {
        callbacks.payload = Unmanaged.passUnretained(self).toOpaque()
        callbacks.credentials = { out, url, username, allowed, payload in
            guard let payload else { return GIT_PASSTHROUGH.rawValue }
            let context = Unmanaged<TransferContext>.fromOpaque(payload).takeUnretainedValue()
            let user = username.map { String(cString: $0) } ?? "git"
            if let url, TransferContext.isSSH(String(cString: url)), allowed & GIT_CREDENTIAL_SSH_KEY.rawValue != 0 {
                return context.sshCredential(out, user: user)
            }
            // Offer the token once; asking again would just repeat a rejected login.
            guard let credentials = context.credentials, context.authAttempts == 0,
                  allowed & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0
            else { return GIT_EAUTH.rawValue }
            context.authAttempts += 1
            return git_credential_userpass_plaintext_new(out, credentials.username, credentials.password)
        }
        callbacks.transfer_progress = { stats, payload in
            guard let stats, let payload else { return 0 }
            let context = Unmanaged<TransferContext>.fromOpaque(payload).takeUnretainedValue()
            context.onProgress?(Int(stats.pointee.received_objects), Int(stats.pointee.total_objects))
            return 0
        }
        callbacks.push_update_reference = { _, status, payload in
            guard let status, let payload else { return 0 }
            let context = Unmanaged<TransferContext>.fromOpaque(payload).takeUnretainedValue()
            context.pushRejections.append(String(cString: status))
            return 0
        }
    }

    /// The next thing this Mac has to try for an SSH login: the agent once, then each private key once.
    /// Returns `GIT_EAUTH` once everything has been offered, which is what ends the retry loop.
    private func sshCredential(_ out: UnsafeMutablePointer<UnsafeMutablePointer<git_credential>?>?, user: String) -> Int32 {
        authAttempts += 1
        guard authAttempts <= Self.maxAttempts else { return GIT_EAUTH.rawValue }
        if !offeredAgent {
            offeredAgent = true
            // Succeeds even with an empty agent, so a refusal here is the only reason to fall through.
            if git_credential_ssh_key_from_agent(out, user) == 0 { return 0 }
        }
        while nextKey < Self.sshKeyNames.count {
            let name = Self.sshKeyNames[nextKey]
            nextKey += 1
            let privateKey = sshDirectory.appendingPathComponent(name).path
            guard FileManager.default.fileExists(atPath: privateKey) else { continue }
            let publicKey = sshDirectory.appendingPathComponent(name + ".pub").path
            let hasPublic = FileManager.default.fileExists(atPath: publicKey)
            if git_credential_ssh_key_new(out, user, hasPublic ? publicKey : nil, privateKey, nil) == 0 { return 0 }
        }
        return GIT_EAUTH.rawValue
    }
}
