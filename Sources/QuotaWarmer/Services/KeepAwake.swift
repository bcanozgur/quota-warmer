import Foundation
import IOKit.pwr_mgt

/// User-controlled "Keep Awake" (caffeinate-style). While enabled it holds IOKit
/// power assertions so the Mac neither idle-sleeps nor turns the display off —
/// and since the idle screen lock / screen saver is triggered by display idle,
/// the screen doesn't lock either.
///
/// Unlike `SleepGuard` these assertions have no timeout: they last until the
/// user turns the toggle off or the app quits (the kernel drops a process's
/// assertions when it exits, so a crash can never leave the Mac stuck awake).
/// `PreventSystemSleep` also keeps a closed lid awake, but only on AC power; on
/// battery that needs the opt-in lid-closed mode (`LidSleep`, `pmset disablesleep`).
final class KeepAwake {
    private static let assertionTypes = [
        kIOPMAssertionTypePreventUserIdleDisplaySleep as String,
        kIOPMAssertionTypePreventUserIdleSystemSleep as String,
        kIOPMAssertionTypePreventSystemSleep as String,
    ]

    private var ids: [IOPMAssertionID] = []

    var isActive: Bool { !ids.isEmpty }

    /// Takes the assertions. Returns `false` if none could be taken.
    @discardableResult
    func enable() -> Bool {
        guard ids.isEmpty else { return true }
        var failed: [String] = []
        for type in Self.assertionTypes {
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(
                type as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "QuotaWarmer: Keep Awake" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                ids.append(id)
            } else {
                failed.append("\(type)=\(String(format: "0x%x", result))")
            }
        }
        DiagnosticLogger.append("keep_awake_on taken=\(ids.count) failed=\(failed.joined(separator: ","))")
        return !ids.isEmpty
    }

    func disable() {
        guard !ids.isEmpty else { return }
        ids.forEach { IOPMAssertionRelease($0) }
        ids.removeAll()
        DiagnosticLogger.append("keep_awake_off")
    }

    deinit { ids.forEach { IOPMAssertionRelease($0) } }
}
