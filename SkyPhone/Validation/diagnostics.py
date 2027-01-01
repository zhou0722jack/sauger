"""Instrument only a separate copy of the pinned PNG probe and DeviceHubKit.

Keep the original typed error mapping and its authorization decisions. The
connection gets a bounded, synchronous snapshot before those mappings discard
the reason. No additional stream reader, process-global state, or raw payload.
"""
from pathlib import Path
import shutil


def prepare(hub, dest, replace):
    for name in ("Packages/DeviceHubKit", "Sources/DeviceHubLive"):
        shutil.copytree(hub / name, dest / name, ignore=shutil.ignore_patterns(".build", ".swiftpm"))
    crate = dest / "Rust/DeviceHubFFI"
    with (crate / "src/lib.rs").open("a") as out:
        out.write('\n/// Session-scoped, read-only display inspection.\n#[unsafe(no_mangle)]\npub extern "C" fn sauger_diagnostics_version() -> u32 { 5 }\n')
    with (crate / "include/device_hub_ffi.h").open("a") as out:
        out.write("uint32_t sauger_diagnostics_version(void);\n")
    instrument_check(crate, dest / "Sources/DeviceHubLive", replace)
    instrument_probe(crate / "src", replace)
    instrument_transport(dest / "Packages/DeviceHubKit/Sources/DeviceHubTransport",
                         dest / "Sources/DeviceHubLive", replace)


def instrument_check(crate, live, replace):
    # A separate start entry point reuses the retained callback context and
    # the original ABI. Free joins the worker before Swift releases the token.
    header = crate / "include/device_hub_ffi.h"
    start = "DhStatus dh_session_start(DhSession *session, DhError **out_error);"
    replace(header, start, start + """
DhStatus sauger_session_start_check(DhSession *session, uint32_t (*pulse)(void *),
                                    void *context, DhError **out_error);""")
    with (crate / "src/lib.rs").open("a") as f:
        f.write("""
/// Starts a one-shot, read-only PNG inspection.
/// # Safety
/// The caller serializes start/free and retains the callback and its context
/// until session free returns. The callback cannot reenter the session.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sauger_session_start_check(
    session: *mut DhSession, pulse: Option<extern "C" fn(*mut std::ffi::c_void) -> u32>,
    context: *mut std::ffi::c_void, out_error: *mut *mut DhError,
) -> DhStatus {
    run_fallible(out_error, || {
        let (Some(session), Some(pulse), false) = (unsafe { session.as_ref() }, pulse, context.is_null())
        else { return Err(BoundaryError::invalid_argument("Missing inspection callback.")); };
        session.inner.start_with(Some((pulse, context as usize))).map_err(Into::into)
    })
}
""")
    session = crate / "src/session.rs"
    replace(session, "enum StartCommand {\n    Start,", """pub(crate) type CheckPulse = (extern "C" fn(*mut std::ffi::c_void) -> u32, usize);
enum StartCommand {
    Start(Option<CheckPulse>),""")
    replace(session, "pub(crate) struct ControlGate {", """pub(crate) struct ControlGate {
    pub(crate) check: Option<CheckPulse>,""")
    for prefix in ("let mut gate = ", "let control_gate = "):
        replace(session, prefix + "ControlGate {", prefix + "ControlGate {\n            check: None,")
    replace(session, "    pub(crate) fn start(&self) -> Result<(), PublicFailure> {", """
    pub(crate) fn start(&self) -> Result<(), PublicFailure> { self.start_with(None) }
    pub(crate) fn start_with(&self, check: Option<CheckPulse>) -> Result<(), PublicFailure> {""")
    replace(session, "self.start.send(StartCommand::Start)", "self.start.send(StartCommand::Start(check))")
    replace(session, "            Err(STATE_RUNNING) => Ok(()),", "            Err(STATE_RUNNING) if check.is_none() => Ok(()),")
    replace(session, """    if !matches!(start.recv(), Ok(StartCommand::Start)) {
        return;
    }""", """    let Ok(StartCommand::Start(check)) = start.recv() else { return; };
    let mut controls = controls;
    if check.is_some() && !matches!(&operation, Operation::Remote(op)
        if matches!(op.mode, crate::model::RemoteMode::ScreenshotProbe)) { return; }
    controls.check = check;""")
    probe = crate / "src/protocol.rs"
    # The only caller is below Pair Verify, RSD identity and preparation.
    # Keep the control gate disabled for the entire lifetime of the check.
    replace(probe, "            run_png_input_probe(&readiness,", """            if let Some((pulse, context)) = controls.check {
                let mut cancel = cancellation;
                if *cancel.borrow() { return Ok(()); }
                return tokio::select! {
                    biased;
                    _ = cancel.changed() => Ok(()),
                    result = tokio::time::timeout(Duration::from_secs(15), display_info::check(
                        &readiness, &mut adapter, &mut handshake, &emitter,
                        || pulse(context as *mut std::ffi::c_void))) =>
                        result.unwrap_or_else(|_| Err(PublicFailure::new("display_check_expired",
                            "display_selection", false, "Display check expired.").timed_out())),
                };
            }
            run_png_input_probe(&readiness,""")
    factory = live / "DeviceHubNativeSessionClient.swift"
    replace(factory, "static func deviceHubLive(probeScreenshots: Bool = false) throws -> Self {",
            "static func deviceHubLive(probeScreenshots: Bool = false, displayCheck: (@Sendable () -> UInt32)? = nil) throws -> Self {")
    replace(factory, "environment: .live, probeScreenshots: probeScreenshots",
            "environment: .live, probeScreenshots: probeScreenshots, displayCheck: displayCheck")
    replace(factory, "    private let probeScreenshots: Bool", """    private let displayCheck: (@Sendable () -> UInt32)?
    private let probeScreenshots: Bool""")
    replace(factory, "init(environment: Environment, probeScreenshots: Bool = false) throws {", """init(environment: Environment, probeScreenshots: Bool = false,
         displayCheck: (@Sendable () -> UInt32)? = nil) throws {
        self.displayCheck = displayCheck""")
    replace(factory, "        let context = DeviceHubNativeCallbackContext(\n            generation: creation.generation,",
            """        let pulse: (@Sendable () -> UInt32)?
        if case .screenshotProbe = creation { pulse = displayCheck } else { pulse = nil }
        let context = DeviceHubNativeCallbackContext(
            displayCheck: pulse, generation: creation.generation,""")
    callback = live / "DeviceHubNativeCallbackContext.swift"
    replace(callback, "    private let generation: SessionGeneration", """    let displayCheck: (@Sendable () -> UInt32)?
    private let generation: SessionGeneration""")
    replace(callback, "    init(\n        generation: SessionGeneration,", """    init(
        displayCheck: (@Sendable () -> UInt32)? = nil,
        generation: SessionGeneration,""")
    replace(callback, "        self.generation = generation", """        self.displayCheck = displayCheck
        self.generation = generation""")
    executor = live / "DeviceHubNativeSessionExecutor.swift"
    replace(executor, """        try await call { [functions] handle, error in
            functions.sessionStart(handle, error)""", """        try await call { [functions, context] handle, error in
            guard context.displayCheck != nil else { return functions.sessionStart(handle, error) }
            return sauger_session_start_check(handle, { pointer in
                guard let pointer else { return 0 }
                return Unmanaged<DeviceHubNativeCallbackContext>.fromOpaque(pointer)
                    .takeUnretainedValue().displayCheck?() ?? 0
            }, Unmanaged.passUnretained(context).toOpaque(), error)""")


def instrument_probe(src, replace):
    session = src / "session.rs"
    replace(session, "impl PublicFailure {", """#[derive(Clone, Copy, Debug, Serialize, Default)]
pub(crate) struct ProbeRetries {
    pub(crate) first: Option<(&'static str, &'static str, bool)>,
    pub(crate) count: u8,
}

impl ProbeRetries {
    pub(crate) fn retry(&mut self, failure: PublicFailure) {
        self.first.get_or_insert((failure.code, failure.stage, failure.timeout));
        self.count = self.count.saturating_add(1);
    }
}

impl PublicFailure {
    pub(crate) fn timed_out(self) -> Self { Self { timeout: true, ..self } }
    pub(crate) fn at(self, stage: &'static str) -> Self { Self { stage, ..self } }
""")
    replace(session, "pub(crate) struct PublicFailure {", """pub(crate) struct PublicFailure {
    pub(crate) timeout: bool,
    pub(crate) retries: ProbeRetries,""")
    replace(session, "            code,\n            stage,\n            retryable,", """            timeout: false,
            retries: ProbeRetries { first: None, count: 0 },
            code,
            stage,
            retryable,""")
    replace(session, "struct FailureWire<'a> {", """struct FailureWire<'a> {
    timeout: bool,
    retries: ProbeRetries,""")
    replace(session, "let wire = FailureWire {", """let wire = FailureWire {
            timeout: failure.timeout,
            retries: failure.retries,""")
    probe = src / "protocol.rs"
    replace(probe, "        Ok(Err(_)) | Err(_) => Err(failure),",
            "        Ok(Err(_)) => Err(failure),\n        Err(_) => Err(failure.timed_out()),")
    for call, stage in (("UniversalHidServiceClient::connect_rsd", "universal_hid"),
                        ("IndigoHidClient::connect_rsd", "indigo_hid"),
                        ("universal_hid.create_keyboard_service", "keyboard_create"),
                        ("hid.list_connected_services", "touch_input")):
        replace(probe, f"stage(INPUT_TIMEOUT, input_service_connection_failed(),\n        {call}",
                f'stage(INPUT_TIMEOUT, input_service_connection_failed().at("{stage}"),\n        {call}')
    shutil.copyfile(Path(__file__).with_name("display_info.rs"), src / "display_info.rs")
    # The pinned second decode requires String, and selection treats every
    # string except "off" as possible activity. Keep absence typed throughout.
    replace(probe, "    backlight_state: String,",
            "    #[serde(default)]\n    backlight_state: display_info::Backlight,")
    replace(probe, """display.backlight_state != "off" && display.active.unwrap_or(
                single && display.primary && display.backlight_state == "activeOn"
            )""", "display.backlight_state.eligible(display.active, single && display.primary)")
    replace(probe, 'fn probe_display_info_failed() -> PublicFailure {',
            '#[path = "display_info.rs"]\nmod display_info;\n\n#[cfg(test)]\nfn probe_display_info_failed() -> PublicFailure {')
    replace(probe, '"display_info_failed", "screenshot"', '"display_info_failed", "display_info"')
    replace(probe, "Some(stage(INPUT_TIMEOUT, probe_display_info_failed(),",
            'Some(display_info::call(INPUT_TIMEOUT, "display_connect",')
    for spaces in (28, 24):
        prefix = "\n" + " " * spaces + "display_info = Some("
        replace(probe, prefix + "stage(Duration::from_secs(2), probe_display_info_failed(),",
                prefix + 'display_info::call(Duration::from_secs(2), "display_reconnect",')
    replace(probe, "let response = stage(Duration::from_secs(2), probe_display_info_failed(),",
            'let response = display_info::call(Duration::from_secs(2), "display_request",')
    replace(probe, """let info: ProbeDisplayInfo = plist::from_value(&response).map_err(|_| probe_display_info_failed())?;
    Ok(info.selection())""", "display_info::decode(&response)")
    replace(probe, """-> Result<ProbeDisplay, PublicFailure> {
    let Some(client) = client else { return Ok(ProbeDisplay::Default) };""",
            """-> Result<(ProbeDisplay, Orientation), PublicFailure> {
    let Some(client) = client else {
        return Err(PublicFailure::new("display_service_missing", "display_connect", false,
            "Could not verify the active display."));
    };""")
    replace(probe, "let display = read_probe_display(info).await", "let (display, expected) = read_probe_display(info).await")
    replace(probe, "    Ok((display, state))\n}", """    display_info::verify_orientation(&expected, &state)
        .map_err(|e| (GeometryReader::Orientation, e))?;
    Ok((display, state))
}""")
    # A screen may have changed while the independent PNG future is pending.
    # Check again before HID dispatch, including moves, and drop queued input
    # on failure. Always permit the release/cleanup path.
    replace(probe, "                    let command = match (touch.as_mut(), command) {", """
                    if !matches!(command, ControlCommand::ReleaseAllInput) {
                        let current = tokio::select! {
                            biased;
                            _ = cancellation.changed() => break 'probe Ok(()),
                            sample = tokio::time::timeout(Duration::from_millis(350),
                                read_live_geometry(&mut display_info, &mut orientation)) => sample,
                        };
                        let failure = match current {
                            Ok(Ok((panel, state))) if panel == display &&
                                state.orientation == previous_orientation.orientation => None,
                            Ok(Err((_, cause))) => Some(cause),
                            Err(_) => Some(orientation_state_failed().timed_out()),
                            _ => Some(unsupported_orientation()),
                        };
                        if let Some(cause) = failure {
                            controls.suspend_input();
                            break 'probe Err(cause);
                        }
                    }
                    let command = match (touch.as_mut(), command) {""")
    replace(probe, "let mut startup_repair = true;", """let mut retries = crate::session::ProbeRetries::default();
    let outcome = async {
    let mut startup_repair = true;""")
    replace(probe, "                startup_repair = false;\n                let repair = async",
            "                retries.retry(failure);\n                startup_repair = false;\n                let repair = async")
    replace(probe, "    let mut capture_failures = 0;", """    let mut capture_failures = 0;
    emitter.phase(DhConnectionPhase::CapturingScreenshot, DhSessionState::Connected)?;""")
    replace(probe, ".unwrap_or_else(|_| Err(screenshot_service_connection_failed()))",
            '.unwrap_or_else(|_| Err(screenshot_service_connection_failed().at("screenshot_attempt").timed_out()))')
    replace(probe, "                    let (next_display, after, repair) = match resolve_live_geometry(",
            """                    if let Err((_, failure)) = &read {
                        if failure.retryable && !repair_blocked(input_suspended, startup_repair) {
                            retries.retry(*failure);
                        }
                    }
                    let (next_display, after, repair) = match resolve_live_geometry(""")
    replace(probe, "                            capture_failures += 1;", """                            retries.retry(failure);
                            capture_failures += 1;""")
    replace(probe, "                        startup_repair = false;\n                        if input_suspended",
            """                        retries = crate::session::ProbeRetries::default();
                        startup_repair = false;
                        if input_suspended""")
    replace(probe, "    result\n}\n\nfn publish_probe_screenshot(", """    result
    }.await;
    outcome.map_err(|failure| PublicFailure { retries, ..failure })
}

fn publish_probe_screenshot(""")
    replace(probe, "Err(_) => Err(developer_image_connection_failed()),",
            "Err(_) => Err(developer_image_connection_failed().timed_out()),")
    for end in ("    };", "    }"):
        before = "Err(_) => return Err(developer_image_connection_failed()),\n" + end + "\n\n"
        replace(probe, before, before.replace("failed()", "failed().timed_out()"))


def instrument_transport(transport, live, replace):
    # Both local PNG probes emit verified geometry before each frame.
    # A missing event must never become a guessed left landscape direction.
    replace(transport / "RemoteSessionOperation.swift", """            } else if screenshot.pixelSize.width > screenshot.pixelSize.height {
                // Standalone screenshots have no input geometry.
                orientation = .landscapeLeft
                nativePixels = PixelSize(width: screenshot.pixelSize.height, height: screenshot.pixelSize.width)
            } else {
                orientation = .portrait
                nativePixels = screenshot.pixelSize
            }""", """            } else {
                throw DeviceHubError.decoderFailed
            }""")
    boundary = transport / "NativeSessionBoundary.swift"
    replace(boundary, '        "display_service_connect_failed",', """        "display_info_failed",
        "display_timeout",
        "display_io",
        "display_service_missing",
        "display_xpc",
        "display_rejected",
        "display_output_missing",
        "display_envelope_invalid",
        "display_call_failed",
        "display_output_invalid",
        "display_current",
        "display_list",
        "display_entry",
        "display_type",
        "display_primary",
        "display_active",
        "display_backlight",
        "display_integrated_backlight",
        "display_mirrored",
        "display_check_orientation",
        "display_check_direction",
        "display_check_dimensions",
        "display_check_changed",
        "display_check_expired",
        "display_wireless_backlight",
        "display_state_conflict",
        "display_id",
        "display_orientation",
        "display_native_orientation",
        "display_stale",
        "display_unexpected",
        "display_duplicate_id",
        "display_no_integrated",
        "display_ambiguous",
        "display_no_active",
        "display_touchscreen_unavailable",
        "invalid_touch_sequence",
        "nonlocal_pairing_peer",
        "display_service_connect_failed",""")
    replace(boundary, '        "display_stream",', """        "display_info",
        "display_connect",
        "display_reconnect",
        "display_request",
        "display_response",
        "display_field_missing",
        "display_field_invalid",
        "display_selection",
        "universal_hid",
        "indigo_hid",
        "keyboard_create",
        "screenshot_attempt",
        "png_input",
        "display_stream",""")
    replace(boundary, "    public let code: String", """    public let timeout: Bool
    public let retryCount: UInt8
    public let firstCode: String?
    public let firstStage: String?
    public let firstTimeout: Bool
    public let code: String""")
    replace(boundary, "        retryable: Bool\n    ) {\n        guard", """        retryable: Bool,
        timeout: Bool = false, retryCount: UInt8 = 0,
        firstCode: String? = nil, firstStage: String? = nil, firstTimeout: Bool = false
    ) {
        self.timeout = timeout
        self.retryCount = retryCount
        if retryCount > 0, let firstCode, let firstStage,
           Self.allowedCodes.contains(firstCode), Self.allowedStages.contains(firstStage) {
            self.firstCode = firstCode
            self.firstStage = firstStage
            self.firstTimeout = firstTimeout
        } else {
            self.firstCode = nil
            self.firstStage = nil
            self.firstTimeout = false
        }
        guard""")
    decoder = live / "DeviceHubNativeFailureDecoder.swift"
    replace(decoder, "                retryable: payload.retryable", """                retryable: payload.retryable,
                timeout: payload.timeout ?? false,
                retryCount: payload.retries?.count ?? 0,
                firstCode: payload.retries?.first?.code,
                firstStage: payload.retries?.first?.stage,
                firstTimeout: payload.retries?.first?.timeout ?? false""")
    replace(decoder, "    private struct Payload: Decodable {", """    private struct Attempt: Decodable {
        let code: String
        let stage: String
        let timeout: Bool
        init(from decoder: any Decoder) throws {
            var items = try decoder.unkeyedContainer()
            code = try items.decode(String.self)
            stage = try items.decode(String.self)
            timeout = try items.decode(Bool.self)
        }
    }
    private struct Retries: Decodable {
        let first: Attempt?
        let count: UInt8
    }
    private struct Payload: Decodable {
        let timeout: Bool?
        let retries: Retries?""")
    lifecycle = transport / "NativeSessionLifecycle.swift"
    replace(lifecycle, "public struct NativeSession: Sendable {", """public struct NativeSession: Sendable {
    var saugerFailure: (@Sendable (NativeSessionFailure) -> Void)?""")
    replace(lifecycle, "public struct NativeSessionClient: Sendable {", """public struct NativeSessionClient: Sendable {
    public var saugerFailure: (@Sendable (NativeSessionFailure) -> Void)?
    public var saugerVerification: (@Sendable (NativeSessionFailure?) -> Void)?""")
    for operation in ("makePairingSessionOperation", "makeRemoteSessionOperation"):
        replace(lifecycle, f"        try await {operation}(request)", f"""        do {{
            var session = try await {operation}(request)
            session.saugerFailure = saugerFailure
            return session
        }} catch {{
            saugerFailure?(error)
            throw error
        }}""")
    replace(lifecycle, "        try await verifyRemotePairingOperation(request)", """        do {
            try await verifyRemotePairingOperation(request)
            saugerVerification?(nil)
        } catch {
            saugerVerification?(error)
            throw error
        }""")
    pairing = transport / "PairingOperation.swift"
    replace(pairing, "            if let detail = PairSetupFailure(failure) {",
            "            nativeSessions.saugerFailure?(failure)\n            if let detail = PairSetupFailure(failure) {")
    replace(pairing, "            } catch let failure {\n                throw mapNativeFailure(failure)",
            "            } catch let failure {\n                nativeSessions.saugerFailure?(failure)\n                throw mapNativeFailure(failure)")
    remote = transport / "RemoteSessionOperation.swift"
    for line, value in (("            throw mapNativeFailure(error)", "error"),
                        ("            let error = mapNativeFailure(failure)", "failure"),
                        ("            case let .native(failure):", None)):
        if value:
            prefix = "nativeSession" if value == "error" else "nativeSession?"
            replace(remote, line, f"            {prefix}.saugerFailure?({value})\n" + line)
        else:
            replace(remote, line, line + "\n                nativeSession?.saugerFailure?(failure)")
