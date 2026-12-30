import Foundation

@main
struct WaitingMonitorFixTests {
    /// A 27M2N3800A whose 4K 160 Hz mode is too fast for one display pipe. Serial removed.
    static let edid = bytes(
        "00ffffffffffff00410c08c4010000001e240104b53c22783f7315ad5047a2250d5054bfef00d1c081803168317c4568457c0101010150d000a0f0703e803058" +
        "8a0055502100001a000000ff00544553540a2020202020202020000000fc0032374d324e33383030410a2020000000fd0c30a0696996010a20202020202002f0" +
        "020332f14c0103051404131f120211903f2309070783010000e305e301e6060f0166661f6d1a0000020130a0000000000000a36600a0f0701f80302035005550" +
        "2100001a65e7006aa0a067500820980455502100001a70c200a0a0a055503020350055502100001e4d6c80a070703e8030203a0055502100001a00000000001b" +
        "7012790300030164b7410204ff0e3f015f007f006f083d0002000400f2070204ff0e3f015f807f006f083d000700090004a40104ff0e9f002f803f006f084f00" +
        "07000900305b0104ff0e9f002f803f006f083d000200040064040104ff0e9f002f803f006f083d0002000400000000000000000000000000000000000000f790")

    static func bytes(_ hex: String) -> [UInt8] {
        let digits = Array(hex)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! }
    }

    static func main() {
        let running = (width: 3840, height: 2160, hz: 144)

        // The 160 Hz mode goes, everything else stays, and all checksums hold.
        guard let first = WaitingMonitorPolicy.hidingFastestMode(in: edid, running: running) else { fatalError("nothing hidden") }
        precondition(first.hidden == .init(width: 3840, height: 2160, hz: 160, clock: 1_478_960))
        precondition(first.edid.count == edid.count)
        precondition(Array(first.edid[..<256]) == Array(edid[..<256]), "only the DisplayID block changes")
        precondition(Array(first.edid[264..<344]) == Array(edid[284..<364]), "the other four modes are untouched")
        for block in stride(from: 0, to: first.edid.count, by: 128) {
            precondition(first.edid[block..<(block + 128)].reduce(0, &+) == 0, "block checksum")
        }
        let section = 256 + 1..<256 + 6 + Int(first.edid[258])
        precondition(first.edid[section].reduce(0, &+) == 0, "DisplayID checksum")

        // Never the running mode, nor anything slower.
        precondition(WaitingMonitorPolicy.hidingFastestMode(in: first.edid, running: running) == nil)
        precondition(WaitingMonitorPolicy.hidingFastestMode(in: edid, running: (3840, 2160, 160)) == nil)

        // At a low rate, repeated passes stop at the running mode and stay well formed.
        var current = edid, hidden: [Int] = []
        while let next = WaitingMonitorPolicy.hidingFastestMode(in: current, running: (1920, 1080, 60)) {
            hidden.append(next.hidden.hz); current = next.edid
            precondition(current[256...].reduce(0, &+) == 0)
        }
        precondition(hidden == [160, 144, 120, 100, 75])

        // Data that is not understood is left alone.
        precondition(WaitingMonitorPolicy.hidingFastestMode(in: [], running: running) == nil)
        precondition(WaitingMonitorPolicy.hidingFastestMode(in: Array(edid[..<128]), running: running) == nil)
        var broken = edid; broken[263] = 250
        precondition(WaitingMonitorPolicy.hidingFastestMode(in: broken, running: running) == nil)

        // The state recorded while a monitor was black, and after both had a picture.
        let holding: [String: Any] = ["role": "DCPEXT0", "PipeIDs": [1, 2]]
        let single: [String: Any] = ["role": "DCPEXT0", "PipeIDs": [1]]
        let left: [String: Any] = ["role": ""]
        precondition(WaitingMonitorPolicy.engineToFree(waiting: ["atc1,0"], connections: [holding, left]) == 0)
        precondition(WaitingMonitorPolicy.engineToFree(waiting: [], connections: [holding]) == nil, "one monitor alone may keep both")
        precondition(WaitingMonitorPolicy.engineToFree(waiting: ["atc1,0"], connections: [single, left]) == nil, "no spare pipe")
        print("WaitingMonitorFixTests passed")
    }
}
