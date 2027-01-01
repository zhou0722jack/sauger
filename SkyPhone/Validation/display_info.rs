//! Read the pinned CoreDevice reply without exposing identifiers or error text.
//! Preserve missing backlight evidence through 42217f27's panel selection.
use super::{IdeviceError, ProbeDisplay, ProbeDisplayDescription, ProbeDisplayInfo, PublicFailure};
use idevice::core_device::CoreDeviceError;
use plist::{Dictionary, Value};
use std::{collections::BTreeSet, future::Future, io, time::Duration};

fn failure(stage: &'static str, code: &'static str) -> PublicFailure {
    // Reopen a damaged reader once. A completed, contradictory or incomplete
    // reply cannot be repaired by opening the same service again.
    let retryable = matches!(code, "display_timeout" | "display_io" | "display_xpc");
    PublicFailure::new(code, stage, retryable, "Could not verify the active display.")
}

// Preserve both the outer deadline and timeouts reported by the transport.
// In particular, never format DeviceError, which can contain the entire reply.
pub(super) async fn call<T>(
    budget: Duration,
    stage: &'static str,
    work: impl Future<Output = Result<T, IdeviceError>>,
) -> Result<T, PublicFailure> {
    let timeout = failure(stage, "display_timeout").timed_out();
    let error = match tokio::time::timeout(budget, work).await {
        Ok(Ok(value)) => return Ok(value),
        Err(_) | Ok(Err(IdeviceError::Timeout)) => return Err(timeout),
        Ok(Err(error)) => error,
    };
    Err(match error {
        IdeviceError::Socket(e) if e.kind() == io::ErrorKind::TimedOut => timeout,
        IdeviceError::Socket(_) => failure(stage, "display_io"),
        IdeviceError::ServiceNotFound => failure(stage, "display_service_missing"),
        // The pinned HTTP/2 reader also uses UnexpectedResponse for EOF
        // and malformed control frames. Never infer more from its text.
        IdeviceError::Xpc(_) | IdeviceError::UnexpectedResponse(_) => failure(stage, "display_xpc"),
        IdeviceError::CoreDevice(CoreDeviceError::DeviceError(_)) =>
            failure(stage, "display_rejected"),
        IdeviceError::CoreDevice(CoreDeviceError::MissingField(_)) if stage == "display_request" =>
            failure("display_response", "display_output_missing"),
        IdeviceError::CoreDevice(CoreDeviceError::MalformedField(_)) if stage == "display_request" =>
            failure("display_response", "display_envelope_invalid"),
        _ => failure(stage, "display_call_failed"),
    })
}

fn required<'a>(dict: &'a Dictionary, key: &str, code: &'static str) -> Result<&'a Value, PublicFailure> {
    dict.get(key).ok_or_else(|| failure("display_field_missing", code))
}

fn invalid(code: &'static str) -> PublicFailure {
    failure("display_field_invalid", code)
}

fn selection(code: &'static str) -> PublicFailure {
    failure("display_selection", code)
}

// Only absence can produce Unreported. Neither a new string nor an empty
// string from CoreDevice is an alternative spelling of a known state.
#[derive(Clone, Copy, Debug, Default, PartialEq, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Backlight {
    #[default]
    #[serde(skip)]
    Unreported,
    ActiveOn,
    Off,
}

impl Backlight {
    pub(super) fn eligible(self, active: Option<bool>, sole_primary: bool) -> bool {
        match self {
            Self::Off => false,
            Self::ActiveOn => active.unwrap_or(sole_primary), // pinned iPhone
            Self::Unreported => active == Some(true),
        }
    }
}

// The pinned protocol tests construct descriptions using string literals.
#[cfg(test)]
impl From<&str> for Backlight {
    fn from(value: &str) -> Self {
        match value {
            "activeOn" => Self::ActiveOn,
            "off" => Self::Off,
            _ => panic!("unexpected backlight fixture"),
        }
    }
}

fn reject_mirror(item: &Dictionary) -> Result<(), PublicFailure> {
    for (key, value) in item {
        if key.to_ascii_lowercase().contains("mirror") && value.as_boolean() != Some(false) {
            return Err(selection("display_mirrored"));
        }
    }
    Ok(())
}

fn records(output: &Value, checking: bool) -> Result<ProbeDisplayInfo, PublicFailure> {
    let root = output.as_dictionary().ok_or_else(|| failure("display_response", "display_output_invalid"))?;
    let current = required(root, "current", "display_current")?.as_boolean()
        .ok_or_else(|| invalid("display_current"))?;
    let entries = required(root, "displays", "display_list")?.as_array()
        .ok_or_else(|| invalid("display_list"))?;
    if !current { return Err(selection("display_stale")); }
    reject_mirror(root)?;
    if checking && entries.len() != 1 { return Err(selection("display_ambiguous")); }

    let mut displays = Vec::new();
    let mut ids = BTreeSet::new();
    for entry in entries {
        let item = entry.as_dictionary().ok_or_else(|| invalid("display_entry"))?;
        reject_mirror(item)?;
        let kind = required(item, "type", "display_type")?.as_dictionary()
            .ok_or_else(|| invalid("display_type"))?;
        if kind.len() != 1 { return Err(invalid("display_type")); }
        let integrated = match (kind.get("integrated"), kind.get("wireless")) {
            (Some(Value::Dictionary(_) | Value::Boolean(true)), None) => true,
            (None, Some(Value::Dictionary(_))) => false,
            _ => return Err(selection("display_unexpected")),
        };
        let primary = required(item, "primary", "display_primary")?.as_boolean()
            .ok_or_else(|| invalid("display_primary"))?;
        if checking && !(integrated && primary) { return Err(selection("display_unexpected")); }
        if let Some(details) = kind.get("integrated").and_then(Value::as_dictionary) {
            reject_mirror(details)?;
        }
        let active = item.get("active").map(|v| v.as_boolean().ok_or_else(|| invalid("display_active")))
            .transpose()?;
        let backlight = match item.get("backlightState") {
            None => Backlight::Unreported,
            Some(value) if value.as_string().is_some() =>
                plist::from_value::<Backlight>(value).map_err(|_| invalid("display_backlight"))?,
            Some(_) => return Err(invalid("display_backlight")),
        };
        if let Some(id) = item.get("uniqueId") {
            let id = id.as_string().filter(|s| !s.is_empty() && s.trim() == *s)
                .ok_or_else(|| invalid("display_id"))?;
            if !ids.insert(id) { return Err(selection("display_duplicate_id")); }
        }
        if matches!((active, backlight), (Some(true), Backlight::Off) | (Some(false), Backlight::ActiveOn)) {
            return Err(selection("display_state_conflict"));
        }
        // A non-primary wireless record needs positive evidence of inactivity
        // (off or explicitly inactive) before it may omit rotations.
        if !integrated && (primary || active == Some(true) || backlight == Backlight::ActiveOn) {
            return Err(selection("display_unexpected"));
        }
        if !checking && backlight == Backlight::Unreported && active.is_none() {
            return Err(failure("display_field_missing", if integrated {
                "display_integrated_backlight"
            } else {
                "display_wireless_backlight"
            }));
        }
        for (key, code) in [("currentOrientation", "display_orientation"),
                            ("nativeOrientation", "display_native_orientation")] {
            if !integrated && !item.contains_key(key) { continue; }
            if !matches!(required(item, key, code)?.as_string(), Some("rot0" | "rot90" | "rot180" | "rot270")) {
                return Err(invalid(code));
            }
        }
        if integrated {
            let panel: ProbeDisplayDescription = plist::from_value(entry)
                .map_err(|_| invalid("display_entry"))?;
            displays.push(panel);
        }
    }
    if displays.is_empty() { return Err(selection("display_no_integrated")); }
    if displays.len() > 1 {
        if displays.iter().any(|d| d.active.is_none()) {
            return Err(failure("display_field_missing", "display_active"));
        }
        if displays.iter().filter(|d| d.primary).count() > 1 ||
            displays.iter().filter(|d| d.active == Some(true)).count() > 1 {
            return Err(selection("display_ambiguous"));
        }
    }
    for panel in &displays {
        if (displays.len() > 1 || !panel.primary) && panel.active == Some(true)
            && panel.unique_id.is_none() {
            return Err(failure("display_field_missing", "display_id"));
        }
    }
    Ok(ProbeDisplayInfo { current, displays })
}

// Even a sole primary panel without an ID must agree with the independent
// orientation service. Never overwrite contradictory state with panel data.
pub(super) fn decode(output: &Value) -> Result<(ProbeDisplay, super::Orientation), PublicFailure> {
    use super::Orientation;
    let info = records(output, false)?;
    let display = info.selection();
    let expected = match &display {
        ProbeDisplay::Unavailable => return Err(selection("display_no_active")),
        ProbeDisplay::Active { orientation, .. } => orientation.clone(),
        ProbeDisplay::Default => {
            let [panel] = info.displays.as_slice() else { return Err(selection("display_ambiguous")); };
            let turns = |rotation: &str| match rotation {
                "rot0" => Ok(0u8), "rot90" => Ok(1), "rot180" => Ok(2), "rot270" => Ok(3),
                _ => Err(invalid("display_orientation")),
            };
            match (turns(&panel.current_orientation)? + 4 - turns(&panel.native_orientation)?) % 4 {
                0 => Orientation::Portrait,
                1 => Orientation::LandscapeRight,
                3 => Orientation::LandscapeLeft,
                _ => return Err(selection("display_orientation")),
            }
        }
    };
    if expected == Orientation::PortraitUpsideDown { return Err(selection("display_orientation")); }
    // Bind even a sole lit primary to the advertised capture and HID ID.
    if let (ProbeDisplay::Default, [panel]) = (&display, info.displays.as_slice()) {
        if let Some(id) = &panel.unique_id {
            return Ok((ProbeDisplay::Active { id: id.clone(), orientation: expected.clone() }, expected));
        }
    }
    Ok((display, expected))
}

pub(super) fn verify_orientation(expected: &super::Orientation, state: &super::OrientationState)
    -> Result<(), PublicFailure> {
    if state.orientation != *expected || state.non_flat_orientation != *expected {
        return Err(selection("display_orientation"));
    }
    Ok(())
}

// A capture candidate is never a ProbeDisplay. It cannot enable input, even
// if CoreDevice starts reporting activity halfway through the inspection.
#[derive(Debug, PartialEq)]
pub(super) struct Candidate {
    id: Option<String>,
    native: String,
    orientation: super::Orientation,
    locked: bool,
    active: Option<bool>,
    backlight: Backlight,
}

pub(super) fn candidate(output: &Value) -> Result<Candidate, PublicFailure> {
    let mut info = records(output, true)?;
    let panel = info.displays.pop().ok_or_else(|| selection("display_no_integrated"))?;
    if panel.active == Some(false) || panel.backlight_state == Backlight::Off {
        return Err(selection("display_no_active"));
    }
    // Match the pinned ProbeDisplayInfo rotation convention, including
    // displays whose native rotation is not rot0. Never infer from width.
    let turns = |s: &str| match s {
        "rot0" => Ok(0u32), "rot90" => Ok(1), "rot180" => Ok(2), "rot270" => Ok(3),
        _ => Err(selection("display_check_orientation")),
    };
    let orientation = match (turns(&panel.current_orientation)? + 4 - turns(&panel.native_orientation)?) % 4 {
        0 => super::Orientation::Portrait,
        1 => super::Orientation::LandscapeRight,
        3 => super::Orientation::LandscapeLeft,
        _ => return Err(selection("display_check_orientation")),
    };
    Ok(Candidate { id: panel.unique_id, native: panel.native_orientation,
        orientation, locked: false,
        active: panel.active, backlight: panel.backlight_state })
}

async fn inspect(
    info: &mut super::ProbeDisplayInfoClient,
    orientation: &mut super::OrientationServiceClient<Box<dyn idevice::ReadWrite>>,
) -> Result<Candidate, PublicFailure> {
    let output = call(Duration::from_secs(2), "display_request",
        info.0.invoke_with_plist_action(super::DISPLAY_INFO_FEATURE, Dictionary::new(),
            "com.apple.coredevice.action.displayinfo")).await?;
    let mut panel = candidate(&output)?;
    let state = super::stage(Duration::from_secs(2), super::orientation_state_failed(),
        orientation.current_orientation()).await?;
    if state.orientation != panel.orientation || state.non_flat_orientation != panel.orientation {
        return Err(selection("display_check_orientation"));
    }
    panel.locked = state.locked;
    Ok(panel)
}

// v5 pulse: round in low two bits, device orientation in the next two
// (portrait 0, left 1, right 2). Zero is terminal. One is pending.
pub(super) async fn check(
    readiness: &super::DeveloperReady,
    adapter: &mut impl super::RsdProvider,
    handshake: &mut super::RsdHandshake,
    emitter: &super::EventEmitter,
    pulse: impl Fn() -> u32,
) -> Result<(), PublicFailure> {
    use super::{DhConnectionPhase, DhSessionState, RsdService};
    let expired = selection("display_check_expired");
    if pulse() == 0 { return Err(expired); }
    if !handshake.services.get(super::DISPLAY_INFO_SERVICE).is_some_and(|s|
        s.features.as_ref().is_none_or(|f| f.iter().any(|v| v == super::DISPLAY_INFO_FEATURE))) {
        return Err(failure("display_connect", "display_service_missing"));
    }
    emitter.phase(DhConnectionPhase::OpeningInput, DhSessionState::Connected)?;
    let mut info = call(Duration::from_secs(2), "display_connect",
        super::ProbeDisplayInfoClient::connect_rsd(adapter, handshake)).await?;
    let mut rotation = super::stage(Duration::from_secs(2), super::orientation_service_connection_failed(),
        super::OrientationServiceClient::connect_rsd(adapter, handshake)).await?;
    let target = inspect(&mut info, &mut rotation).await?;
    // Bind a specified display ID to the unique advertised touch surface.
    // Never create a keyboard, send a report or enter the input loop.
    if let Some(id) = &target.id {
        let mut hid = super::stage(Duration::from_secs(2), super::input_service_connection_failed().at("touch_input"),
            super::UniversalHidServiceClient::connect_rsd(adapter, handshake)).await?;
        let surfaces = super::stage(Duration::from_secs(2), super::input_service_connection_failed().at("touch_input"),
            hid.list_connected_services()).await?;
        if super::probe_touch_surface(&surfaces, id).is_none() {
            return Err(failure("touch_input", "display_touchscreen_unavailable"));
        }
    }
    let mut screen = super::open_screenshot_service(readiness, adapter, handshake).await?;
    emitter.phase(DhConnectionPhase::CapturingScreenshot, DhSessionState::Connected)?;
    let direction = match target.orientation {
        super::Orientation::Portrait => 0,
        super::Orientation::LandscapeLeft => 4,
        super::Orientation::LandscapeRight => 8,
        _ => return Err(selection("display_check_orientation")),
    };
    let mut dimensions = None;
    for round in [2, 3] {
        let expected = direction | round;
        loop {
            let value = pulse();
            if value == expected { break; }
            if value == 0 { return Err(expired); }
            if value != 1 && value != (direction | 2) {
                return Err(selection("display_check_direction"));
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        if inspect(&mut info, &mut rotation).await? != target {
            return Err(selection("display_check_changed"));
        }
        if pulse() != expected { return Err(expired); }
        let (bytes, size) = tokio::time::timeout(Duration::from_millis(1500), async {
            let sample = super::read_screenshot(&mut screen, target.id.as_deref()).await?;
            if inspect(&mut info, &mut rotation).await? != target {
                return Err(selection("display_check_changed"));
            }
            Ok(sample)
        }).await.map_err(|_| expired.timed_out())??;
        if size.height == size.width || (size.width > size.height) != (direction != 0) {
            return Err(selection("display_check_dimensions"));
        }
        if dimensions.replace((size.width, size.height)).is_some_and(|old| old != (size.width, size.height)) {
            return Err(selection("display_check_changed"));
        }
        if pulse() != expected { return Err(expired); }
        // The transport reports native portrait pixelSize alongside an
        // already oriented CGImage. Geometry alone never emits HID readiness.
        let orientation = super::orientation_value(&target.orientation) as u32;
        emitter.display_geometry(super::DhDisplayGeometry {
            pixel_width: size.width, pixel_height: size.height, orientation,
            non_flat_orientation: orientation, orientation_locked: u8::from(target.locked),
            reserved: [0; 7],
        })?;
        emitter.screenshot(bytes, size)?;
    }
    // The host checks the second pattern and closes the session. Avoid
    // racing the independent frame relay with a terminal event.
    std::future::pending().await
}
