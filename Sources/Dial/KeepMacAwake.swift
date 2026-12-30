import AppKit
import SwiftUI
import Security
import IOKit.pwr_mgt
import IOKit.ps

/// Plugged in, the Mac stays awake; unplugged, it sleeps normally. Dial turns the switch on
/// at launch or when the charger is connected, and off when it is removed, unless the user
/// turned it off, which is remembered. Turning it on by hand while on battery works too.
/// Quitting Dial always gives sleep back. If sleep was left off anyway (Dial or the Mac
/// went down while the switch was on), the card says so and offers Restore sleep.
/// Administrator authorization belongs to the root-owned helper installation, never to a
/// saved password or app session.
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
    private let defaults: UserDefaults
    private let onCharger: () -> Bool
    private let helperInstalled: (@escaping (Bool) -> Void) -> Void
    private let makeSession: (@escaping (AwakeSession.Event) -> Void) -> AwakeSession
    private let readSleep: () -> (disabled: Bool?, markerPresent: Bool)
    private let retryDelay: Double
    private var retriesLeft = 0
    private var powerSource: CFRunLoopSource?
    /// The session has been on the charger, so removing the charger ends it.
    private var endsWithCharger = false
    private var quitting = false
    /// Not `keepAwakeEnabled`: versions before 0.3.1 left values there that must stay unread.
    static let whileChargingKey = "keepAwakeWhileCharging"
    /// The user's last choice; nil until they first use the switch, which counts as on.
    private var savedChoice: Bool? { defaults.object(forKey: Self.whileChargingKey) as? Bool }

    /// The parameters are for tests; the app uses the defaults.
    init(defaults: UserDefaults = .standard, onCharger: @escaping () -> Bool = PowerSource.onCharger,
         helperInstalled: @escaping (@escaping (Bool) -> Void) -> Void = AwakeBrokerClient.isInstalled,
         makeSession: @escaping (@escaping (AwakeSession.Event) -> Void) -> AwakeSession = KeepMacAwake.helperSession,
         readSleep: @escaping () -> (disabled: Bool?, markerPresent: Bool) = SleepSetting.read,
         retryDelay: Double = 10) {
        self.defaults = defaults
        self.onCharger = onCharger
        self.helperInstalled = helperInstalled
        self.makeSession = makeSession
        self.readSleep = readSleep
        self.retryDelay = retryDelay
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.quitting = true; self?.session?.stop() } }
        checkLeftover()
    }

    /// Called once by the running app, never by snapshots or tests of the card.
    func startFollowingCharger() {
        guard powerSource == nil else { return }
        powerSource = PowerSource.observe(self)
        powerChanged()
    }

    /// At launch and whenever the charger is connected or removed.
    func powerChanged() {
        retriesLeft = 3
        checkCharger()
    }

    /// At login the helper may not answer yet, and right after an update the previous Dial
    /// may still be giving sleep back. Without another try the switch would stay off.
    private func retryLater() {
        guard retriesLeft > 0, savedChoice ?? true, onCharger() else { return }
        retriesLeft -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self, self.session == nil, !self.busy, self.onCharger() else { return }
            self.checkCharger()
        }
    }

    private func checkCharger() {
        if session != nil { followCharger() }
        else { checkLeftover { [weak self] _ in self?.followCharger() } }
    }

    private func followCharger() {
        guard !busy, !quitting else { return }
        let charging = onCharger()
        if let session {
            if charging { endsWithCharger = true; return }
            guard endsWithCharger else { return }
            busy = true
            message = "Restoring normal sleep…"
            log("keep-awake off: no charger")
            session.stop()
        } else if savedChoice ?? true {
            guard SleepSetting.switchAllowed(leftOff: sleepLeftOff, dialsLeftover: leftoverIsDials) else { return }
            // On battery, a leftover of Dial's still needs a session: the helper restores sleep,
            // and the session ends as soon as it is active because no charger is there.
            guard charging || leftoverIsDials else {
                if !sleepLeftOff, savedChoice == true { message = Self.waitingMessage }
                return
            }
            log(charging ? "keep-awake on: charger connected" : "keep-awake restoring leftover sleep on battery")
            enabled = true
            endsWithCharger = true
            attemptedDialsRecovery = leftoverIsDials
            // Never asks for a password by itself: without the helper the switch stays off.
            start(allowInstallation: false, missingHelperMessage: savedChoice == nil ? "Off" : Self.helperNeededMessage)
        }
    }

    nonisolated static let helperNeededMessage = "Helper setup is needed. Turn the switch on to set it up."
    static let waitingMessage = "Off • turns on again when charging"

    /// Reads the system sleep setting with the bundled helper's unprivileged, read-only
    /// `--check`. Only shows the leftover state while Dial holds no session itself.
    func checkLeftover(then done: (@MainActor (Bool?) -> Void)? = nil) {
        DispatchQueue.global(qos: .utility).async { [weak self, readSleep] in
            let (disabled, dials) = readSleep()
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
                    if disabled == false {
                        self.message = "Off • normal sleep restored"
                        self.followCharger()  // the leftover had kept the switch from turning on
                    }
                    else if !ok { self.message = "Restore was cancelled. " + SleepSetting.leftOffMessage }
                }
            }
        }
    }

    func setEnabled(_ value: Bool) {
        guard !busy, !value || SleepSetting.switchAllowed(leftOff: sleepLeftOff, dialsLeftover: leftoverIsDials) else { return }
        enabled = value
        endsWithCharger = onCharger()
        if !value { defaults.set(false, forKey: Self.whileChargingKey) }
        if value { attemptedDialsRecovery = leftoverIsDials; start(allowInstallation: true) }
        else if let session {
            busy = true
            message = "Restoring normal sleep…"
            session.stop()
        }
    }

    private func start(allowInstallation: Bool, missingHelperMessage: String = KeepMacAwake.helperNeededMessage) {
        guard session == nil else { return }
        busy = true
        message = "Starting…"
        helperInstalled { [weak self] available in
            Task { @MainActor in
                guard let self else { return }
                if available { self.beginSession() }
                else if allowInstallation { self.installHelper() }
                else {
                    self.busy = false; self.enabled = false
                    self.message = missingHelperMessage
                    self.retryLater()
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
        let newSession = makeSession { [weak self] event in
            Task { @MainActor in self?.receive(event) }
        }
        session = newSession
        newSession.start()
    }

    nonisolated static func helperSession(_ report: @escaping (AwakeSession.Event) -> Void) -> AwakeSession {
        AwakeSession(helper: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DialAwakeHelper"), report: report)
    }

    /// Internal for tests. Every end of a session turns the switch off, so the switch
    /// never claims protection that is not running.
    func receive(_ event: AwakeSession.Event) {
        switch event {
        case .active:
            // The helper only reports active after it restored any leftover and started cleanly.
            active = true; busy = false; sleepLeftOff = false; leftoverIsDials = false
            attemptedDialsRecovery = false; dialsRecoveryFailed = false
            defaults.set(true, forKey: Self.whileChargingKey)
            screen.hold()
            message = screen.held ? "On • no sleep, screen stays on" : "On • sleep disabled, screen may still turn off"
            followCharger()  // the charger may have gone while the session was starting
        case .stopped:
            active = false; busy = false; enabled = false; session = nil; screen.release()
            message = "Off • normal sleep restored"
            followCharger()  // or come back while it was stopping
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
            retryLater()
        }
    }
}

enum PowerSource {
    static func onCharger() -> Bool {
        // Unknown counts as battery, so a failed reading never keeps a Mac in a bag awake.
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return false }
        return source as String == kIOPMACPowerKey
    }

    /// Calls `powerChanged` on the main run loop when the charger is connected or removed.
    @MainActor static func observe(_ control: KeepMacAwake) -> CFRunLoopSource? {
        // Every KeepMacAwake lives as long as its process, so the unretained pointer stays valid.
        guard let source = IOPSCreateLimitedPowerNotification({ context in
            guard let context else { return }
            let control = Unmanaged<KeepMacAwake>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { control.powerChanged() }
        }, Unmanaged.passUnretained(control).toOpaque())?.takeRetainedValue() else {
            log("keep-awake cannot watch the charger")
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        return source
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

    static func read() -> (disabled: Bool?, markerPresent: Bool) {
        (disabled(checker: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DialAwakeHelper")), markerPresent())
    }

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
        .help("Keeps this Mac and its screen awake while Dial runs, so it never sleeps or locks, even with its lid closed. Turns on when charging and off on battery. Turned on by hand on battery, it uses battery: turn off before carrying in a bag.")
    }
}
