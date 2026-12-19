import CoreLocation
import Foundation
import Network
import UIKit

/// Logs device conditions that explain location gaps (app state, permission, power, network).
/// Logging only. Nothing here changes presence behavior.
final class PresenceEnvironmentMonitor: @unchecked Sendable {
    static let shared = PresenceEnvironmentMonitor()

    private let lock = NSLock()
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.barfest.network-monitor", qos: .utility)
    private var started = false
    private var sessionLogged = false
    private var lastAppState: String?
    private var lastAuthorization: CLAuthorizationStatus?
    private var lastPrecise: Bool?
    private var lastLowPower: Bool?
    private var lastNetworkUp: Bool?
    private var observers: [NSObjectProtocol] = []

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    func start() {
        let shouldStart: Bool = locked {
            if self.started { return false }
            self.started = true
            self.lastLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            return true
        }
        guard shouldStart else { return }

        let center = NotificationCenter.default
        let background = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.appStateChanged("background")
        }
        let foreground = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.appStateChanged("foreground")
        }
        let power = center.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.lowPowerChanged()
        }
        locked {
            self.observers = [background, foreground, power]
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.networkChanged(path)
        }
        pathMonitor.start(queue: pathQueue)
    }

    /// One line per process with the conditions that decide whether background GPS can run.
    func logSessionStart(manager: CLLocationManager) {
        let first: Bool = locked {
            if self.sessionLogged { return false }
            self.sessionLogged = true
            return true
        }
        guard first else { return }
        let status = manager.authorizationStatus
        let precise = manager.accuracyAuthorization == .fullAccuracy
        locked {
            self.lastAuthorization = status
            self.lastPrecise = precise
        }
        DispatchQueue.main.async {
            let info = Bundle.main.infoDictionary
            let version = info?["CFBundleShortVersionString"] as? String ?? "?"
            let build = info?["CFBundleVersion"] as? String ?? "?"
            let ios = UIDevice.current.systemVersion
            let state = Self.appStateText(UIApplication.shared.applicationState)
            let refresh = Self.backgroundRefreshText(UIApplication.shared.backgroundRefreshStatus)
            let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            DiagnosticLog.log(
                category: "location",
                message: "session start: app=\(version) (\(build)) iOS=\(ios) state=\(state) auth=\(Self.authorizationText(status)) precise=\(precise ? "on" : "off") backgroundRefresh=\(refresh) lowPower=\(lowPower ? "on" : "off")"
            )
        }
    }

    /// Called from the engine's authorization callback. The first call only records a baseline.
    func noteAuthorization(_ status: CLAuthorizationStatus, precise: Bool) {
        let changes: (auth: String?, precise: String?) = locked {
            defer {
                self.lastAuthorization = status
                self.lastPrecise = precise
            }
            var authLine: String?
            var preciseLine: String?
            if let previous = self.lastAuthorization, previous != status {
                authLine = "location authorization \(Self.authorizationText(previous)) -> \(Self.authorizationText(status))"
            }
            if let previous = self.lastPrecise, previous != precise {
                preciseLine = "precise location \(precise ? "on" : "off")"
            }
            return (authLine, preciseLine)
        }
        if let line = changes.auth { log(line, level: "warn") }
        if let line = changes.precise { log(line, level: precise ? "info" : "warn") }
    }

    private func appStateChanged(_ state: String) {
        let changed: Bool = locked {
            if self.lastAppState == state { return false }
            self.lastAppState = state
            return true
        }
        guard changed else { return }
        log("app state \(state)")
        guard state == "background" else { return }
        VenueLiveLocationEngine.shared.logPresenceState(prune: false)
        // Queued after the log lines above, so they are part of this flush.
        DispatchQueue.main.async {
            DiagnosticLog.shared.flushToDisk()
        }
    }

    private func lowPowerChanged() {
        let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        let changed: Bool = locked {
            if self.lastLowPower == enabled { return false }
            self.lastLowPower = enabled
            return true
        }
        guard changed else { return }
        log("low power mode \(enabled ? "on" : "off")", level: enabled ? "warn" : "info")
    }

    private func networkChanged(_ path: NWPath) {
        let up = path.status == .satisfied
        let changed: Bool = locked {
            defer { self.lastNetworkUp = up }
            guard let previous = self.lastNetworkUp else { return false }
            return previous != up
        }
        guard changed else { return }
        if up {
            let kind: String
            if path.usesInterfaceType(.wifi) {
                kind = "wifi"
            } else if path.usesInterfaceType(.cellular) {
                kind = "cellular"
            } else {
                kind = "other"
            }
            log("network up (\(kind))")
        } else {
            log("network down", level: "warn")
        }
    }

    private func log(_ message: String, level: String = "info") {
        DiagnosticLog.log(category: "location", message: message, level: level)
    }

    private static func authorizationText(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedAlways: return "always"
        case .authorizedWhenInUse: return "while-using"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "not-determined"
        @unknown default: return "unknown"
        }
    }

    private static func appStateText(_ state: UIApplication.State) -> String {
        switch state {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    private static func backgroundRefreshText(_ status: UIBackgroundRefreshStatus) -> String {
        switch status {
        case .available: return "on"
        case .denied: return "off"
        case .restricted: return "restricted"
        @unknown default: return "unknown"
        }
    }
}
