import Foundation

// W10B: why a process did not start, in words. Built only from the error
// kind, the user selector and the guest's errno: never from environment
// values or other request contents.

extension ProcessResolver {
    public static func explain(_ error: ProcessResolutionError, user: String?) -> String {
        let named = user.map { "\"\(String($0.prefix(64)))\"" } ?? "the user"
        switch error {
        case .emptyCommand: return "the image has no command, and the spec sets none (process.arguments)"
        case .tooManyArguments: return "the command has more than \(maximumArguments) arguments"
        case .invalidArgument: return "a command argument is empty, contains NUL, or is too long"
        case .tooManyEnvironmentEntries:
            return "the process has more than \(maximumEnvironmentEntries) environment variables"
        case .invalidEnvironment:
            return "an environment variable is invalid (an empty name, \"=\" in a name, NUL, or too long)"
        case .invalidWorkingDirectory: return "the working directory must be an absolute path"
        case .invalidUser:
            return "the image has no user or group matching \(named) in its /etc/passwd or /etc/group"
        case .namedUserUnavailable:
            return "user \(named) is a name, and the image has no /etc/passwd or /etc/group to look it up; use numeric IDs"
        case .deadlineUnavailable: return "the process timeout could not be applied"
        }
    }
}

public enum GuestStartFailure {
    /// The guest helper's errno (Linux numbering) from `v1 start_failed <errno>`.
    public static func explain(errno: Int32?) -> String {
        guard let errno else { return "the guest could not start the process" }
        let known: [Int32: (String, String?)] = [
            1: ("operation not permitted", "the user or group could not be set"),
            2: ("no such file or directory", "the command or the working directory does not exist"),
            7: ("argument list too long", nil),
            8: ("exec format error", "the command is not a program or script this VM can run"),
            12: ("out of memory", nil),
            13: ("permission denied",
                 "the command is not executable, or the user cannot reach it or the working directory"),
            20: ("not a directory", "a path component is a file"),
            21: ("is a directory", "the command is a directory"),
            22: ("invalid argument", nil),
            26: ("text file busy", nil),
            36: ("file name too long", nil),
            40: ("too many levels of symbolic links", nil),
        ]
        let (name, hint) = known[errno] ?? ("error", nil)
        return "the guest could not start the process: \(name) (errno \(errno))" + (hint.map { "; \($0)" } ?? "")
    }
}
