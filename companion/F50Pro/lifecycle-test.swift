import Foundation

@main struct LifecycleTest {
    @MainActor static func main() {
        // 1. Stays alive while connected
        var clock = Date(timeIntervalSince1970: 1000)
        var connected = true
        var terminated = 0
        let c1 = DisconnectAutoExitController(
            timeoutSeconds: 30.0,
            pollInterval: 0,
            now: { clock },
            isConnected: { connected },
            onTerminate: { terminated += 1 }
        )
        c1.evaluate()
        clock = clock.addingTimeInterval(120)
        c1.evaluate()
        precondition(terminated == 0, "must not terminate while connected")
        precondition(c1.disconnectedSince == nil, "disconnectedSince must remain nil while connected")

        // 2. Reconnect before 30s cancels exit and resets timer
        connected = false
        c1.evaluate()
        precondition(c1.disconnectedSince == clock, "should start countdown on disconnect")
        clock = clock.addingTimeInterval(20)
        c1.evaluate()
        precondition(terminated == 0, "must not terminate at 20s")
        connected = true
        c1.evaluate()
        precondition(c1.disconnectedSince == nil, "reconnect must clear countdown")
        connected = false
        c1.evaluate()
        clock = clock.addingTimeInterval(29.9)
        c1.evaluate()
        precondition(terminated == 0, "must not terminate at 29.9s after fresh disconnect")

        // 3. Continuous disconnect >= 30s invokes onTerminate exactly once
        clock = clock.addingTimeInterval(0.2)
        c1.evaluate()
        precondition(terminated == 1, "must terminate once disconnect reaches 30s")
        clock = clock.addingTimeInterval(60)
        c1.evaluate()
        precondition(terminated == 1, "onTerminate must only fire once")

        // 4. handleSystemWake resets the 30s deadline
        var wakeClock = Date(timeIntervalSince1970: 2000)
        let wakeConnected = false
        var wakeTerminated = 0
        let c2 = DisconnectAutoExitController(
            timeoutSeconds: 30.0,
            pollInterval: 0,
            now: { wakeClock },
            isConnected: { wakeConnected },
            onTerminate: { wakeTerminated += 1 }
        )
        c2.evaluate()
        wakeClock = wakeClock.addingTimeInterval(25)
        c2.handleSystemWake()
        wakeClock = wakeClock.addingTimeInterval(20)
        c2.evaluate()
        precondition(wakeTerminated == 0, "wake must reset 30s grace period")
        wakeClock = wakeClock.addingTimeInterval(11)
        c2.evaluate()
        precondition(wakeTerminated == 1, "must terminate 30s after wake if still disconnected")

        // 5. LaunchdEventConsumer skips XPC registration when flag is absent
        let didRegister = LaunchdEventConsumer.registerIfLaunchedByLaunchd(arguments: ["F50Pro"]) {}
        precondition(!didRegister, "must not register launchd XPC stream without --launchd-usb-event")

        print("5 lifecycle checks passed")
    }
}
