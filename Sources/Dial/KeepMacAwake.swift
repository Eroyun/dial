import AppKit
import SwiftUI
import Security
import IOKit.pwr_mgt

/// Nothing is saved: every launch starts with the switch off, so closing Dial gives
/// sleep back. If sleep was left off anyway (Dial or the Mac went down while the switch
/// was on), the card says so and offers Restore sleep. Administrator authorization
/// belongs to the root-owned helper installation, never to a saved password or app session.
@MainActor @Observable
final class KeepMacAwake {
    static let shared = KeepMacAwake()
    private(set) var active = false
    private(set) var busy = false
    private(set) var enabled = false
    private(set) var message = "Off"
    /// Sleep is turned off system-wide while no session of Dial's holds it.
    private(set) var sleepLeftOff = false
    /// The helper's ownership file shows the leftover is Dial's own, so starting a session
    /// lets the helper restore it first, with no password.
    private(set) var leftoverIsDials = false
    /// The switch was turned on to let the helper recover Dial's own leftover.
    private var attemptedDialsRecovery = false
    /// That recovery failed, so the switch would only fail again: offer Restore sleep
    /// (which also clears the marker) until sleep is seen restored.
    private var dialsRecoveryFailed = false
    private var session: AwakeSession?
    private var screen = ScreenAwakeAssertion()
    private var terminationObserver: NSObjectProtocol?

    init() {
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.session?.stop() } }
        checkLeftover()
    }

    /// Reads the system sleep setting with the bundled helper's unprivileged, read-only
    /// `--check`. Only shows the leftover state while Dial holds no session itself.
    func checkLeftover(then done: (@MainActor (Bool?) -> Void)? = nil) {
        let checker = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DialAwakeHelper")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let disabled = SleepSetting.disabled(checker: checker)
            let dials = SleepSetting.markerPresent()
            Task { @MainActor in
                guard let self, self.session == nil, !self.busy else { return }
                self.applyLeftover(disabled: disabled, markerPresent: dials)
                done?(disabled)
            }
        }
    }

    /// Internal for tests: the card state for a sleep-setting reading.
    func applyLeftover(disabled: Bool?, markerPresent: Bool) {
        if disabled == false { dialsRecoveryFailed = false }
        let wasLeftOff = sleepLeftOff
        sleepLeftOff = disabled == true
        leftoverIsDials = SleepSetting.recoverableBySwitch(leftOff: sleepLeftOff, markerPresent: markerPresent,
                                                          recoveryFailed: dialsRecoveryFailed)
        if sleepLeftOff {
            enabled = false
            message = leftoverIsDials ? SleepSetting.dialsLeftoverMessage : SleepSetting.leftOffMessage
        }
        else if wasLeftOff { message = "Off" }
    }

    /// Clears a leftover `SleepDisabled` with one administrator prompt. Never runs while
    /// Dial's own session holds sleep off; that session restores sleep itself.
    func restoreSleep() {
        guard !busy, session == nil else { return }
        busy = true
        message = "Restoring normal sleep…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = SleepSetting.runAsAdministrator(SleepSetting.restoreCommand)
            Task { @MainActor in
                guard let self else { return }
                self.busy = false
                log("keep-awake restore leftover sleep -> \(ok ? "ok" : "failed")")
                self.checkLeftover { disabled in
                    if disabled == false { self.message = "Off • normal sleep restored" }
                    else if !ok { self.message = "Restore was cancelled. " + SleepSetting.leftOffMessage }
                }
            }
        }
    }

    func setEnabled(_ value: Bool) {
        guard !busy, !value || SleepSetting.switchAllowed(leftOff: sleepLeftOff, dialsLeftover: leftoverIsDials) else { return }
        enabled = value
        if value { attemptedDialsRecovery = leftoverIsDials; start(allowInstallation: true) }
        else if let session {
            busy = true
            message = "Restoring normal sleep…"
            session.stop()
        }
    }

    private func start(allowInstallation: Bool) {
        guard session == nil else { return }
        busy = true
        message = "Starting…"
        AwakeBrokerClient.isInstalled { [weak self] available in
            Task { @MainActor in
                guard let self else { return }
                if available { self.beginSession() }
                else if allowInstallation { self.installHelper() }
                else {
                    self.busy = false; self.enabled = false
                    self.message = "Helper setup is needed to resume."
                }
            }
        }
    }

    private func installHelper() {
        let command: String
        do { command = try Self.installationCommand() }
        catch {
            busy = false; enabled = false
            message = "Keep-awake setup requires a consistently signed Dial build."; return
        }
        message = "One-time administrator setup…"
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let installed = SleepSetting.runAsAdministrator(command)
            Task { @MainActor in
                guard let self else { return }
                if installed { self.start(allowInstallation: false) }
                else { self.busy = false; self.enabled = false; self.message = "Helper setup was cancelled or failed." }
            }
        }
    }

    /// Pin the running app's identity before authorization, rather than trusting a
    /// mutable pathname or a signature selected after the administrator prompt.
    private static func installationCommand() throws -> String {
        struct InvalidSignature: Error {}
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)
        // The running process rejects kSecCSCheckNestedCode (-67070, invalid flags), so it is
        // checked with strict validation only; its bundle and nested helpers get `strict` on disk.
        let live = SecCSFlags(rawValue: kSecCSStrictValidate)
        var running: SecCode?
        var application: SecStaticCode?
        guard Bundle.main.bundleURL.path == DialAwakeBrokerInfo.application,
              SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &application) == errSecSuccess, let application,
              SecStaticCodeCheckValidity(application, strict, nil) == errSecSuccess else { throw InvalidSignature() }
        func hash(_ code: SecStaticCode) throws -> String {
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
                  let values = information as? [String: Any],
                  let flags = values[kSecCodeInfoFlags as String] as? NSNumber,
                  flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue == 0,
                  let data = values[kSecCodeInfoUnique as String] as? Data else { throw InvalidSignature() }
            return data.map { String(format: "%02x", $0) }.joined()
        }
        let applicationHash = try hash(application)
        var pinned: SecRequirement?
        guard SecRequirementCreateWithString("cdhash H\"\(applicationHash)\"" as CFString, [], &pinned) == errSecSuccess,
              let pinned, SecCodeCheckValidity(running, live, pinned) == errSecSuccess else { throw InvalidSignature() }
        var broker: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: DialAwakeBrokerInfo.packagedBroker) as CFURL,
                                         [], &broker) == errSecSuccess, let broker,
              SecStaticCodeCheckValidity(broker, strict, nil) == errSecSuccess,
              let command = AwakeBrokerPolicy.installationCommand(applicationHash: applicationHash,
                                                                   brokerHash: try hash(broker)) else { throw InvalidSignature() }
        return command
    }

    private func beginSession() {
        let worker = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DialAwakeHelper")
        let newSession = AwakeSession(helper: worker) { [weak self] event in
            Task { @MainActor in self?.receive(event) }
        }
        session = newSession
        newSession.start()
    }

    /// Internal for tests. Every end of a session turns the switch off, so the switch
    /// never claims protection that is not running.
    func receive(_ event: AwakeSession.Event) {
        switch event {
        case .active:
            // The helper only reports active after it restored any leftover and started cleanly.
            active = true; busy = false; sleepLeftOff = false; leftoverIsDials = false
            attemptedDialsRecovery = false; dialsRecoveryFailed = false
            screen.hold()
            message = screen.held ? "On • no sleep, screen stays on" : "On • sleep disabled, screen may still turn off"
        case .stopped:
            active = false; busy = false; enabled = false; session = nil; screen.release()
            message = "Off • normal sleep restored"
        case .cancelled:
            active = false; busy = false; enabled = false; session = nil; screen.release()
            message = "Off"
        case .failed(let detail):
            active = false; busy = false; enabled = false; session = nil; screen.release()
            message = detail
            if attemptedDialsRecovery { dialsRecoveryFailed = true }
            attemptedDialsRecovery = false
            log("keep-awake failed: \(detail)")
            // A refused start ("sleep already off") or an unverified restore can leave
            // sleep disabled; say so and offer Restore sleep instead of a dead end.
            checkLeftover()
        }
    }
}

enum SleepSetting {
    static let leftOffMessage = "Sleep is still turned off, so this Mac never sleeps. Restore sleep to fix it."
    static let dialsLeftoverMessage = "An earlier Dial session left sleep off. Turn the switch on, then off, to restore it."
    /// Written by the root helper before it turns sleep off and removed once sleep is
    /// verified back; must match MARKER_PATH in Tools/DialAwakeHelper.c. Only root can
    /// create it, and /var/db is readable, so its presence can be checked without root.
    static let markerPath = "/var/db/io.github.eroyun.dial.awake.owned"
    /// Clears the ownership file only after sleep is back, so a stale file can never
    /// later make Dial undo a sleep setting someone else chose.
    static let restoreCommand = "/usr/bin/pmset -a disablesleep 0 && /bin/rm -f " + markerPath

    static func markerPresent(at path: String = markerPath) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Turning the switch on is refused while sleep is left off by someone else: the helper
    /// would refuse too. A leftover of Dial's own is restored by the helper on start.
    static func switchAllowed(leftOff: Bool, dialsLeftover: Bool) -> Bool {
        !leftOff || dialsLeftover
    }

    /// Dial's own leftover is offered to the switch, unless the helper already failed to
    /// recover it; then Restore sleep is the way out.
    static func recoverableBySwitch(leftOff: Bool, markerPresent: Bool, recoveryFailed: Bool) -> Bool {
        leftOff && markerPresent && !recoveryFailed
    }

    /// The helper's `--check` exit status: 0 false, 2 true, anything else unknown.
    static func disabled(exitStatus: Int32) -> Bool? {
        exitStatus == 0 ? false : exitStatus == 2 ? true : nil
    }

    static func disabled(checker: URL) -> Bool? {
        let process = Process()
        process.executableURL = checker
        process.arguments = ["--check"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { process.terminate(); return nil }
        return process.terminationReason == .exit ? disabled(exitStatus: process.terminationStatus) : nil
    }

    /// One macOS administrator prompt for a fixed command; the password is never seen or kept.
    static func runAsAdministrator(_ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \(AwakeSession.appleScriptQuote(command)) with administrator privileges"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit() } catch { return false }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }
}

/// Keeps the screen on (so macOS never turns it off and locks) while keep-awake is
/// active. The assertion belongs to Dial's process, so macOS drops it if Dial quits or dies.
struct ScreenAwakeAssertion {
    private var id = IOPMAssertionID(0)
    private(set) var held = false

    mutating func hold() {
        guard !held else { return }
        held = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Dial: Keep Mac awake" as CFString, &id) == kIOReturnSuccess
        log("keep-awake screen assertion \(held ? "held" : "failed")")
    }

    mutating func release() {
        guard held else { return }
        IOPMAssertionRelease(id)
        held = false
        log("keep-awake screen assertion released")
    }
}

struct KeepMacAwakeCard: View {
    private var control: KeepMacAwake { .shared }
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "cup.and.saucer").frame(width: 20).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text("Keep Mac awake").font(.system(size: 12, weight: .semibold))
                Text(control.message).font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if control.sleepLeftOff && !control.leftoverIsDials {
                Button("Restore sleep") { control.restoreSleep() }
                    .controlSize(.small).disabled(control.busy)
            } else {
                Toggle("Keep Mac awake", isOn: Binding(
                    get: { control.enabled }, set: { control.setEnabled($0) }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(control.busy)
            }
        }.padding(12).card()
        .onAppear { control.checkLeftover() }
        .help("Keeps this Mac and its screen awake while Dial runs, so it never sleeps or locks, even with its lid closed and nothing connected. Uses battery. Turn off before carrying in a bag.")
    }
}
