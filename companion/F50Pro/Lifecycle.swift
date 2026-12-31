import Foundation
import IOKit
import IOKit.usb
import XPC
import os

struct F50USBID: Equatable {
    let vendor: Int
    let product: Int
}

enum F50USBDetector {
    /// Slot B OpenWrt (0x1d6b:0x0104) and Slot A Android (0x19d2:0x1354).
    static let matchTargets: [F50USBID] = [
        F50USBID(vendor: 0x1d6b, product: 0x0104),
        F50USBID(vendor: 0x19d2, product: 0x1354),
    ]

    static func matchingDictionary(for target: F50USBID) -> CFMutableDictionary? {
        guard let dict = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else {
            return nil
        }
        dict["idVendor"] = target.vendor
        dict["idProduct"] = target.product
        return dict
    }

    static func isUsbDevicePresent() -> Bool {
        for target in matchTargets {
            guard let dict = matchingDictionary(for: target) else { continue }
            var iter: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, dict, &iter)
            guard kr == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iter) }
            let service = IOIteratorNext(iter)
            if service != 0 {
                IOObjectRelease(service)
                return true
            }
        }
        return false
    }
}

final class F50USBMonitor {
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private let onEvent: @MainActor () -> Void

    init(onEvent: @escaping @MainActor () -> Void) {
        self.onEvent = onEvent
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)

        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iterator in
            guard let refcon else { return }
            let monitor = Unmanaged<F50USBMonitor>.fromOpaque(refcon).takeUnretainedValue()
            F50USBMonitor.drain(iterator)
            Task { @MainActor in monitor.onEvent() }
        }

        for target in F50USBDetector.matchTargets {
            for type in [kIOFirstMatchNotification, kIOTerminatedNotification] {
                guard let dict = F50USBDetector.matchingDictionary(for: target) else { continue }
                var iter: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(port, type, dict, callback, context, &iter)
                if kr == KERN_SUCCESS {
                    Self.drain(iter)
                    iterators.append(iter)
                }
            }
        }
    }

    private static func drain(_ iterator: io_iterator_t) {
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            IOObjectRelease(service)
        }
    }

    deinit {
        for iter in iterators {
            IOObjectRelease(iter)
        }
        iterators.removeAll()
        if let port {
            IONotificationPortDestroy(port)
        }
    }
}

@MainActor final class DisconnectAutoExitController {
    private let logger = Logger(subsystem: "org.f50pro.Companion", category: "Lifecycle")
    let timeoutSeconds: TimeInterval
    private let pollInterval: TimeInterval
    private let now: () -> Date
    private let isConnected: () -> Bool
    private let onTerminate: () -> Void

    private(set) var disconnectedSince: Date?
    private(set) var didTerminate = false
    private var timer: Timer?

    init(
        timeoutSeconds: TimeInterval = 30.0,
        pollInterval: TimeInterval = 0.5,
        now: @escaping () -> Date = Date.init,
        isConnected: @escaping () -> Bool,
        onTerminate: @escaping () -> Void
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.pollInterval = pollInterval
        self.now = now
        self.isConnected = isConnected
        self.onTerminate = onTerminate
    }

    func evaluate() {
        guard !didTerminate else { return }
        if isConnected() {
            if disconnectedSince != nil {
                logger.info("F50 reconnected; cancelled disconnect auto-exit countdown")
            }
            disconnectedSince = nil
            stopTimer()
            return
        }

        let current = now()
        if disconnectedSince == nil {
            disconnectedSince = current
            logger.info("F50 disconnected; starting \(self.timeoutSeconds, privacy: .public)s auto-exit countdown")
            ensureTimer()
            return
        }

        let elapsed = current.timeIntervalSince(disconnectedSince!)
        if elapsed >= timeoutSeconds {
            didTerminate = true
            stopTimer()
            logger.notice("F50 remained disconnected for \(elapsed, privacy: .public)s; terminating companion")
            onTerminate()
        } else {
            ensureTimer()
        }
    }

    func handleSystemWake() {
        guard !didTerminate else { return }
        if isConnected() {
            disconnectedSince = nil
            stopTimer()
        } else if disconnectedSince != nil {
            disconnectedSince = now()
            logger.info("System woke while F50 disconnected; reset \(self.timeoutSeconds, privacy: .public)s auto-exit countdown")
            ensureTimer()
        }
    }

    func stop() {
        stopTimer()
        disconnectedSince = nil
    }

    private func ensureTimer() {
        guard timer == nil, pollInterval > 0 else { return }
        let t = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
        t.tolerance = min(0.25, pollInterval * 0.25)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

enum LaunchdEventConsumer {
    static let launchFlag = "--launchd-usb-event"
    private static var registered = false

    @discardableResult
    static func registerIfLaunchedByLaunchd(
        arguments: [String] = CommandLine.arguments,
        onUsbEvent: @escaping @MainActor () -> Void
    ) -> Bool {
        guard arguments.contains(launchFlag) else { return false }
        guard !registered else { return true }
        registered = true
        xpc_set_event_stream_handler("com.apple.iokit.matching", .main) { _ in
            Task { @MainActor in onUsbEvent() }
        }
        return true
    }
}
