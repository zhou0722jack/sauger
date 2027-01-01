"""Pinned CellUse adapter for an already-running, manually enabled reflector.

Never load VPN preferences. Verify reflection to our own ephemeral socket before
starting discovery. Both Pair Verify and remote open also pin the OS route.
"""


def replace_once(text, needle, value):
    if text.count(needle) != 1:
        raise ValueError("Unexpected upstream DeviceHub API: " + needle[:48])
    return text.replace(needle, value)


def section(text, start, end, replacement):
    first = text.index(start)
    last = text.index(end, first)
    return text[:first] + replacement + text[last:]


def adapt_connection(raw):
    text = raw.decode().replace("import CellUseTunnel\n", "")
    text = section(text, "/// Owns the embedded tunnel", "@MainActor public final class", """
/// Sauger adaptation: passive, verified route. No VPN ownership.
public enum SaugerConnectionStage: String, Sendable {
    case route, storage, pairing, saved, discovery, verification, transport
    case services, developer, display, firstFrame, touch, ready, streamEnded, secureFailure
    case notPrepared, incompleteServices, preparationUnknown
    case input, orientation, keyboard, displayInfo, screenshot
}

// The terminal callback may precede both stream endings. Snapshot it before
// DeviceHub maps native errors, without a second reader of the event stream.
private final class SaugerFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var terminal: NativeSessionFailure?
    private var verification: NativeSessionFailure?
    func record(_ failure: NativeSessionFailure) {
        lock.withLock { if terminal == nil { terminal = failure } }
    }
    func verify(_ failure: NativeSessionFailure?) {
        lock.withLock { verification = failure }
    }
    func snapshot(discovering: Bool) -> NativeSessionFailure? {
        lock.withLock { terminal ?? (discovering ? verification : nil) }
    }
}

""")
    text = section(text, "        public let providerBundleIdentifier", "    private let driver:", """
        public let pairingService: String
        public init(appName: String, pairingService: String) {
            self.appName = appName
            self.pairingService = pairingService
        }
    }

    public static func hasExternalRoute() -> Bool { ExistingLocalRoute.current() != nil }
    public var stage: SaugerConnectionStage { driver.stage }
    public var onStage: ((SaugerConnectionStage) -> Void)? {
        get { driver.onStage }
        set { driver.onStage = newValue }
    }
    public var verifiedRoute: Bool { driver.routeReady && !driver.framesEnded }
    public var authenticated: Bool { driver.authenticated }
    public var nativeFailure: NativeSessionFailure? {
        driver.failures.snapshot(discovering:driver.discovering)
    }
    public var hubFailure: DeviceHubError? { driver.hubFailure }
    public var timedOut: Bool { driver.timedOut }
    public func saugerCommand(_ command: DeviceCommand) async throws {
        guard state.isReady, driver.runtime?.active != true, let session = driver.session,
              driver.routeReady, driver.authenticated, driver.acceptsInput else {
            throw PhoneSetupIssue.inputUnavailable
        }
        try await session.command(command)
    }

""")
    text = section(text, "                diagnostics: DiagnosticRecorder?", "        let transport =", """
                persistence: PairingPersistenceClient? = nil,
                diagnostics: DiagnosticRecorder? = nil) throws {
        guard !configuration.appName.isEmpty, !configuration.pairingService.isEmpty else { throw PhoneSetupIssue.failed }
        let route = try ConnectionRoute(mode:.skyPhone, peer:ExistingLocalRoute.peer)
        let recorder = try diagnostics ?? ConnectionDiagnostics.makeRecorder()
        let gate = SaugerRouteGate()
        let routing = RouteDiagnostics(mode:route.mode)
        let failures = SaugerFailures()
        var native = RoutedNativeClient.wrap(nativeSessions, route:route,
            diagnostics:routing, check:{ candidate in
                guard gate.valid else { return .unavailable }
                return VPNRouteCheck.status(for:candidate)
            })
        native.saugerFailure = { failures.record($0) }
        native.saugerVerification = { failures.verify($0) }
""")
    text = replace_once(text, "let persistence = PairingPersistenceClient.live", "let persistence = persistence ?? PairingPersistenceClient.live")
    text = section(text, "        driver = NativeConnectionDriver", "        setup = ", "        driver = NativeConnectionDriver(client:client, gate:gate, routing:routing, failures:failures)\n")
    text = section(text, "    private let tunnel:", "    private var discovery:", """
    private let gate: SaugerRouteGate
    private let routing: RouteDiagnostics
    let failures: SaugerFailures
    var discovering = false
    var hubFailure: DeviceHubError?
    var timedOut = false
    var routeReady: Bool { gate.valid }
    var acceptsInput: Bool { servicesReady && inputReady && !framesEnded }
    private var servicesReady = false
    private var direction: ScreenOrientation?
    var authenticated = false
    private(set) var framesEnded = false
    private var monitor: Task<Void, Never>?
    private var frameEnd: Task<Void, Never>?
    var onStage: ((SaugerConnectionStage) -> Void)?
    var stage: SaugerConnectionStage = .route {
        didSet { if oldValue != stage { onStage?(stage) } }
    }
""")
    text = section(text, "    init(client: DeviceHubClient", "        discovery = Task", """
    init(client:DeviceHubClient, gate:SaugerRouteGate, routing:RouteDiagnostics, failures:SaugerFailures) {
        self.client = client
        self.failures = failures
        self.gate = gate
        self.routing = routing
    }

    // PhoneConnectionDriver's protocol name is inherited. No tunnel is started.
    func startTunnel() async throws {
        stage = .route
        let generation = token
        guard let verified = await ExistingLocalRoute.verify(), verified == ExistingLocalRoute.current(),
              generation == token, !Task.isCancelled else { throw PhoneSetupIssue.tunnel }
        gate.pin(verified)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(400)) } catch { return }
                guard let self, self.token == generation else { return }
                if !self.routeReady {
                    self.gate.pin(nil)
                    self.onEvent?(.ended(.tunnel))
                    return
                }
            }
        }
    }

    private func discover(_ generation: UUID) {
""")
    text = replace_once(text, "        do { return try await client.pairedDevices()", "        stage = .storage\n        do { return try await client.pairedDevices()")
    text = replace_once(text, "        let lifetime = PairingLifetime()", "        guard routeReady else { throw PhoneSetupIssue.tunnel }\n        stage = .pairing\n        let lifetime = PairingLifetime()")
    text = replace_once(text, "            catch { throw Self.issue(error) }", """            catch let failure as PairSetupFailure {
                if failure.needsSaveRecovery { throw failure }
                throw PhoneSetupIssue.pairing
            } catch { throw Self.issue(error) }""")
    text = section(text, "        let device = try await withTaskCancellationHandler", "        return device\n", """
        let device: PhonePairedDevice
        do {
            device = try await withTaskCancellationHandler(operation:{ try await pairing.value },onCancel:{ pairing.cancel() })
        } catch is PairSetupFailure {
            stage = .storage
            throw PhoneSetupIssue.failed
        } catch is CancellationError {
            try Task.checkCancellation()
            throw PhoneSetupIssue.pairing
        }
        try Task.checkCancellation()
        guard !lifetime.expired, !pairing.isCancelled else { throw PhoneSetupIssue.pairing }
        let saved = try await savedDevices()
        guard saved.count == 1, saved.first?.id == device.id else { throw PhoneSetupIssue.invalidSelection }
        stage = .saved
""")
    text = replace_once(text, "        let deadline = ContinuousClock.now.advanced(by: .seconds(20))",
                        """        // A Settings PIN exchange can finish before the user returns.
        // Do not spend discovery's time budget while the app is inactive.
        if stage == .saved {
            let returning = ContinuousClock.now.advanced(by:.seconds(20))
            while UIApplication.shared.applicationState != .active {
                try Task.checkCancellation()
                guard routeReady else { throw PhoneSetupIssue.tunnel }
                guard UIApplication.shared.isProtectedDataAvailable, ContinuousClock.now < returning else {
                    throw PhoneSetupIssue.unlockPhone
                }
                try await Task.sleep(for:.milliseconds(100))
            }
            guard UIApplication.shared.isProtectedDataAvailable else { throw PhoneSetupIssue.unlockPhone }
        }
        stage = .discovery
        discovering = true
        // Start a fresh Bonjour browser only once a target has been saved.
        discover(generation)
        let deadline = ContinuousClock.now.advanced(by:.seconds(10))""")
    text = replace_once(text, "            guard ContinuousClock.now < deadline", """            guard routeReady else { throw PhoneSetupIssue.tunnel }
            if await routing.wasRejected(deviceID) {
                stage = .verification
                throw PhoneSetupIssue.pairing
            }
            let expired = ContinuousClock.now >= deadline
            if expired { timedOut = true }
            guard !expired""")
    text = replace_once(text, "        let opened: DeviceSession", "        guard routeReady else { throw PhoneSetupIssue.tunnel }\n        discovering = false\n        stage = .verification\n        let opened: DeviceSession")
    text = replace_once(text, "        do { opened = try await client.connect(DeviceID(rawValue: deviceID)) }\n        catch { throw Self.issue(error) }",
                        """        do { opened = try await client.connect(DeviceID(rawValue: deviceID)) }
        catch { hubFailure = error as? DeviceHubError; throw Self.issue(error) }""")
    text = replace_once(text, "self.inputReady = readiness == .ready",
                        "self.inputReady = self.servicesReady && readiness == .ready")
    text = replace_once(text, "                    case .hidReadinessChanged", """
                    case .phaseChanged(let phase):
                        switch phase {
                        case .locating: self.stage = .discovery
                        case .verifyingPairing: self.stage = .verification
                        case .openingTunnel: self.stage = .transport
                        case .discoveringServices: self.stage = .services
                        case .preparingDeveloperServices:
                            // DeviceHub only emits this after authenticated RSD identity checks.
                            self.authenticated = true
                            self.stage = .developer
                        case .startingDisplay:
                            // OpeningInput follows the native preparation gate.
                            self.servicesReady = self.authenticated
                            self.stage = .display
                        case .capturingScreenshot: self.stage = .screenshot
                        case .ready:
                            if self.stage == .screenshot || self.stage == .display { self.stage = .firstFrame }
                        }
                    case .hidReadinessChanged""")
    text = replace_once(text, "                        emit?(.ended(error.map { Self.issue($0) } ?? .connectionLost)); return",
                        """                        self.servicesReady = false
                        self.recordFailure(error)
                        emit?(.ended(error.map { Self.issue($0) } ?? .connectionLost)); return""")
    text = replace_once(text, "            } catch { if !Task.isCancelled { emit?(.ended(Self.issue(error))) } }", """
            } catch {
                guard !Task.isCancelled, let self, self.token == generation else { return }
                self.servicesReady = false
                self.recordFailure(error as? DeviceHubError)
                emit?(.ended(Self.issue(error)))
            }""")
    text = replace_once(text, "                if !Task.isCancelled { emit?(.ended(.connectionLost)) }",
                        """                if !Task.isCancelled, self?.token == generation {
                    self?.stage = .streamEnded
                    emit?(.ended(.connectionLost))
                }""")
    text = section(text, "                let capturedAt =", "    func close() async", """
                guard self.routeReady else { emit?(.ended(.tunnel)); return }
                let direction = frame.metadata.orientation
                let native = frame.metadata.pixelSize
                let oriented = direction.orientedSize(for:native)
                let supported = direction == .portrait || direction == .landscapeLeft || direction == .landscapeRight
                guard supported, native.width > 0, native.height > native.width,
                      frame.image.width == oriented.width, frame.image.height == oriented.height,
                      self.direction == nil || self.direction == direction else {
                    self.servicesReady = false
                    emit?(.ended(.portraitRequired)); return
                }
                let capturedAt = ProcessInfo.processInfo.systemUptime - Date().timeIntervalSince(frame.metadata.receivedAt)
                guard self.authenticated, self.servicesReady else { continue }
                self.direction = direction
                self.stage = self.inputReady ? .ready : .touch
                self.onFrame?(frame)
                // This legacy setup bit gates geometry readiness. Actual
                // direction travels unchanged on the authenticated frame.
                emit?(.frame(capturedAt:capturedAt, portrait:supported))
                self.runtime?.receive(frame, inputReady:self.inputReady)
            }
            guard !Task.isCancelled, let self, self.token == generation else { return }
            // Pixels and lifecycle are independent relays. Disable input now,
            // but allow the ordered terminal error to win over pixel EOF.
            self.framesEnded = true
            self.frameEnd = Task { [weak self] in
                do { try await Task.sleep(for:.milliseconds(350)) } catch { return }
                guard let self, self.token == generation else { return }
                self.stage = .streamEnded
                emit?(.ended(.connectionLost))
            }
        }
    }

    private func recordFailure(_ error: DeviceHubError?) {
        hubFailure = error
        switch error {
        case .developerImageUnavailable: stage = .notPrepared
        case .developerImageIncompatible: stage = .incompleteServices
        case .secureConnectionFailed where stage == .verification: stage = .secureFailure
        case .secureConnectionFailed where stage == .developer,
             .unsupportedProtocolVersion where stage == .developer: stage = .preparationUnknown
        case nil: stage = .streamEnded
        default: break
        }
    }

""")
    text = replace_once(text, "        tunnel.disconnect()", "")
    text = replace_once(text, "        token = UUID()\n", """        token = UUID()
        gate.pin(nil)
        frameEnd?.cancel(); frameEnd = nil
        monitor?.cancel(); monitor = nil
        authenticated = false; framesEnded = false; servicesReady = false; direction = nil
""")
    text = replace_once(text, "        case .connectionLost, .secureConnectionFailed: return .connectionLost",
                        "        case .connectionLost: return .connectionLost\n        case .secureConnectionFailed: return .failed")
    return text.encode()


def route_source(raw):
    text = raw.decode()
    text = section(text, "    static func activeTunnels()", "    struct Route:", '    static let peer = "10.7.0.1"\n\n')
    text = text.replace("TunnelConfiguration.standard.deviceAddress", "ExistingLocalRoute.peer")
    text = text.replace("enum ExistingLocalRoute {", "// Sauger adaptation: read-only reflection probe.\nenum ExistingLocalRoute {")
    return (text + """
#if os(iOS)
final class SaugerRouteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var route: ExistingLocalRoute.Route?
    func pin(_ value: ExistingLocalRoute.Route?) {
        lock.lock(); defer { lock.unlock() }
        route = value
    }
    var valid: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let route else { return false }
        return route == ExistingLocalRoute.current()
    }
}
#endif
""").encode()
