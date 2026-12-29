import CoreLocation
import PingScopeCore
import PingScopeiOS

@MainActor
final class HistoryLocationService {
    var onStatusChange: ((String) -> Void)?
    var onAuthorizationChange: ((PingScopeIOSHistoryLocationAuthorization) -> Void)?

    let snapshotStore: PingScopeIOSHistoryLocationSnapshotStore
    private(set) var authorization: PingScopeIOSHistoryLocationAuthorization
    private var controller: HistoryLocationController?
    private var stateMachine: PingScopeIOSHistoryLocationStateMachine
    private var activationTask: Task<Void, Never>?
    private var fixRefreshTask: Task<Void, Never>?
    private var keepAliveEnabled = false
    private var taggingEnabled = false
    private var monitoringActive = false

    init(snapshotStore: PingScopeIOSHistoryLocationSnapshotStore = .init()) {
        self.snapshotStore = snapshotStore
        let authorization = PingScopeIOSHistoryLocationAuthorization.undetermined
        self.authorization = authorization
        self.stateMachine = PingScopeIOSHistoryLocationStateMachine(authorization: authorization)
        self.controller = nil
        handle(.authorizationChanged(authorization))
    }

    deinit {
        activationTask?.cancel()
        fixRefreshTask?.cancel()
    }

    func activate() {
        guard activationTask == nil, controller == nil else { return }
        activationTask = Task { [weak self] in
            // Core Location may synchronously wait on locationd here. Keep that
            // XPC wait off the main actor so scene creation cannot hit the watchdog.
            let status = await Task.detached {
                // This manager only reads the initial status. The controller
                // owns the main-thread manager that receives delegate events.
                CLLocationManager().authorizationStatus
            }.value
            guard let self else { return }
            activationTask = nil
            // An explicit permission request may have installed a controller
            // while discovery was pending. Its delegate owns subsequent updates.
            guard !Task.isCancelled, controller == nil else { return }
            applyDiscoveredAuthorization(status)
        }
    }

    private func ensureController() {
        guard controller == nil else { return }
        let controller = HistoryLocationController(snapshotStore: snapshotStore)
        controller.onAuthorizationChange = { [weak self] authorization in
            self?.handle(.authorizationChanged(authorization))
        }
        controller.onError = { [weak self] message in
            self?.onStatusChange?(message)
        }
        self.controller = controller
    }

    private func applyDiscoveredAuthorization(_ status: CLAuthorizationStatus) {
        let authorization = Self.authorization(from: status)
        if authorization == .whenInUse || authorization == .always {
            ensureController()
        }
        handle(.authorizationChanged(authorization))
    }

    private static func authorization(from status: CLAuthorizationStatus) -> PingScopeIOSHistoryLocationAuthorization {
        switch status {
        case .notDetermined: .undetermined
        case .restricted: .restricted
        case .denied: .denied
        case .authorizedWhenInUse: .whenInUse
        case .authorizedAlways: .always
        @unknown default: .denied
        }
    }

    func setState(keepAliveEnabled: Bool, taggingEnabled: Bool, monitoringActive: Bool) {
        self.keepAliveEnabled = keepAliveEnabled
        self.taggingEnabled = taggingEnabled
        self.monitoringActive = monitoringActive
        handle(.setState(
            keepAliveEnabled: keepAliveEnabled,
            taggingEnabled: taggingEnabled,
            monitoringActive: monitoringActive
        ))
    }

    func requestAlwaysAuthorization() {
        ensureController()
        handle(.requestKeepAliveAuthorization)
    }

    func requestWhenInUseAuthorization() {
        ensureController()
        handle(.requestTaggingAuthorization)
    }

    func statusText() -> String {
        guard keepAliveEnabled else { return "Disabled" }
        if authorization != .always {
            switch authorization {
            case .undetermined: return "Location permission not requested"
            case .denied: return "Location permission denied"
            case .restricted: return "Location access restricted"
            case .whenInUse: return "Allow Always Location in Settings"
            case .always: return "Allowed; starts while monitoring"
            }
        }
        return monitoringActive && controller?.isRunning == true
            ? "Running while monitoring"
            : "Allowed; starts while monitoring"
    }

    private func handle(_ event: PingScopeIOSHistoryLocationEvent) {
        let previousAuthorization = authorization
        let commands = stateMachine.handle(event)
        // An empty freshness tick changes no policy or authorization.
        // Avoid republishing the same tagging and status state every minute.
        if case .refreshFixIfNeeded = event, commands.isEmpty {
            return
        }
        let authorization = stateMachine.authorization
        self.authorization = authorization
        snapshotStore.updateTagging(
            enabled: taggingEnabled,
            authorized: authorization == .whenInUse || authorization == .always
        )
        let updatesActive = stateMachine.policy.updatesActive
        controller?.perform(commands, clearsFixOnStop: !updatesActive)
        snapshotStore.updateLocationUpdatesActive(updatesActive)
        updateFixRefreshTask()
        onStatusChange?(statusText())
        if authorization != previousAuthorization {
            onAuthorizationChange?(authorization)
        }
    }

    private func updateFixRefreshTask() {
        guard stateMachine.policy.updatesActive,
              stateMachine.policy.accuracy == .tagging else {
            fixRefreshTask?.cancel()
            fixRefreshTask = nil
            return
        }
        guard fixRefreshTask == nil else { return }
        fixRefreshTask = Task { [weak self] in
            // This checks cached age, not GPS, once per minute. The state
            // machine bounds reacquisition and leaves stale fixes excluded.
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.refreshFixIfNeeded()
            }
        }
    }

    private func refreshFixIfNeeded() {
        handle(.refreshFixIfNeeded(lastFixAt: snapshotStore.snapshot().fixTimestamp, now: Date()))
    }
}

@MainActor
private final class HistoryLocationController: NSObject, CLLocationManagerDelegate {
    var onAuthorizationChange: ((PingScopeIOSHistoryLocationAuthorization) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var isRunning = false
    private(set) var authorization = PingScopeIOSHistoryLocationAuthorization.undetermined

    private let manager = CLLocationManager()
    private let snapshotStore: PingScopeIOSHistoryLocationSnapshotStore
    private var configuredDistanceFilter: CLLocationDistance = kCLDistanceFilterNone
    private var restoreDistanceFilterAfterFreshFix = false

    init(snapshotStore: PingScopeIOSHistoryLocationSnapshotStore) {
        self.snapshotStore = snapshotStore
        super.init()
        manager.delegate = self
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = false
    }

    private static func authorization(from status: CLAuthorizationStatus) -> PingScopeIOSHistoryLocationAuthorization {
        switch status {
        case .notDetermined: .undetermined
        case .restricted: .restricted
        case .denied: .denied
        case .authorizedWhenInUse: .whenInUse
        case .authorizedAlways: .always
        @unknown default: .denied
        }
    }

    func perform(_ commands: [PingScopeIOSHistoryLocationCommand], clearsFixOnStop: Bool) {
        var endedUpdatesSession = false
        for command in commands {
            switch command {
            case .requestWhenInUseAuthorization:
                manager.requestWhenInUseAuthorization()
            case .requestAlwaysAuthorization:
                manager.requestAlwaysAuthorization()
            case let .configureAccuracy(accuracy):
                switch accuracy {
                case .tagging:
                    manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
                    applyConfiguredDistanceFilter(50)
                case .keepAlive:
                    manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
                    applyConfiguredDistanceFilter(1_000)
                }
            case let .setBackgroundUpdates(isEnabled):
                manager.allowsBackgroundLocationUpdates = isEnabled
                manager.showsBackgroundLocationIndicator = isEnabled
            case .startUpdatingLocation:
                let startsNewSession = snapshotStore.currentLocationUpdatesSessionStarted() == nil || endedUpdatesSession
                if startsNewSession {
                    snapshotStore.markLocationUpdatesSessionStarted(Date())
                    prepareFreshFixForNewSession()
                }
                isRunning = true
                manager.startUpdatingLocation()
            case .startMonitoringSignificantLocationChanges:
                let startsNewSession = snapshotStore.currentLocationUpdatesSessionStarted() == nil || endedUpdatesSession
                if startsNewSession {
                    snapshotStore.markLocationUpdatesSessionStarted(Date())
                    prepareFreshFixForNewSession()
                }
                isRunning = true
                manager.startMonitoringSignificantLocationChanges()
            case .stopUpdatingLocation:
                isRunning = false
                manager.stopUpdatingLocation()
                manager.stopMonitoringSignificantLocationChanges()
                if clearsFixOnStop {
                    // A fix from a stopped stream may be from another place by
                    // the next session; drop it so it cannot tag new samples.
                    // Accuracy reconfiguration stops+restarts while updates
                    // remain active and keeps the last confirmed fix.
                    snapshotStore.endLocationUpdatesSession()
                    restoreDistanceFilterAfterFreshFix = false
                    manager.distanceFilter = configuredDistanceFilter
                    endedUpdatesSession = true
                }
            }
        }
    }

    private func applyConfiguredDistanceFilter(_ distance: CLLocationDistance) {
        configuredDistanceFilter = distance
        // While a new session is waiting for its first fix, keep the manager
        // at kCLDistanceFilterNone; the restore path applies this configured
        // value once that fix arrives.
        if !restoreDistanceFilterAfterFreshFix {
            manager.distanceFilter = distance
        }
    }

    private func prepareFreshFixForNewSession() {
        // A new session clears the stored fix; with the normal distance filter
        // Core Location may deliver nothing while stationary. Start the new
        // session with no distance filter so the first current fix arrives,
        // then restore the configured filter after accepting that fix.
        if manager.distanceFilter != kCLDistanceFilterNone {
            manager.distanceFilter = kCLDistanceFilterNone
            restoreDistanceFilterAfterFreshFix = true
        } else {
            restoreDistanceFilterAfterFreshFix = false
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            authorization = Self.authorization(from: status)
            onAuthorizationChange?(authorization)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let sessionStart = snapshotStore.currentLocationUpdatesSessionStarted() else { return }
        let rawCandidates = locations.map { location in
            PingScopeIOSHistoryLocationFixCandidate(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                horizontalAccuracy: location.horizontalAccuracy,
                timestamp: location.timestamp
            )
        }
        guard snapshotStore.acceptLocationCandidates(rawCandidates, sessionStartedAt: sessionStart) else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  self.restoreDistanceFilterAfterFreshFix,
                  self.snapshotStore.currentLocationUpdatesSessionStarted() == sessionStart else {
                return
            }
            self.restoreDistanceFilterAfterFreshFix = false
            self.manager.distanceFilter = self.configuredDistanceFilter
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let message = error.localizedDescription
        let errorRevision = snapshotStore.currentFixUpdateRevision()
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Compare delivery revisions, not CoreLocation measurement times:
            // a valid fix delivered after this error callback must survive it.
            if self.snapshotStore.clearFix(ifRevision: errorRevision),
               self.isRunning, !self.restoreDistanceFilterAfterFreshFix {
                // An acquisition error invalidates the delivered fix, but the
                // distance filter still measures from the old location; rearm
                // fresh-fix mode so a replacement can arrive while stationary.
                self.manager.distanceFilter = kCLDistanceFilterNone
                self.restoreDistanceFilterAfterFreshFix = true
            }
            self.onError?("Location keep alive error: \(message)")
        }
    }
}
