import CDDC
import CoreGraphics
import Foundation
import IOKit

/// Starts a second monitor that macOS leaves black because the first one holds both display pipes.
///
/// A Mac with two pipes gives both to a monitor that offers a mode too fast for one, even while
/// it runs a slower mode. A monitor that connects a second later (a KVM switch, for example)
/// then waits for a pipe forever. Hiding the first monitor's fastest mode from macOS makes it
/// give the spare pipe back. The current size and refresh rate are never the ones hidden.
enum WaitingMonitorPolicy {
    /// Which display engine holds more than one pipe while another monitor waits; nil when
    /// nothing waits or nobody has a pipe to spare.
    static func engineToFree(waiting: [String], connections: [[String: Any]]) -> Int? {
        guard !waiting.isEmpty else { return nil }
        for connection in connections {
            guard let pipes = connection["PipeIDs"] as? [Int], pipes.count > 1,
                  let role = connection["role"] as? String, role.hasPrefix("DCPEXT"),
                  let engine = Int(role.dropFirst("DCPEXT".count)) else { continue }
            return engine
        }
        return nil
    }

    struct Timing: Equatable {
        let width: Int, height: Int, hz: Int
        /// Pixels per second including blanking, in kHz: what a pipe has to carry.
        let clock: Int
    }

    /// A copy of `edid` without its fastest detailed timing, or nil when that timing is not
    /// faster than the running mode or the data is not understood.
    static func hidingFastestMode(in edid: [UInt8], running: (width: Int, height: Int, hz: Int))
        -> (edid: [UInt8], hidden: Timing)? {
        guard edid.count >= 256, edid.count % 128 == 0 else { return nil }
        var fastest: (block: Int, data: Int, offset: Int, timing: Timing)?
        for block in stride(from: 128, to: edid.count, by: 128) {
            for data in timingBlocks(edid, block) {
                for offset in stride(from: data + 3, to: data + 3 + Int(edid[data + 2]), by: 20) {
                    guard let timing = timing(edid, offset, unit: edid[data] == 0x03 ? 10 : 1) else { return nil }
                    if timing.clock > fastest?.timing.clock ?? 0 { fastest = (block, data, offset, timing) }
                }
            }
        }
        guard let fastest,
              fastest.timing.width * fastest.timing.height * fastest.timing.hz
                > running.width * running.height * running.hz else { return nil }

        // Close the gap inside the section and pad its end, so every length stays valid.
        var result = edid
        let sectionEnd = fastest.block + 5 + Int(edid[fastest.block + 2])
        let last = edid[fastest.data + 2] == 20
        let cut = last ? fastest.data..<(fastest.data + 23) : fastest.offset..<(fastest.offset + 20)
        if !last { result[fastest.data + 2] -= 20 }
        let kept = Array(result[cut.upperBound..<sectionEnd])
        result.replaceSubrange(cut.lowerBound..<sectionEnd, with: kept + [UInt8](repeating: 0, count: cut.count))
        result[sectionEnd] = checksum(result[(fastest.block + 1)..<sectionEnd])
        result[fastest.block + 127] = checksum(result[fastest.block..<(fastest.block + 127)])
        return (result, fastest.timing)
    }

    /// Offsets of the detailed-timing blocks (type I and VII) in a DisplayID extension.
    private static func timingBlocks(_ edid: [UInt8], _ block: Int) -> [Int] {
        guard edid[block] == 0x70 else { return [] }
        let end = block + 5 + Int(edid[block + 2])
        guard end < block + 127 else { return [] }
        var found: [Int] = []
        var at = block + 5
        while at + 3 <= end, edid[at] != 0 || edid[at + 2] != 0 {
            let length = Int(edid[at + 2])
            guard at + 3 + length <= end else { return [] }
            if edid[at] == 0x03 || edid[at] == 0x22, length > 0, length % 20 == 0 { found.append(at) }
            at += 3 + length
        }
        return found
    }

    private static func timing(_ edid: [UInt8], _ at: Int, unit: Int) -> Timing? {
        func word(_ offset: Int) -> Int { Int(edid[at + offset]) | Int(edid[at + offset + 1]) << 8 }
        let clock = (word(0) | Int(edid[at + 2]) << 16) + 1
        let width = word(4) + 1, height = word(12) + 1
        let total = (width + word(6) + 1) * (height + word(14) + 1)
        guard total > 0 else { return nil }
        let khz = clock * unit
        return Timing(width: width, height: height, hz: Int((Double(khz) * 1000 / Double(total)).rounded()), clock: khz)
    }

    private static func checksum(_ bytes: ArraySlice<UInt8>) -> UInt8 {
        0 &- bytes.reduce(0, &+)
    }
}

/// Watches for a waiting monitor and applies the fix. Reading two registry values every two
/// seconds also catches a monitor that arrives long after the last display change.
final class WaitingMonitorFix {
    private let queue = DispatchQueue(label: "dial.waiting-monitor", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var ticksWaiting = 0
    private var attempts = 0
    private var gaveUp = false
    /// The monitor whose mode was just hidden, until it is seen to have its picture back.
    private var unconfirmed: (engine: Int, edid: [UInt8], since: Date)?

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        if let pending = unconfirmed {
            guard Date().timeIntervalSince(pending.since) >= 10 else { return }
            unconfirmed = nil
            if runningMode(of: pending.edid) == nil {
                gaveUp = true
                let undone = service(engine: pending.engine).map { IOAVServiceSetVirtualEDIDMode($0, 0, nil) }
                log("waiting monitor: the first monitor did not come back; undo \(undone.map { String($0) } ?? "not needed, it is disconnected")")
                return
            }
        }
        let waiting = property("AppleDisplayCrossbar", "pending-dfps") as? [String] ?? []
        guard !waiting.isEmpty else {
            if attempts > 0, !gaveUp { log("waiting monitor: no monitor is waiting any more") }
            ticksWaiting = 0; attempts = 0; gaveUp = false
            return
        }
        // One tick can be a normal connection in progress.
        ticksWaiting += 1
        guard ticksWaiting >= 2, attempts < 3, !gaveUp else { return }
        let connections = property("AppleDisplayConnectionManager", "ConnectionMapping") as? [[String: Any]] ?? []
        guard let engine = WaitingMonitorPolicy.engineToFree(waiting: waiting, connections: connections) else { return }
        var copied: Unmanaged<CFData>?
        guard let service = service(engine: engine),
              IOAVServiceCopyEDID(service, &copied) == kIOReturnSuccess,
              let data = copied?.takeRetainedValue() as Data?,
              let running = runningMode(of: [UInt8](data)) else { return }
        guard let change = WaitingMonitorPolicy.hidingFastestMode(in: [UInt8](data), running: running) else {
            gaveUp = true
            log("waiting monitor: the first monitor offers nothing faster than its current mode to hide; left as is")
            return
        }
        attempts += 1
        let status = IOAVServiceSetVirtualEDIDMode(service, 2, Data(change.edid) as CFData)
        log("waiting monitor: hid \(change.hidden.width)x\(change.hidden.height)@\(change.hidden.hz) on the first monitor to free a pipe (running at \(running.hz)), status \(status)")
        if status == kIOReturnSuccess { unconfirmed = (engine, change.edid, Date()) } else { gaveUp = true }
    }

    /// The current mode of the one online display this EDID belongs to.
    private func runningMode(of edid: [UInt8]) -> (width: Int, height: Int, hz: Int)? {
        let vendor = UInt32(edid[8]) << 8 | UInt32(edid[9])
        let model = UInt32(edid[10]) | UInt32(edid[11]) << 8
        let serial = (0..<4).reduce(UInt32(0)) { $0 | UInt32(edid[12 + $1]) << (8 * UInt32($1)) }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        let matches = ids.prefix(Int(count)).filter {
            CGDisplayVendorNumber($0) == vendor && CGDisplayModelNumber($0) == model && CGDisplaySerialNumber($0) == serial
        }
        guard matches.count == 1, let mode = CGDisplayCopyDisplayMode(matches[0]) else { return nil }
        return (mode.pixelWidth, mode.pixelHeight, Int(mode.refreshRate.rounded()))
    }

    private func service(engine: Int) -> IOAVService? {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            var parent = io_registry_entry_t()
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(parent) }
            var name = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(parent, &name)
            if String(cString: name).hasPrefix("dispext\(engine):") {
                return IOAVServiceCreateWithService(kCFAllocatorDefault, entry)
            }
        }
        return nil
    }

    private func property(_ className: String, _ key: String) -> Any? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(className))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
