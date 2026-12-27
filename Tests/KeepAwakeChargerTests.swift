// Hardware-free: a fake charger and a fake helper process over the real session socket.
import Foundation
import Darwin

@main struct KeepAwakeChargerTests {
    static let helper = """
    import socket,sys
    s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM); s.connect(sys.argv[1])
    f=s.makefile('rwb',buffering=0)
    f.write(b'ready\\n'); assert f.readline()==b'start\\n'
    f.write(b'error baseline\\n' if sys.argv[2]=='fail' else b'active\\n')
    while sys.argv[2]!='fail':
        line=f.readline()
        if line==b'ping\\n': f.write(b'pong\\n')
        elif line==b'stop\\n': f.write(b'stopped\\n'); break
        else: break
    """

    final class World {
        var charging = true
        var installedAfter = 0  // how many checks answer "not installed" first
        var failures = 0        // how many sessions fail first
        var checks = 0
        var sessions = 0
        var sleepOff = false    // disabled sleep with Dial's marker, until a session recovers it
        var marker = true
    }

    @MainActor static func main() {
        let suite = "dial-keep-awake-\(getpid())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        func make(_ world: World, saved: Bool? = nil) -> KeepMacAwake {
            defaults.removePersistentDomain(forName: suite)
            if let saved { defaults.set(saved, forKey: KeepMacAwake.whileChargingKey) }
            return KeepMacAwake(defaults: defaults, onCharger: { world.charging },
                helperInstalled: { reply in world.checks += 1; reply(world.checks > world.installedAfter) },
                makeSession: { report in
                    world.sessions += 1
                    let mode = world.sessions <= world.failures ? "fail" : "ok"
                    return AwakeSession(helper: URL(fileURLWithPath: "/unused"), helperUID: getuid(), launch: { args in
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                        p.arguments = ["-c", helper, args[2], mode]
                        return p
                    }, report: report)
                }, readSleep: { (world.sleepOff && world.sessions == 0, world.marker) }, retryDelay: 0.3)
        }
        func wait(_ what: String, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(10)
            while !condition() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            precondition(condition(), what)
        }
        func pause(_ seconds: Double = 1) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var saved: Bool? { defaults.object(forKey: KeepMacAwake.whileChargingKey) as? Bool }

        // On by default at launch while charging; off when unplugged; on again when plugged in.
        let world = World(), control = make(world)
        control.startFollowingCharger()
        wait("not on at launch while charging") { control.active && control.enabled }
        world.charging = false; control.powerChanged()
        wait("still on after unplugging") { !control.active && !control.busy }
        precondition(!control.enabled && saved == true, "unplugging must not count as the user's choice")
        wait("no hint that it comes back") { control.message == KeepMacAwake.waitingMessage }
        world.charging = true; control.powerChanged()
        wait("not on again after plugging in") { control.active }

        // Unplugged and plugged back in while it is still stopping.
        world.charging = false; control.powerChanged()
        precondition(control.busy)
        world.charging = true; control.powerChanged()
        wait("lost the charger coming back during stop") { control.active && !control.busy && world.sessions == 3 }

        // Turned off by hand: stays off through replugging and the next launch.
        control.setEnabled(false)
        wait("did not turn off") { !control.active && !control.busy }
        world.charging = false; control.powerChanged(); pause(0.3)
        world.charging = true; control.powerChanged(); pause()
        precondition(!control.enabled && world.sessions == 3 && saved == false, "ignored the user turning it off")
        let next = World(), relaunched = make(next, saved: false)
        relaunched.startFollowingCharger(); pause()
        precondition(!relaunched.enabled && next.sessions == 0, "turned on although the user turned it off")

        // On battery: off at launch, but by hand it works until a charger has come and gone.
        let away = World(); away.charging = false
        let battery = make(away)
        battery.startFollowingCharger(); pause()
        precondition(!battery.enabled && away.sessions == 0, "turned itself on on battery")
        battery.setEnabled(true)
        wait("by hand on battery failed") { battery.active }
        battery.powerChanged(); pause()
        precondition(battery.active, "a switch turned on by hand on battery must stay on")
        away.charging = true; battery.powerChanged()
        away.charging = false; battery.powerChanged()
        wait("stayed on after the charger left") { !battery.active && !battery.busy }

        // Dial's own leftover is recovered on battery too, and the switch does not stay on.
        let crashed = World(); crashed.charging = false; crashed.sleepOff = true
        let recovery = make(crashed)
        recovery.startFollowingCharger()
        wait("leftover not recovered on battery") { crashed.sessions == 1 && !recovery.busy && !recovery.enabled }
        precondition(!recovery.sleepLeftOff && !recovery.active); pause()
        precondition(crashed.sessions == 1, "recovery repeated itself")
        // Someone else's disabled sleep is never touched.
        let foreign = World(); foreign.sleepOff = true; foreign.marker = false
        let refused = make(foreign)
        refused.startFollowingCharger(); pause()
        precondition(foreign.sessions == 0 && refused.sleepLeftOff && !refused.enabled)

        // Unplugged while the session is still starting.
        let racing = World(), race = make(racing)
        race.setEnabled(true)
        racing.charging = false; race.powerChanged()
        wait("stayed on after unplugging during start") { racing.sessions == 1 && !race.active && !race.busy }

        // A helper that is slow at login, then a session that fails once, still ends up on.
        let slow = World(); slow.installedAfter = 1; slow.failures = 1
        let late = make(slow)
        late.startFollowingCharger()
        wait("gave up after a slow helper and one failure") { late.active }

        // No helper: tries are limited, nothing is shown, and no password is asked for.
        let bare = World(); bare.installedAfter = .max
        let fresh = make(bare)
        fresh.startFollowingCharger(); pause(3)
        precondition(bare.checks == 4 && !fresh.enabled && fresh.message == "Off", "\(bare.checks) \(fresh.message)")

        for each in [control, relaunched, battery, race, late, fresh] where each.enabled {
            each.setEnabled(false)
            wait("cleanup") { !each.active && !each.busy }
        }
        print("KeepAwakeChargerTests passed")
    }
}
