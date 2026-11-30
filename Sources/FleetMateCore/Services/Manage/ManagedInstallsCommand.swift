import Foundation

/// Commands that change Munki's managed preferences on another Mac.
public enum ManagedInstallsCommand {
    /// The command line that sets the client identifier. The value is one
    /// single-quoted word, so the remote shell expands nothing in it.
    public static func setClientIdentifier(_ manifest: String) -> String {
        "defaults write /Library/Preferences/ManagedInstalls ClientIdentifier " + Quoting.shellSingleQuoted(manifest)
    }
}

/// Commands that look for the site's local admin account on another Mac.
public enum LocalAdminCommand {
    /// Nil when `account` is empty: an empty pattern would match every line.
    public static func find(account: String) -> String? {
        guard !account.isEmpty else { return nil }
        let word = Quoting.shellSingleQuoted(account)
        return "ls /Users | grep \(word); dscl . -read /Users | grep \(word)"
    }

    public static func sshdConfig(account: String) -> String? {
        guard !account.isEmpty else { return nil }
        return "cat /etc/ssh/sshd_config | grep " + Quoting.shellSingleQuoted(account)
    }
}
