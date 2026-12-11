// Hardware-free: no authorization, pmset or real helper. Fake checkers are tiny shell scripts.
import Foundation

@main struct KeepMacAwakeTests {
    @MainActor static func main() throws {
        // The helper's --check exit status maps to the sleep setting.
        precondition(SleepSetting.disabled(exitStatus: 0) == false)
        precondition(SleepSetting.disabled(exitStatus: 2) == true)
        precondition(SleepSetting.disabled(exitStatus: 1) == nil)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("keep-awake-\(getpid())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func checker(_ status: Int) throws -> URL {
            let url = directory.appendingPathComponent("check-\(status)")
            try "#!/bin/sh\nexit \(status)\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        let off = try checker(2), on = try checker(0)
        precondition(SleepSetting.disabled(checker: off) == true, "left-off sleep not detected")
        precondition(SleepSetting.disabled(checker: on) == false)
        precondition(SleepSetting.disabled(checker: directory.appendingPathComponent("missing")) == nil)

        // Restore clears the helper's ownership file only after sleep is back.
        precondition(SleepSetting.restoreCommand ==
            "/usr/bin/pmset -a disablesleep 0 && /bin/rm -f /var/db/io.github.eroyun.dial.awake.owned")
        // The switch is let through only for Dial's own leftover, which the helper restores.
        precondition(SleepSetting.switchAllowed(leftOff: false, dialsLeftover: false))
        precondition(SleepSetting.switchAllowed(leftOff: true, dialsLeftover: true))
        precondition(!SleepSetting.switchAllowed(leftOff: true, dialsLeftover: false))
        precondition(SleepSetting.markerPresent(at: off.path))
        precondition(!SleepSetting.markerPresent(at: directory.appendingPathComponent("missing").path))

        func settle(_ control: KeepMacAwake) {
            let deadline = Date().addingTimeInterval(6)
            while control.busy && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            precondition(!control.busy, "keep-awake never settled")
        }

        // A failed session must turn the switch off (it stayed on, claiming protection).
        let control = KeepMacAwake()
        control.setEnabled(true)
        precondition(control.enabled)
        control.receive(.failed("Keep-awake failed."))
        precondition(!control.enabled && !control.active, "switch stayed on after a failure")
        settle(control)

        // Setup that cannot complete (no installed helper here) also turns it back off.
        let unavailable = KeepMacAwake()
        unavailable.setEnabled(true)
        precondition(unavailable.enabled)
        settle(unavailable)
        precondition(!unavailable.enabled && !unavailable.active, "switch stayed on after setup failed")
        precondition(!unavailable.sleepLeftOff)
        print("KeepMacAwakeTests passed")
    }
}
