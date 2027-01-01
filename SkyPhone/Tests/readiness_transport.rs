// Included only in an isolated copy of the pinned protocol module.
// Run the production ImageMounter, RemoteXpcClient, and readiness adapter
// against in-memory synthetic replies. No sockets or pairing records.
use super::*;
use idevice::{ReadWrite, xpc::{XPCMessage, XPCObject}};
use plist::{Dictionary, Value};
use std::collections::VecDeque;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

#[tokio::test]
async fn probe_deadline_and_internal_retries_preserve_first_code() {
    let failure = input_service_connection_failed().at("keyboard_create");
    let timeout = stage(Duration::from_millis(1), failure,
        std::future::pending::<Result<(), ()>>()).await.unwrap_err();
    assert!(timeout.timeout);
    assert_eq!(timeout.code, "input_service_connect_failed");
    let declined = stage(Duration::from_secs(1), failure,
        std::future::ready(Err::<(), ()>(()))).await.unwrap_err();
    assert!(!declined.timeout);
    let mut retries = crate::session::ProbeRetries::default();
    retries.retry(timeout);
    retries.retry(orientation_state_failed());
    assert_eq!(retries.count, 2);
    assert_eq!(retries.first, Some(("input_service_connect_failed","keyboard_create",true)));
    assert_eq!(serde_json::to_value(retries).unwrap()["first"][2], true);
}

#[derive(Debug, Default)]
struct MemoryProvider {
    responses: VecDeque<(u16, Vec<u8>)>,
    probes: Vec<DuplexStream>,
}

impl RsdProvider for MemoryProvider {
    async fn connect_to_service_port(&mut self, port: u16) -> Result<Box<dyn ReadWrite>, IdeviceError> {
        let (expected, data) = self.responses.pop_front().expect("unexpected service request");
        assert_eq!(port, expected);
        let (client, mut peer) = tokio::io::duplex(65536);
        peer.write_all(&data).await.unwrap();
        peer.shutdown().await.unwrap();
        self.probes.push(peer);
        Ok(Box::new(client))
    }
}

fn fields(key: &str, value: Value) -> Value {
    let mut d = Dictionary::new();
    d.insert(key.into(), value);
    Value::Dictionary(d)
}

fn mounter(replies: Vec<Value>) -> Vec<u8> {
    let mut out = Vec::new();
    let checkin = ["RSDCheckin","StartService"].map(|v| fields("Request", Value::String(v.into())));
    for reply in checkin.into_iter().chain(replies) {
        let mut data = Vec::new();
        reply.to_writer_xml(&mut data).unwrap();
        out.extend((data.len() as u32).to_be_bytes());
        out.extend(data);
    }
    out
}

fn inventory(registered: bool, denied: bool) -> Vec<u8> {
    let entries = if registered {
        vec![fields("remote-cryptex-identifier", Value::String("com.apple.MobileAsset.DDI".into()))]
    } else { vec![] };
    let mut reply = fields("argv",fields("remote-cryptex-array",Value::Array(entries)));
    reply.as_dictionary_mut().unwrap().insert("error".into(), Value::Integer((denied as i32).into()));
    xpc_reply(reply)
}

fn xpc_reply(reply: Value) -> Vec<u8> {
    let body = XPCMessage::new(None, Some(XPCObject::from(reply)), None).encode(1).unwrap();
    let mut bytes = (body.len() as u32).to_be_bytes()[1..].to_vec();
    // HTTP/2 DATA for the reply channel.
    bytes.extend([0,0,0,0,0,3]);
    bytes.extend(body);
    bytes
}

fn advertised(port: u16) -> idevice::rsd::RsdService {
    idevice::rsd::RsdService {
        entitlement: String::new(), port, uses_remote_xpc: true,
        features: None, service_version: None,
    }
}

// Synthetic CoreDevice envelopes traverse the production RSD, RemoteXPC,
// plist, display and retry paths. No device, pixels, or identity data.
async fn display_reply(reply: Value) -> Result<ProbeDisplay, PublicFailure> {
    let mut hs = RsdHandshake {
        services: Default::default(), protocol_version: 2,
        properties: Default::default(), uuid: String::new(),
    };
    hs.services.insert(DISPLAY_INFO_SERVICE.into(), advertised(1));
    let mut provider = MemoryProvider::default();
    provider.responses.push_back((1, xpc_reply(reply)));
    let client = display_info::call(INPUT_TIMEOUT, "display_connect",
        ProbeDisplayInfoClient::connect_rsd(&mut provider, &mut hs)).await?;
    let mut info = Some(client);
    let result = read_probe_display(&mut info).await.map(|(display, _)| display);
    drop(info);
    let mut sent = vec![];
    provider.probes.pop().unwrap().read_to_end(&mut sent).await.unwrap();
    let commands = String::from_utf8_lossy(&sent);
    assert!(commands.contains(DISPLAY_INFO_FEATURE));
    assert!(commands.contains("com.apple.coredevice.action.displayinfo"));
    result
}

fn panel() -> serde_json::Value {
    serde_json::json!({"primary":true, "backlightState":"activeOn", "currentOrientation":"rot0",
                       "nativeOrientation":"rot0", "type":{"integrated":{}}})
}

async fn panels(items: Vec<serde_json::Value>) -> Result<ProbeDisplay, PublicFailure> {
    let output = serde_json::json!({"current":true,"displays":items});
    display_reply(fields("CoreDevice.output", serde_json::from_value(output).unwrap())).await
}

#[tokio::test]
async fn iphone_and_ipad_with_inactive_wireless_descriptor() {
    use serde_json::json;
    assert_eq!(panels(vec![panel()]).await.unwrap(), ProbeDisplay::Default);
    let mut ipad = panel();
    ipad["windows"] = json!([{},{}]);
    ipad["active"] = json!(true);
    assert_eq!(panels(vec![ipad.clone()]).await.unwrap(), ProbeDisplay::Default);
    let mut other = json!({"type":{"wireless":{}}, "backlightState":"off", "primary":false});
    // The old whole-array decoder failed before reaching selection.
    let output: Value = serde_json::from_value(json!({"current":true,"displays":[ipad,other]})).unwrap();
    assert!(plist::from_value::<ProbeDisplayInfo>(&output).is_err());
    assert_eq!(panels(vec![other.clone(),ipad.clone()]).await.unwrap(), ProbeDisplay::Default);
    other["currentOrientation"] = json!("rot0");
    other["nativeOrientation"] = json!("rot0");
    assert_eq!(panels(vec![ipad.clone(),other]).await.unwrap(), ProbeDisplay::Default);
    let mut inner = ipad.clone();
    inner["primary"] = json!(false);
    inner["uniqueId"] = json!("sample");
    inner["currentOrientation"] = json!("rot90");
    ipad["active"] = json!(false);
    ipad["backlightState"] = json!("off");
    assert_eq!(panels(vec![ipad,inner]).await.unwrap(),
               ProbeDisplay::Active { id:"sample".into(), orientation:Orientation::LandscapeRight });
}

fn without_backlight() -> serde_json::Value {
    let mut item = panel();
    item.as_object_mut().unwrap().remove("backlightState");
    item
}

#[tokio::test]
async fn explicit_activity_survives_second_decode_and_binds_capture_to_touch() {
    use serde_json::json;
    let idle = json!({"type":{"wireless":{}}, "primary":false, "active":false});
    // Both of these replies failed with display_field_missing/display_backlight
    // before this change. The first keeps the lit iPhone's default path.
    assert_eq!(panels(vec![idle.clone(),panel()]).await.unwrap(), ProbeDisplay::Default);
    let mut inner = without_backlight();
    inner["active"] = json!(true);
    assert_eq!(panels(vec![inner.clone()]).await.unwrap(), ProbeDisplay::Default);
    inner["uniqueId"] = json!("inner");
    inner["currentOrientation"] = json!("rot0");
    inner["nativeOrientation"] = json!("rot270");
    let expected = ProbeDisplay::Active { id:"inner".into(), orientation:Orientation::LandscapeRight };
    let display = panels(vec![inner.clone()]).await.unwrap();
    assert_eq!(display, expected);
    assert_eq!(panels(vec![inner.clone(), idle.clone()]).await.unwrap(), expected);
    let surface = |name, id| idevice::core_device::HidSurface {
        service_id:id, product:Some(format!("CoreDevice touchscreen({name})")),
        primary_usage:Some(4), primary_usage_page:Some(13),
    };
    let id = display.id().unwrap();
    assert_eq!(probe_touch_surface(&[surface("outer",1)], id), None);
    assert_eq!(probe_touch_surface(&[surface("outer",1),surface("inner",2)], id), Some(2));
    assert_eq!(probe_touch_surface(&[surface("inner",1),surface("inner",2)], id), None);

    // An inactive integrated panel still counts. Do not silently switch to
    // the default touchscreen by dropping it before the single-panel check.
    let mut outer = without_backlight();
    outer["active"] = json!(false);
    outer["primary"] = json!(false);
    outer["uniqueId"] = json!("outer");
    assert_eq!(panels(vec![outer.clone(),inner.clone(),idle]).await.unwrap(), expected);
    inner["primary"] = json!(false);
    outer["primary"] = json!(true);
    assert_eq!(panels(vec![inner.clone(),outer.clone()]).await.unwrap(), expected);
    inner.as_object_mut().unwrap().remove("uniqueId");
    assert_eq!(panels(vec![inner.clone()]).await.unwrap_err().code,"display_id");
    inner["primary"] = json!(true);
    outer["primary"] = json!(false);
    assert_eq!(panels(vec![inner,outer]).await.unwrap_err().code,"display_id");
}

#[tokio::test]
async fn simulated_geometry_uses_the_explicit_panel_for_the_capture_request() {
    use serde_json::json;
    let mut hs = RsdHandshake {
        services: Default::default(), protocol_version: 2,
        properties: Default::default(), uuid: String::new(),
    };
    let mut item = without_backlight();
    item["active"] = json!(true);
    item["uniqueId"] = json!("fixture-inner");
    let mut provider = MemoryProvider::default();
    for (port, name, reply) in [
        (1, DISPLAY_INFO_SERVICE, json!({"CoreDevice.output":{"current":true,"displays":[item]}})),
        (2, ORIENTATION_SERVICE, json!({"currentDeviceOrientation":"portrait",
            "currentDeviceNonFlatOrientation":"portrait","currentDeviceOrientationLocked":false})),
        // No image. Only inspect the synthetic request written to the memory stream.
        (3, SCREENSHOT_SERVICE, json!({"CoreDevice.output":{}})),
    ] {
        hs.services.insert(name.into(),advertised(port));
        provider.responses.push_back((port,xpc_reply(serde_json::from_value(reply).unwrap())));
    }
    let mut info = Some(ProbeDisplayInfoClient::connect_rsd(&mut provider,&mut hs).await.unwrap());
    let mut rotation = OrientationServiceClient::connect_rsd(&mut provider,&mut hs).await.unwrap();
    let (display, state) = read_live_geometry(&mut info,&mut rotation).await.unwrap();
    assert_eq!(display.id(),Some("fixture-inner"));
    assert_eq!(state.orientation,Orientation::Portrait);
    let mut capture = ScreenCaptureServiceClient::connect_rsd(&mut provider,&mut hs).await.unwrap();
    assert!(matches!(read_screenshot(&mut capture,display.id()).await,
        Err(e) if e.code == "screenshot_capture_failed"));
    drop(capture);
    let mut sent = Vec::new();
    provider.probes.pop().unwrap().read_to_end(&mut sent).await.unwrap();
    let request = String::from_utf8_lossy(&sent);
    assert!(request.contains("displayUniqueID") && request.contains("fixture-inner"));
}

#[tokio::test]
async fn ordinary_landscape_requires_active_panel_and_matching_service_direction() {
    use serde_json::json;
    assert_eq!(read_probe_display(&mut None).await.unwrap_err().code, "display_service_missing");
    for (native, current, expected, name) in [
        ("rot270", "rot0", Orientation::LandscapeRight, "landscapeRight"),
        ("rot90", "rot0", Orientation::LandscapeLeft, "landscapeLeft"),
        ("rot90", "rot90", Orientation::Portrait, "portrait"),
    ] {
        for (id, mismatch) in [(false,false), (true,false), (false,true), (true,true)] {
            let mut hs = RsdHandshake {
                services: Default::default(), protocol_version: 2,
                properties: Default::default(), uuid: String::new(),
            };
            let mut item = panel();
            if id { item["uniqueId"] = json!("integrated"); }
            item["nativeOrientation"] = json!(native);
            item["currentOrientation"] = json!(current);
            let other = if name == "landscapeLeft" { "landscapeRight" } else { "landscapeLeft" };
            let direction = if mismatch { other } else { name };
            let mut provider = MemoryProvider::default();
            for (port, service, reply) in [
                (1, DISPLAY_INFO_SERVICE, json!({"CoreDevice.output":{"current":true,"displays":[item]}})),
                (2, ORIENTATION_SERVICE, json!({"currentDeviceOrientation":direction,
                    "currentDeviceNonFlatOrientation":direction,"currentDeviceOrientationLocked":false})),
            ] {
                hs.services.insert(service.into(),advertised(port));
                provider.responses.push_back((port,xpc_reply(serde_json::from_value(reply).unwrap())));
            }
            let mut info = Some(ProbeDisplayInfoClient::connect_rsd(&mut provider,&mut hs).await.unwrap());
            let mut rotation = OrientationServiceClient::connect_rsd(&mut provider,&mut hs).await.unwrap();
            let result = read_live_geometry(&mut info,&mut rotation).await;
            if mismatch {
                assert!(matches!(result, Err((GeometryReader::Orientation, e)) if e.code == "display_orientation"));
            } else {
                let (display, state) = result.unwrap();
                assert_eq!(display.id(), id.then_some("integrated"));
                assert_eq!(state.orientation,expected);
            }
        }
    }
}

#[tokio::test]
async fn loss_of_activity_evidence_disables_capture_during_geometry_repair() {
    use serde_json::json;
    let mut target = without_backlight();
    target["active"] = json!(true);
    target["uniqueId"] = json!("first");
    let first = panels(vec![target.clone()]).await.unwrap();
    target["uniqueId"] = json!("second");
    assert_ne!(first, panels(vec![target.clone()]).await.unwrap());
    target.as_object_mut().unwrap().remove("active");
    let failure = panels(vec![target]).await.unwrap_err();
    let baseline = OrientationState { orientation:Orientation::Portrait,
        non_flat_orientation:Orientation::Portrait, locked:false };
    let repair = |blocked| resolve_live_geometry(Err((GeometryReader::Display, failure)),blocked,&baseline);
    assert!(matches!(repair(false), Err(e) if !e.retryable && e.code == "display_integrated_backlight"));
    assert!(matches!(repair(true), Err(e) if e.code == "display_integrated_backlight"));
}

#[tokio::test]
async fn backlight_absence_is_not_activity_or_evidence_of_an_idle_external_screen() {
    use serde_json::json;
    let inner = without_backlight();
    let wireless = json!({"type":{"wireless":{}}, "primary":false});
    for (items,code) in [
        (vec![inner.clone()],"display_integrated_backlight"),
        (vec![panel(),wireless.clone()],"display_wireless_backlight"),
    ] {
        let e = panels(items).await.unwrap_err();
        assert_eq!((e.stage,e.code,e.retryable,e.timeout),("display_field_missing",code,false,false));
    }
    let mut inactive = inner.clone();
    inactive["active"] = json!(false);
    let mut off = panel();
    off["backlightState"] = json!("off");
    for item in [inactive.clone(),off.clone()] {
        assert_eq!(panels(vec![item]).await.unwrap_err().code,"display_no_active");
    }
    off["active"] = json!(true);
    inactive["backlightState"] = json!("activeOn");
    for item in [off,inactive] {
        let e = panels(vec![item]).await.unwrap_err();
        assert_eq!((e.stage,e.code),("display_selection","display_state_conflict"));
    }
    let mut active = inner;
    active["active"] = json!(true);
    active["uniqueId"] = json!("inner");
    for value in [json!(""),json!("PRIVATE"),json!(1),json!(false),json!({"activeOn":{}})] {
        let mut bad = active.clone();
        bad["backlightState"] = value;
        let e = panels(vec![bad]).await.unwrap_err();
        assert_eq!((e.stage,e.code),("display_field_invalid","display_backlight"));
    }
    for (key,code) in [("currentOrientation","display_orientation"),
                       ("nativeOrientation","display_native_orientation"), ("primary","display_primary")] {
        let mut bad = active.clone();
        bad.as_object_mut().unwrap().remove(key);
        let e = panels(vec![bad]).await.unwrap_err();
        assert_eq!((e.stage,e.code),("display_field_missing",code));
    }
    let mut idle = wireless;
    idle["active"] = json!(false);
    for (key,value) in [("primary",json!(true)), ("active",json!(true)), ("active",json!(0)),
                        ("type",json!({"external":{}})), ("type",json!({"wireless":true})),
                        ("uniqueId",json!("inner")), ("nativeOrientation",json!("PRIVATE")),
                        ("backlightState",json!("activeOn"))] {
        let mut bad = idle.clone();
        bad[key] = value;
        assert!(panels(vec![bad,active.clone()]).await.is_err());
    }
    let mut other = active.clone();
    other["uniqueId"] = json!("outer");
    other["primary"] = json!(false);
    assert_eq!(panels(vec![active.clone(),other.clone()]).await.unwrap_err().code,"display_ambiguous");
    other["active"] = json!(false);
    other["primary"] = json!(true);
    assert_eq!(panels(vec![other,active]).await.unwrap_err().code,"display_ambiguous");
}

#[tokio::test]
async fn reject_unverified_display_and_ambiguous_selection() {
    use serde_json::json;
    let mut lit = panel();
    lit["active"] = json!(true);
    lit["uniqueId"] = json!("one");
    let mut second = lit.clone();
    second["uniqueId"] = json!("two");
    let wireless = json!({"type":{"wireless":{}}, "backlightState":"off", "primary":false});
    for (items,code) in [
        (vec![lit.clone(),second],"display_ambiguous"),
        (vec![lit.clone(),lit.clone()],"display_duplicate_id"),
        (vec![wireless.clone()],"display_no_integrated"),
        (vec![],"display_no_integrated"),
    ] {
        let e = panels(items).await.unwrap_err();
        assert_eq!((e.stage,e.code),("display_selection",code));
    }
    for (field,value) in [
        ("type",json!({"unknown":{}})), ("type",json!({"integrated":false})),
        ("type",json!({"integrated":{},"wireless":{}})), ("primary",json!(true)),
        ("active",json!(true)), ("backlightState",json!("activeOn")),
        ("currentOrientation",json!(false)),
    ] {
        let mut other = wireless.clone();
        other[field] = value;
        assert!(panels(vec![lit.clone(),other]).await.is_err());
    }
    for (key,value,code) in [
        ("active",json!(false),"display_state_conflict"), ("backlightState",json!("off"),"display_state_conflict"),
        ("active",json!(1),"display_active"), ("primary",json!("yes"),"display_primary"),
        ("backlightState",json!("unknown"),"display_backlight"), ("uniqueId",json!(1),"display_id"),
        ("currentOrientation",json!("unknown"),"display_orientation"),
    ] {
        let mut bad = lit.clone();
        bad[key] = value;
        assert_eq!(panels(vec![bad]).await.unwrap_err().code, code);
    }
    let mut bad = panel();
    bad.as_object_mut().unwrap().remove("nativeOrientation");
    let e = panels(vec![bad,lit]).await.unwrap_err();
    assert_eq!((e.stage,e.code),("display_field_missing","display_native_orientation"));
    let mut unbound = panel();
    unbound["active"] = json!(true);
    unbound["primary"] = json!(false);
    let e = panels(vec![unbound.clone(),panel()]).await.unwrap_err();
    assert_eq!((e.stage,e.code),("display_field_missing","display_active"));
    let e = panels(vec![unbound]).await.unwrap_err();
    assert_eq!((e.stage,e.code),("display_field_missing","display_id"));
}

#[tokio::test]
async fn display_response_and_field_diagnostics_are_closed() {
    use serde_json::json;
    for (reply,stage,code) in [
        (json!({"CoreDevice.error":"PRIVATE"}),"display_request","display_rejected"),
        (json!({"unknown":"PRIVATE"}),"display_response","display_output_missing"),
        (json!(["PRIVATE"]),"display_response","display_envelope_invalid"),
        (json!({"CoreDevice.output":"PRIVATE"}),"display_response","display_output_invalid"),
        (json!({"CoreDevice.output":{}}),"display_field_missing","display_current"),
        (json!({"CoreDevice.output":{"current":true,"displays":{}}}),"display_field_invalid","display_list"),
        (json!({"CoreDevice.output":{"current":false,"displays":[]}}),"display_selection","display_stale"),
    ] {
        let e = display_reply(serde_json::from_value(reply).unwrap()).await.unwrap_err();
        assert_eq!((e.stage,e.code,e.timeout),(stage,code,false));
        assert!(!format!("{e:?}").contains("PRIVATE"));
    }
}

#[tokio::test]
async fn display_deadlines_connect_and_retry_are_distinct() {
    for stage in ["display_connect","display_request","display_reconnect"] {
        let e = display_info::call(Duration::from_millis(1),stage,
            std::future::pending::<Result<(),IdeviceError>>()).await.unwrap_err();
        assert_eq!((e.stage,e.code,e.timeout),(stage,"display_timeout",true));
    }
    let first = display_info::call(INPUT_TIMEOUT, "display_request",
        std::future::ready(Err::<(),_>(IdeviceError::Timeout))).await.unwrap_err();
    let mut retries = crate::session::ProbeRetries::default();
    retries.retry(first);
    let mut hs = RsdHandshake {
        services: Default::default(), protocol_version: 2,
        properties: Default::default(), uuid: String::new(),
    };
    let mut provider = MemoryProvider::default();
    let last = display_info::call(INPUT_TIMEOUT, "display_reconnect",
        ProbeDisplayInfoClient::connect_rsd(&mut provider, &mut hs)).await.err().unwrap();
    assert_eq!((last.stage,last.code,last.timeout),("display_reconnect","display_service_missing",false));
    assert_eq!(retries.first,Some(("display_timeout","display_request",true)));
    assert_eq!(retries.count,1);
    hs.services.insert(DISPLAY_INFO_SERVICE.into(), advertised(1));
    provider.responses.push_back((1,vec![]));
    let opened = display_info::call(INPUT_TIMEOUT,"display_connect",
        ProbeDisplayInfoClient::connect_rsd(&mut provider, &mut hs)).await.unwrap();
    let eof = read_probe_display(&mut Some(opened)).await.unwrap_err();
    assert_eq!((eof.stage,eof.code,eof.timeout),("display_request","display_xpc",false));
    let socket = IdeviceError::Socket(std::io::Error::from(std::io::ErrorKind::ConnectionReset));
    let e = display_info::call(INPUT_TIMEOUT,"display_request",
        std::future::ready(Err::<(),_>(socket))).await.unwrap_err();
    assert_eq!((e.stage,e.code,e.timeout),("display_request","display_io",false));
}

async fn check(
    enabled: bool, legacy: bool, services: usize, registration: Option<(bool,bool)>,
    mounts: Option<Vec<Value>>, expected: Option<&str>,
) {
    let mut hs = RsdHandshake {
        services: Default::default(), protocol_version: 2,
        properties: Default::default(), uuid: String::new(),
    };
    hs.services.insert(ImageMounter::rsd_service_name().into_owned(),advertised(1));
    for (n,name) in [SCREENSHOT_SERVICE,UNIVERSAL_HID_SERVICE,INDIGO_HID_SERVICE,ORIENTATION_SERVICE]
        .iter().take(services).enumerate()
    {
        hs.services.insert(name.to_string(),advertised(10 + n as u16));
    }
    let mut provider = MemoryProvider::default();
    provider.responses.push_back((1,mounter(vec![
        fields("DeveloperModeStatus", Value::Boolean(enabled)),
        fields("ImagePresent", Value::Boolean(legacy)),
    ])));
    if let Some((installed,denied)) = registration {
        hs.services.insert("com.apple.security.cryptexd.remote".into(), advertised(2));
        provider.responses.push_back((2,inventory(installed,denied)));
    }
    if let Some(entries) = mounts {
        provider.responses.push_back((1,mounter(vec![fields("EntryList",Value::Array(entries))])));
    }
    let result = verify_developer_readiness(&mut provider, &mut hs, &RemoteMode::ScreenshotProbe).await;
    assert_eq!(result.err().map(|e|e.code), expected, "enabled={enabled} legacy={legacy} services={services}");
    assert!(provider.responses.is_empty());
    let mut sent = Vec::new();
    for mut stream in provider.probes {
        stream.read_to_end(&mut sent).await.unwrap();
    }
    let commands = String::from_utf8_lossy(&sent);
    assert!(commands.contains("QueryDeveloperModeStatus"));
    assert_eq!(commands.contains("LookupImage"),enabled);
    assert_eq!(commands.contains("copy-installed"),registration.is_some());
    for forbidden in ["uninstall", "install\0", "MountImage", "UnmountImage", "ReceiveBytes",
                      "QueryNonce", "read-personalization-id", "get-nonce"] {
        assert!(!commands.contains(forbidden));
    }
}

#[tokio::test]
async fn registered_cryptex_can_pass_when_personalized_is_false() {
    check(true,false,4,Some((true,false)),None,None).await;
    check(true,true,4,None,None,None).await;
    check(true,false,3,Some((true,false)),None,Some("developer_image_incompatible")).await;
}

#[tokio::test]
async fn stale_lookup_and_inconclusive_observations_never_enable_input() {
    let unknown = Some("developer_image_connection_failed");
    for legacy in [true,false] {
        check(true,legacy,0,Some((false,false)),Some(vec![]),Some("developer_image_unavailable")).await;
        check(true,legacy,0,Some((false,false)),Some(vec![Value::String("unknown".into())]),unknown).await;
        check(true,legacy,0,Some((false,true)),None,unknown).await;
    }
    check(true,false,4,None,None,unknown).await;
    check(false,true,4,None,None,Some("developer_mode_disabled")).await;
}

#[test]
fn read_only_candidate_never_becomes_a_control_surface() {
    use serde_json::json;
    let classify = |items:Vec<serde_json::Value>| {
        let output = serde_json::from_value(json!({"current":true,"displays":items})).unwrap();
        display_info::candidate(&output)
    };
    let blank = without_backlight();
    let first = classify(vec![blank.clone()]).unwrap();
    let mut item = blank.clone();
    item["uniqueId"] = json!("first");
    let named = classify(vec![item.clone()]).unwrap();
    assert_ne!(first, named);
    item["uniqueId"] = json!("next");
    assert_ne!(named, classify(vec![item.clone()]).unwrap());
    item["active"] = json!(true);
    assert_ne!(first, classify(vec![item.clone()]).unwrap());
    assert_ne!(first, classify(vec![panel()]).unwrap());
    let idle = json!({"type":{"wireless":{}},"primary":false,"active":false});
    for second in [idle, panel(), blank.clone()] {
        assert_eq!(classify(vec![blank.clone(),second]).unwrap_err().code,"display_ambiguous");
    }
    for (field, value, reason) in [
        ("active",json!(false),"display_no_active"),
        ("backlightState",json!("off"),"display_no_active"),
        ("primary",json!(false),"display_unexpected"),
        ("mirrored",json!(true),"display_mirrored"),
        ("mirrorOf",json!("PRIVATE"),"display_mirrored"),
        ("type",json!({"integrated":{"mirroring":true}}),"display_mirrored"),
        ("currentOrientation",json!("rot180"),"display_check_orientation"),
        ("nativeOrientation",json!("rot180"),"display_check_orientation"),
        ("uniqueId",json!(" "),"display_id"),
        ("type",json!({"wireless":{}}),"display_unexpected"),
    ] {
        let mut item = blank.clone();
        item[field] = value;
        let err = classify(vec![item]).unwrap_err();
        assert_eq!((err.code,err.retryable),(reason,false));
        assert!(!format!("{err:?}").contains("PRIVATE"));
    }
    let mut conflict = panel();
    conflict["active"] = json!(false);
    assert_eq!(classify(vec![conflict]).unwrap_err().code,"display_state_conflict");
    for field in ["currentOrientation","nativeOrientation"] {
        let mut item = blank.clone();
        item.as_object_mut().unwrap().remove(field);
        assert_eq!(classify(vec![item]).unwrap_err().stage,"display_field_missing");
    }
}

fn check_services(change: bool, rotation: &str, device: &str, wide: bool) -> (RsdHandshake, MemoryProvider) {
    use serde_json::json;
    let mut hs = RsdHandshake {
        services: Default::default(), protocol_version: 2,
        properties: Default::default(), uuid: String::new(),
    };
    let mut provider = MemoryProvider::default();
    let mut panels = Vec::new();
    let mut rotations = Vec::new();
    for i in 0..5 {
        let mut item = without_backlight();
        item["currentOrientation"] = json!(rotation);
        if change && i == 2 { item["uniqueId"] = json!("changed"); }
        panels.extend(xpc_reply(serde_json::from_value(json!({"CoreDevice.output":{
            "current":true, "displays":[item]}})).unwrap()));
        rotations.extend(xpc_reply(serde_json::from_value(json!({
            "currentDeviceOrientation":device,"currentDeviceNonFlatOrientation":device,
            "currentDeviceOrientationLocked":false})).unwrap()));
    }
    // A generated 1x2 RGB PNG. Native checks framing and orientation only.
    let sample = if wide { Value::Data(vec![137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,2,0,0,0,1,
        8,2,0,0,0,123,64,232,221,0,0,0,11,73,68,65,84,120,156,99,96,0,3,0,0,7,0,1,178,134,172,244,
        0,0,0,0,73,69,78,68,174,66,96,130]) } else {
        Value::Data(vec![137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,0,1,0,0,0,2,
        8,2,0,0,0,22,227,33,112,0,0,0,16,73,68,65,84,120,156,99,80,80,80,96,56,113,226,4,
        0,6,248,2,185,97,202,204,13,0,0,0,0,73,69,78,68,174,66,96,130]) };
    let images = xpc_reply(fields("CoreDevice.output", fields("image",sample))).repeat(2);
    for (name,port,bytes) in [(DISPLAY_INFO_SERVICE,1,panels),(ORIENTATION_SERVICE,2,rotations),
                              (SCREENSHOT_SERVICE,3,images)] {
        hs.services.insert(name.into(), advertised(port));
        provider.responses.push_back((port,bytes));
    }
    (hs,provider)
}

#[tokio::test]
async fn read_only_probe_checks_evidence_on_both_sides_and_never_emits_input_ready() {
    use crate::session::EventEmitterTestFixture;
    for (change,portrait,valid,code) in [
        (false,true,false,"display_check_expired"),
        (true,true,true,"display_check_changed"),
        (false,false,true,"display_check_orientation"),
    ] {
        let device = if portrait { "portrait" } else { "landscapeLeft" };
        let (mut hs,mut provider) = check_services(change,"rot0",device,false);
        let fixture = EventEmitterTestFixture::new();
        let result = display_info::check(&DeveloperReady,&mut provider,&mut hs,&fixture.emitter(),
            || if valid { 2 } else { 0 }).await;
        assert_eq!(result.unwrap_err().code,code);
        assert_eq!(fixture.pending_event_count(),if !valid { 0 } else if !portrait { 1 } else { 2 });
    }
    for (rotation,device,tag) in [("rot0","portrait",0),("rot90","landscapeRight",8),("rot270","landscapeLeft",4)] {
        checked_rounds(rotation, device, tag).await;
    }
}

async fn checked_rounds(rotation: &str, device: &str, tag: u32) {
    use crate::session::EventEmitterTestFixture;
    let (mut hs,mut provider) = check_services(false,rotation,device,tag != 0);
    let fixture = EventEmitterTestFixture::new();
    let emitter = fixture.emitter();
    let round = std::cell::Cell::new(tag | 2);
    let work = display_info::check(&DeveloperReady,&mut provider,&mut hs,&emitter,|| round.get());
    tokio::pin!(work);
    let expected = match tag {
        0 => DhOrientation::Portrait, 4 => DhOrientation::LandscapeLeft, 8 => DhOrientation::LandscapeRight,
        _ => unreachable!(),
    };
    for first in [true,false] {
        let wait = tokio::time::timeout(Duration::from_millis(100), &mut work).await;
        assert!(wait.is_err(), "unexpected termination: {wait:?}");
        fixture.assert_inspection_round(first,expected);
        round.set(tag | 3);
    }
    // Drop the pending task as the outer cancellation select does.
}

#[tokio::test]
async fn check_rejects_opposite_direction_and_unrotated_pixels() {
    use crate::session::EventEmitterTestFixture;
    for (device,wide,pulse,code) in [
        ("landscapeLeft",true,6,"display_check_orientation"),
        ("landscapeRight",true,6,"display_check_direction"),
        ("landscapeRight",false,10,"display_check_dimensions"),
    ] {
        let (mut hs,mut provider) = check_services(false,"rot90",device,wide);
        let fixture = EventEmitterTestFixture::new();
        let result = display_info::check(&DeveloperReady,&mut provider,&mut hs,&fixture.emitter(),|| pulse).await;
        assert_eq!(result.unwrap_err().code,code);
        assert!(fixture.pending_event_count() <= 2);
    }
}
