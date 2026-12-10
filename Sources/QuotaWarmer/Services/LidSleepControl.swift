import Foundation

/// Runs the root-only `pmset disablesleep` toggle for Keep Awake's lid-closed
/// mode. The first time it asks for the admin password once (`osascript …
/// with administrator privileges`) and installs `LidSleep.sudoersPath`; after
/// that every toggle runs through `sudo -n` without a prompt.
struct LidSleepControl {
    enum Outcome: Equatable {
        case success
        case cancelled
        case failed(String)
    }

    /// `pmset -g` → is sleep currently disabled? nil if unreadable. No admin needed.
    static func currentlyDisabled() -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return LidSleep.isSleepDisabled(pmsetOutput: String(data: data, encoding: .utf8) ?? "")
        } catch {
            return nil
        }
    }

    func disableSleep() async -> Outcome { await Self.runPrivilegedAsync(LidSleep.disableCommand) }
    func restoreSleep() async -> Outcome { await Self.runPrivilegedAsync(LidSleep.restoreCommand) }

    /// Blocking restore for `applicationWillTerminate`, where there is no run
    /// loop left to await on.
    func restoreSleepBlocking() -> Outcome { Self.runPrivileged(LidSleep.restoreCommand) }

    private static func runPrivilegedAsync(_ command: String) async -> Outcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runPrivileged(command))
            }
        }
    }

    /// `command` is one of the fixed `LidSleep` strings — never user text.
    /// First tries `sudo -n` (silent once the drop-in exists); otherwise one
    /// admin prompt installs the drop-in and runs the command.
    private static func runPrivileged(_ command: String) -> Outcome {
        if runSilently(command) { return .success }
        return runWithAdminPrompt(command)
    }

    private static func runSilently(_ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n"] + command.split(separator: " ").map(String.init)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func runWithAdminPrompt(_ command: String) -> Outcome {
        // Stage the rule in the user's private temp dir; root validates it with
        // visudo before installing. The command runs even if the install fails.
        var script = command
        var staged: URL?
        if let rule = LidSleep.sudoersRule(user: NSUserName()) {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("quotawarmer-lidsleep-\(UUID().uuidString)")
            if (try? rule.write(to: url, atomically: true, encoding: .utf8)) != nil {
                staged = url
                let tmp = url.path
                script = "(/usr/sbin/visudo -cqf '\(tmp)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp)' '\(LidSleep.sudoersPath)'); \(command)"
            }
        }
        defer { if let staged { try? FileManager.default.removeItem(at: staged) } }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(script)\" with administrator privileges"]
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return .failed("Could not run osascript.")
        }
        if process.terminationStatus == 0 { return .success }
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = errText.lowercased()
        if lower.contains("-128") || lower.contains("cancel") { return .cancelled }
        return .failed(errText.isEmpty ? "pmset failed." : errText)
    }
}
