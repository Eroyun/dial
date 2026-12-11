import Foundation
import Security
import SystemConfiguration
import Darwin
import MachO

private typealias Info = DialAwakeBrokerInfo
private enum Refusal: Error { case unsafe, incompatible, unavailable }
private let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)

private func require(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
    if try !condition() {
        fputs("DialAwakeBroker: validation failed at line \(line)\n", stderr)
        throw Refusal.unsafe
    }
}

private func executablePath() throws -> String {
    var count: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &count)
    var bytes = [CChar](repeating: 0, count: Int(count))
    try require(_NSGetExecutablePath(&bytes, &count) == 0)
    return String(cString: bytes)
}

private func resolvedPath(_ path: String) throws -> String {
    guard let resolved = realpath(path, nil) else { throw Refusal.unsafe }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func record(_ path: String) throws -> stat {
    var value = stat()
    try require(lstat(path, &value) == 0)
    return value
}

private func absent(_ path: String) throws -> Bool {
    var value = stat()
    if lstat(path, &value) == 0 { return false }
    try require(errno == ENOENT)
    return true
}

private func trusted(_ path: String, directory: Bool = false, executable: Bool = false,
                     parent: Bool = false, snapshot: Bool = false) throws {
    let value = try record(path)
    errno = 0
    let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED)
    let hasACL: Bool
    if let acl {
        acl_free(UnsafeMutableRawPointer(acl))
        hasACL = true
    } else {
        // Darwin returns ENOENT when the existing inode has no extended ACL.
        try require(errno == ENOENT)
        hasACL = false
    }
    if snapshot {
        try require(AwakeBrokerPolicy.protectedSnapshot(owner: value.st_uid, mode: value.st_mode,
            links: value.st_nlink, directory: directory, hasACL: hasACL))
        return
    }
    // Executables have the same policy as data except for their three execute bits.
    let mode = executable ? value.st_mode & ~mode_t(0o111) : value.st_mode
    try require(!executable || value.st_mode == 0o100755)
    try require(AwakeBrokerPolicy.trusted(owner: value.st_uid, mode: mode,
        links: value.st_nlink, directory: directory, hasACL: hasACL, parent: parent))
}

private func trustedParents() throws {
    for path in ["/Library", "/Library/PrivilegedHelperTools", "/Library/LaunchDaemons"] {
        try trusted(path, directory: true, parent: true)
    }
}

private func staticCode(_ path: String, requirement: SecRequirement? = nil) throws -> SecStaticCode {
    var code: SecStaticCode?
    try require(SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess)
    guard let code else { throw Refusal.unsafe }
    try require(SecStaticCodeCheckValidity(code, strict, requirement) == errSecSuccess)
    return code
}

private func designated(_ code: SecStaticCode) throws -> Data {
    var requirement: SecRequirement?
    var data: CFData?
    try require(SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess)
    guard let requirement else { throw Refusal.unsafe }
    try require(SecRequirementCopyData(requirement, [], &data) == errSecSuccess)
    guard let data else { throw Refusal.unsafe }
    return data as Data
}

private func requirement(_ data: Data) throws -> SecRequirement {
    var result: SecRequirement?
    try require(!data.isEmpty && data.count <= 65536)
    try require(SecRequirementCreateWithData(data as CFData, [], &result) == errSecSuccess)
    guard let result else { throw Refusal.unsafe }
    return result
}

private func signingHash(_ code: SecStaticCode) throws -> Data {
    var information: CFDictionary?
    try require(SecCodeCopySigningInformation(code, [], &information) == errSecSuccess)
    guard let values = information as? [String: Any],
          let hash = values[kSecCodeInfoUnique as String] as? Data else { throw Refusal.unsafe }
    return hash
}

private func readFile(_ path: String, maximum: Int) throws -> Data {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    try require(fd >= 0)
    defer { close(fd) }
    var value = stat()
    try require(fstat(fd, &value) == 0 && value.st_mode & S_IFMT == S_IFREG
        && value.st_size > 0 && value.st_size <= maximum && value.st_nlink == 1)
    var result = Data(count: Int(value.st_size))
    let expected = result.count
    let count = result.withUnsafeMutableBytes { pread(fd, $0.baseAddress, expected, 0) }
    try require(count == expected)
    return result
}

/// Never replaces an existing inode unless `replacing` names a file already validated by
/// the caller; then it is swapped out atomically and removed. Temporary files are created
/// in the trusted root directory.
private func publish(_ data: Data, to path: String, mode: mode_t, replacing: Bool = false) throws {
    let temporary = URL(fileURLWithPath: path).deletingLastPathComponent().path + "/.install-" + UUID().uuidString
    let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    try require(fd >= 0)
    defer { close(fd); unlink(temporary) }
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            try require(count > 0)
            offset += count
        }
    }
    try require(fchown(fd, 0, 0) == 0 && fchmod(fd, mode) == 0 && fsync(fd) == 0)
    try require(renamex_np(temporary, path, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)) == 0)
}

private func launchctl(_ arguments: [String]) throws -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationReason == .exit && process.terminationStatus == 0
}

private func installedPayloadRequirement() throws -> Data {
    try trustedParents()
    try trusted(Info.helperDirectory, directory: true)
    try trusted(Info.broker, executable: true)
    try trusted(Info.worker, executable: true)
    try trusted(Info.requirement)
    let approved = try readFile(Info.requirement, maximum: 65536)
    _ = try requirement(approved)
    return approved
}

/// nil when no launch configuration is installed. A newer (downgrade) or altered one is
/// incompatible and never replaced.
private func installedVersion() throws -> Int? {
    if try absent(Info.plist) { return nil }
    try trusted(Info.plist)
    let data = try readFile(Info.plist, maximum: 65536)
    let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
    guard let dictionary = plist as? [String: Any],
          let version = AwakeBrokerPolicy.installedVersion(dictionary) else { throw Refusal.incompatible }
    return version
}

private func validatePlist() throws {
    guard try installedVersion() == Info.protocolVersion else { throw Refusal.incompatible }
}

private func installedRequirement() throws -> Data {
    let approved = try installedPayloadRequirement()
    try validatePlist()
    return approved
}

private typealias Payload = [(name: String, data: Data, mode: mode_t)]

/// A complete, verified payload directory under the trusted parent, not yet live.
private func stage(_ payload: Payload, brokerHash: Data, workerHash: Data) throws -> String {
    let staging = "/Library/PrivilegedHelperTools/.dial-awake-" + UUID().uuidString
    try require(mkdir(staging, 0o700) == 0)
    do {
        try require(chown(staging, 0, 0) == 0 && chmod(staging, 0o700) == 0)
        for item in payload { try publish(item.data, to: staging + "/" + item.name, mode: item.mode) }
        try require(signingHash(staticCode(staging + "/DialAwakeBroker")) == brokerHash)
        try require(signingHash(staticCode(staging + "/DialAwakeHelper")) == workerHash)
        try require(chmod(staging, 0o755) == 0)
        return staging
    } catch {
        try? FileManager.default.removeItem(atPath: staging)
        throw error
    }
}

private func stopService() throws {
    let target = "system/" + Info.serviceName
    guard try launchctl(["print", target]) else { return }
    _ = try launchctl(["bootout", target])
    for _ in 0..<50 {
        if try !launchctl(["print", target]) { return }
        usleep(100_000)
    }
    throw Refusal.unsafe
}

/// True when a complete installed payload is not this app's, for example version 1 files
/// left without a launch configuration. Partial directories go through legacy repair.
private func installedPayloadDiffers(brokerHash: Data, workerHash: Data) throws -> Bool {
    guard try !absent(Info.helperDirectory),
          try [Info.broker, Info.worker, Info.requirement].allSatisfy({ try !absent($0) }) else { return false }
    try trusted(Info.helperDirectory, directory: true)
    try trusted(Info.broker, executable: true)
    try trusted(Info.worker, executable: true)
    return try signingHash(staticCode(Info.broker)) != brokerHash
        || signingHash(staticCode(Info.worker)) != workerHash
}

/// Replaces an installation made by an older Dial. Only the signer that installed it may
/// replace it. The service is stopped first: a version 2 or later broker passes launchd's
/// SIGTERM to a running helper, which restores sleep (a version 1 broker does not, so its
/// helper may be left running or killed without a marker). Then the payload and, last, the launch configuration are each swapped atomically. A
/// crash at any point leaves an older configuration, which the next setup upgrades again;
/// a current configuration therefore always has a current payload.
private func upgrade(_ payload: Payload, brokerHash: Data, workerHash: Data, snapshot: String) throws {
    if try !absent(Info.helperDirectory) {
        let old = try installedPayloadRequirement()
        _ = try staticCode(snapshot, requirement: requirement(old))
        let names = try FileManager.default.contentsOfDirectory(atPath: Info.helperDirectory)
        try require(Set(names) == Set(payload.map(\.name)))
        let staging = try stage(payload, brokerHash: brokerHash, workerHash: workerHash)
        // After the swap the staging path holds the old payload; it is removed either way.
        defer { try? FileManager.default.removeItem(atPath: staging) }
        try stopService()
        try require(renamex_np(staging, Info.helperDirectory, UInt32(RENAME_SWAP)) == 0)
    } else {
        try stopService()
    }
    let plist = try PropertyListSerialization.data(fromPropertyList: Info.launchConfiguration, format: .xml, options: 0)
    try publish(plist, to: Info.plist, mode: 0o644, replacing: !absent(Info.plist))
}

private func install(snapshot: String) throws {
    try require(geteuid() == 0)
    let executable = try executablePath()
    try require(AwakeBrokerPolicy.installerPath(executable,
        resolved: resolvedPath(executable), snapshot: snapshot))
    // The system-tool bootstrap has already pinned both signatures before executing
    // this broker. Consume that private snapshot only; never reopen /Applications.
    for path in ["/private", "/private/var", "/private/var/root"] {
        let value = try record(path)
        try require(value.st_uid == 0 && value.st_mode & S_IFMT == S_IFDIR && value.st_mode & 0o022 == 0)
    }
    try trusted(URL(fileURLWithPath: snapshot).deletingLastPathComponent().path, directory: true, snapshot: true)
    try trusted(snapshot, directory: true, snapshot: true)
    let contents = try FileManager.default.subpathsOfDirectory(atPath: snapshot)
    for relative in contents {
        let path = snapshot + "/" + relative
        try trusted(path, directory: record(path).st_mode & S_IFMT == S_IFDIR, snapshot: true)
    }
    try trustedParents()
    let application = try staticCode(snapshot)
    var information: CFDictionary?
    try require(SecCodeCopySigningInformation(application, [], &information) == errSecSuccess)
    try require((information as? [String: Any])?[kSecCodeInfoIdentifier as String] as? String == "io.github.eroyun.dial")
    guard let flags = (information as? [String: Any])?[kSecCodeInfoFlags as String] as? NSNumber else { throw Refusal.unsafe }
    try require(flags.uint32Value & SecCodeSignatureFlags.adhoc.rawValue == 0)
    let approved = try designated(application)
    let helpers = snapshot + "/Contents/Helpers/"
    let brokerHash = try signingHash(staticCode(helpers + "DialAwakeBroker"))
    let workerHash = try signingHash(staticCode(helpers + "DialAwakeHelper"))
    let payload: Payload = [
        ("DialAwakeBroker", try readFile(helpers + "DialAwakeBroker", maximum: 32 * 1024 * 1024), 0o755),
        ("DialAwakeHelper", try readFile(helpers + "DialAwakeHelper", maximum: 32 * 1024 * 1024), 0o755),
        ("app.requirement", approved, 0o644)
    ]
    // An older configuration, or installed files that are not this payload, are replaced
    // (signer-checked). Never reuse old files under a current configuration.
    let plistVersion = try installedVersion()
    if try plistVersion.map({ $0 < Info.protocolVersion }) ?? false
        || installedPayloadDiffers(brokerHash: brokerHash, workerHash: workerHash) {
        try upgrade(payload, brokerHash: brokerHash, workerHash: workerHash, snapshot: snapshot)
    }
    let plistMissing = try absent(Info.plist)

    if try absent(Info.helperDirectory) {
        // Publish the entire payload in one exclusive rename. A crash before that
        // cannot leave a partly installed live directory.
        let staging = try stage(payload, brokerHash: brokerHash, workerHash: workerHash)
        defer { try? FileManager.default.removeItem(atPath: staging) }
        if renamex_np(staging, Info.helperDirectory, UInt32(RENAME_EXCL)) != 0 {
            // Another installer may have won. Validate it below; never replace it.
            try require(errno == EEXIST || errno == ENOTEMPTY)
        }
    }
    try trusted(Info.helperDirectory, directory: true)
    let missing = try payload.filter { try absent(Info.helperDirectory + "/" + $0.name) }
    if !missing.isEmpty {
        // Recover legacy partial installations only when every existing member is
        // exactly the approved payload. No differing or unexpected file is touched.
        let names = try FileManager.default.contentsOfDirectory(atPath: Info.helperDirectory)
        try require(Set(names).isSubset(of: Set(payload.map(\.name))))
        for item in payload {
            let path = Info.helperDirectory + "/" + item.name
            if try !absent(path) {
                try trusted(path, executable: item.mode == 0o755)
                try require(AwakeBrokerPolicy.resumable(existing: readFile(path, maximum: 32 * 1024 * 1024),
                                                        expected: item.data))
            }
        }
        for item in missing {
            let path = Info.helperDirectory + "/" + item.name
            do { try publish(item.data, to: path, mode: item.mode) }
            catch {
                // Revalidate an exclusive-publication winner before accepting it.
                try trusted(path, executable: item.mode == 0o755)
                try require(readFile(path, maximum: 32 * 1024 * 1024) == item.data)
            }
        }
        try require(signingHash(staticCode(Info.broker)) == brokerHash)
        try require(signingHash(staticCode(Info.worker)) == workerHash)
    }
    let old = try installedPayloadRequirement()
    _ = try staticCode(snapshot, requirement: requirement(old))
    // A complete installation of exactly this payload, including active code, is reused.
    if plistMissing {
        let plist = try PropertyListSerialization.data(fromPropertyList: Info.launchConfiguration, format: .xml, options: 0)
        do { try publish(plist, to: Info.plist, mode: 0o644) }
        catch { try validatePlist() }
    }
    _ = try installedRequirement()
    if try !launchctl(["print", "system/" + Info.serviceName]) {
        _ = try launchctl(["bootstrap", "system", Info.plist])
    }
    try require(launchctl(["print", "system/" + Info.serviceName]))
}

private func consoleUID() -> uid_t? {
    var uid: uid_t = 0
    guard let name = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?,
          name != "loginwindow", uid != 0 else { return nil }
    return uid
}

@available(macOS 13.0, *)
private final class Broker: NSObject, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: "io.github.eroyun.dial.awake.state")
    let signingRequirement: String
    var active: Session?
    var pending: (session: Session, socket: String, reply: (Int32) -> Void)?
    var stopping = false
    init(approved: Data) throws {
        var text: CFString?
        try require(SecRequirementCopyString(requirement(approved), [], &text) == errSecSuccess)
        guard let text else { throw Refusal.unsafe }
        signingRequirement = text as String
    }
    /// launchd's SIGTERM (bootout, upgrade, shutdown): the helper runs in its own process
    /// group, so pass the signal on and give it time to restore sleep before exiting.
    func shutdown() -> Never {
        var child: Process?
        queue.sync {
            stopping = true
            child = active?.process
            if let waiting = pending { pending = nil; waiting.reply(1) }
        }
        if let child { _ = AwakeBrokerPolicy.terminate(child, within: Info.helperStopSeconds) }
        exit(0)
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard AwakeBrokerPolicy.peer(uid: connection.effectiveUserIdentifier,
            pid: connection.processIdentifier, consoleUID: consoleUID()) else { return false }
        // Foundation checks the peer's actual audit identity, including on every new message.
        // No private auditToken accessor or PID-only SecCode guest lookup is used.
        connection.setCodeSigningRequirement(signingRequirement)
        let session = Session(connection: connection, broker: self)
        connection.exportedInterface = NSXPCInterface(with: DialAwakeBrokerProtocol.self)
        connection.exportedObject = session
        connection.invalidationHandler = { session.cancel() }
        connection.interruptionHandler = { session.cancel() }
        connection.resume()
        return true
    }
}

@available(macOS 13.0, *)
private final class Session: NSObject, DialAwakeBrokerProtocol {
    var connection: NSXPCConnection?
    unowned let broker: Broker
    var process: Process?
    var cancelled = false
    init(connection: NSXPCConnection, broker: Broker) { self.connection = connection; self.broker = broker }
    func version(withReply reply: @escaping (Int) -> Void) { reply(Info.protocolVersion) }
    func beginSession(socketPath: String, withReply reply: @escaping (Int32) -> Void) {
        broker.queue.async {
            guard self.valid, !self.broker.stopping, AwakeBrokerPolicy.socketPath(socketPath) else { reply(1); return }
            if self.broker.active != nil {
                guard self.broker.active !== self, self.broker.pending == nil else { reply(2); return }
                self.broker.pending = (self, socketPath, reply)
                return
            }
            self.start(socketPath, reply: reply)
        }
    }
    private var valid: Bool {
        guard !cancelled, let connection else { return false }
        return AwakeBrokerPolicy.peer(uid: connection.effectiveUserIdentifier,
            pid: connection.processIdentifier, consoleUID: consoleUID())
    }
    private func start(_ socketPath: String, reply: @escaping (Int32) -> Void) {
        guard valid, !broker.stopping, let connection else { reply(1); return }
        do {
            try trusted(Info.worker, executable: true)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: Info.worker)
            process.arguments = ["--session", socketPath, String(connection.processIdentifier),
                                 String(connection.effectiveUserIdentifier)]
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { child in
                self.broker.queue.async {
                    self.process = nil
                    self.broker.active = nil
                    reply(child.terminationReason == .exit ? child.terminationStatus : 1)
                    if let pending = self.broker.pending {
                        self.broker.pending = nil
                        pending.session.start(pending.socket, reply: pending.reply)
                    }
                }
            }
            self.process = process
            self.broker.active = self
            do { try process.run() }
            catch { self.process = nil; self.broker.active = nil; reply(1) }
        } catch { reply(1) }
    }
    func cancel() {
        broker.queue.async {
            self.cancelled = true
            self.connection = nil
            if let pending = self.broker.pending, pending.session === self {
                self.broker.pending = nil
                pending.reply(1)
            }
            if let process = self.process { AwakeBrokerPolicy.signalHelper(process) }
        }
    }
}

@main
private struct DialAwakeBroker {
    static func main() {
        do {
            try require(CommandLine.arguments.count >= 2 && geteuid() == 0)
            switch CommandLine.arguments[1] {
            case "--install":
                try require(CommandLine.arguments.count == 3)
                try install(snapshot: CommandLine.arguments[2])
            case "--daemon":
                try require(CommandLine.arguments.count == 2)
                guard #available(macOS 13.0, *) else { throw Refusal.unavailable }
                let path = try executablePath()
                try require(path == Info.broker && resolvedPath(path) == path)
                let broker = try Broker(approved: installedRequirement())
                let listener = NSXPCListener(machServiceName: Info.serviceName)
                listener.setConnectionCodeSigningRequirement(broker.signingRequirement)
                listener.delegate = broker
                signal(SIGTERM, SIG_IGN)
                let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                termination.setEventHandler { broker.shutdown() }
                termination.resume()
                listener.resume()
                withExtendedLifetime((listener, broker, termination)) { RunLoop.current.run() }
            default: throw Refusal.unsafe
            }
        } catch Refusal.incompatible { exit(78) }
        catch { exit(1) }
    }
}
