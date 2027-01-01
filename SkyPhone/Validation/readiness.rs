//! Sauger adaptation of the read-only checks in skydive-ios 42217f27
//! (Patches/phone-ddi.rs and Patches/idevice-cryptex.patch). No download,
//! personalization, mounting, registration, repair, or persistent state.
//! Invoked only after Pair Verify, authenticated RSD and Developer Mode.
use super::{
    DeveloperReady, IdeviceError, ImageMounter, PublicFailure, RemoteMode, RsdHandshake, RsdProvider,
    RsdService, SCREENSHOT_SERVICE, UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE,
    developer_image_connection_failed, developer_image_incompatible, developer_image_unavailable,
};
use idevice::{RemoteXpcClient, xpc::{Dictionary, XPCObject}};
use std::{borrow::Cow, time::Duration};

const INVENTORY_SERVICE: &str = "com.apple.security.cryptexd.remote";
const DDI: &str = "com.apple.MobileAsset.DDI";
const CONTROLS: [&str; 4] = [
    SCREENSHOT_SERVICE, UNIVERSAL_HID_SERVICE, INDIGO_HID_SERVICE, ORIENTATION_SERVICE,
];

/// Require a matching read-only adapter in a linked app.
#[unsafe(no_mangle)]
pub extern "C" fn sauger_readiness_version() -> u32 { 1 }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Inventory { Registered, Absent, Unknown }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Status { Prepared, Missing, Unknown, Incomplete }

// An affirmative legacy lookup can outlive an unmount. Conversely, a
// Cryptex1 registration need not appear in a legacy lookup. The four live
// services, actual first frame and HID readiness are separate requirements.
fn classify(legacy: bool, services: usize, required: usize, inventory: Inventory, mounts_empty: bool) -> Status {
    if legacy && services == required {
        return Status::Prepared;
    }
    match inventory {
        Inventory::Registered if services == required => Status::Prepared,
        Inventory::Registered => Status::Incomplete,
        Inventory::Absent if services == 0 && mounts_empty => Status::Missing,
        Inventory::Absent if services > 0 && services < required => Status::Incomplete,
        _ => Status::Unknown,
    }
}

fn parse_reply(value: &plist::Value) -> Option<Inventory> {
    let root = value.as_dictionary()?;
    if root.contains_key("cferr") || root.get("error")?.as_signed_integer()? != 0 {
        return None;
    }
    let entries = root.get("argv")?.as_dictionary()?.get("remote-cryptex-array")?.as_array()?;
    let mut found = false;
    for entry in entries {
        let id = entry.as_dictionary()?.get("remote-cryptex-identifier")?.as_string()?;
        if id.is_empty() || id.trim() != id { return None; }
        if id == DDI {
            if found { return None; }
            found = true;
        }
    }
    Some(if found { Inventory::Registered } else { Inventory::Absent })
}

// Use the pinned transport on the authenticated session. The only supported
// operation of this client is a single read. Never persist the reply or
// surface daemon errors, identifiers or inventory entries in diagnostics.
struct Registration(Inventory);
impl RsdService for Registration {
    fn rsd_service_name() -> Cow<'static, str> { Cow::Borrowed(INVENTORY_SERVICE) }

    async fn from_stream(stream: Box<dyn idevice::ReadWrite>) -> Result<Self, IdeviceError> {
        let mut client = RemoteXpcClient::new(stream).await?;
        client.do_handshake().await?;
        let mut request = Dictionary::new();
        request.insert("routine".into(), XPCObject::String("copy-installed".into()));
        request.insert("argv".into(), XPCObject::Dictionary(Dictionary::new()));
        client.send_object(request, true).await?;
        Ok(Self(parse_reply(&client.recv().await?).unwrap_or(Inventory::Unknown)))
    }
}

async fn inspect(
    provider: &mut impl RsdProvider,
    handshake: &mut RsdHandshake,
    legacy: bool,
    mode: &RemoteMode,
) -> Status {
    let required = match mode {
        RemoteMode::Screenshot => &CONTROLS[..1],
        RemoteMode::ScreenshotProbe | RemoteMode::ControlStream => &CONTROLS[..],
        RemoteMode::PairVerify => return Status::Unknown,
    };
    let mut services = 0;
    for name in required {
        if let Some(service) = handshake.services.get(*name) {
            if service.port == 0 { return Status::Unknown; }
            services += 1;
        }
    }
    // Fast path from the pinned reference, strengthened for control sessions.
    // No extra remote read is needed when both signals are already positive.
    if legacy && services == required.len() { return Status::Prepared; }
    let Some(service) = handshake.services.get(INVENTORY_SERVICE) else {
        return if legacy { Status::Incomplete } else { Status::Unknown };
    };
    if service.port == 0 || !service.uses_remote_xpc { return Status::Unknown; }
    let Ok(Registration(inventory)) = Registration::connect_rsd(provider, handshake).await else {
        return Status::Unknown;
    };
    // Explicit, well-formed absence AND an empty mount inventory are required
    // to say "missing". Never infer this from a timeout or an unfamiliar mount.
    let mut mounts_empty = false;
    if inventory == Inventory::Absent && services == 0 {
        let Ok(mut mounter) = ImageMounter::connect_rsd(provider, handshake).await else {
            return Status::Unknown;
        };
        mounts_empty = mounter.copy_devices().await.is_ok_and(|entries| entries.is_empty());
    }
    classify(legacy, services, required.len(), inventory, mounts_empty)
}

pub(super) async fn check(
    provider: &mut impl RsdProvider,
    handshake: &mut RsdHandshake,
    legacy: bool,
    mode: &RemoteMode,
) -> Result<DeveloperReady, PublicFailure> {
    let status = tokio::time::timeout(Duration::from_secs(5), inspect(provider, handshake, legacy, mode))
        .await.map_err(|_| developer_image_connection_failed().timed_out())?;
    match status {
        Status::Prepared => Ok(DeveloperReady),
        Status::Missing => Err(developer_image_unavailable()),
        Status::Unknown => Err(developer_image_connection_failed()),
        Status::Incomplete => Err(developer_image_incompatible()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::{Dictionary as Fields, Value};

    fn reply(ids: &[&str]) -> Value {
        let entries = ids.iter().map(|id| {
            let mut entry = Fields::new();
            entry.insert("remote-cryptex-identifier".into(), Value::String(id.to_string()));
            Value::Dictionary(entry)
        }).collect();
        let mut payload = Fields::new();
        payload.insert("remote-cryptex-array".into(), Value::Array(entries));
        let mut root = Fields::new();
        root.insert("error".into(), Value::Integer(0.into()));
        root.insert("argv".into(), Value::Dictionary(payload));
        Value::Dictionary(root)
    }

    #[test]
    fn cryptex_only_is_accepted_only_with_all_controls() {
        let registered = parse_reply(&reply(&["other", DDI])).unwrap();
        assert_eq!(classify(false, 4, 4, registered, false), Status::Prepared);
        for n in 0..4 {
            assert_eq!(classify(false, n, 4, registered, false), Status::Incomplete);
            assert_eq!(classify(true, n, 4, registered, false), Status::Incomplete);
        }
    }

    #[test]
    fn missing_needs_two_empty_inventories_and_no_services() {
        let absent = parse_reply(&reply(&[])).unwrap();
        for legacy in [false, true] {
            assert_eq!(classify(legacy, 0, 4, absent, true), Status::Missing);
            assert_eq!(classify(legacy, 0, 4, absent, false), Status::Unknown);
            assert_eq!(classify(legacy, 0, 4, Inventory::Unknown, true), Status::Unknown);
        }
        assert_eq!(classify(false, 4, 4, absent, true), Status::Unknown);
        assert_eq!(classify(true, 4, 4, Inventory::Unknown, false), Status::Prepared);
    }

    #[test]
    fn malformed_duplicate_or_denied_is_not_absence() {
        for value in [Value::Dictionary(Fields::new()), reply(&[DDI, DDI]), reply(&["  "]), reply(&["other", ""])] {
            assert_eq!(parse_reply(&value), None);
        }
        for field in ["error", "cferr", "argv"] {
            let mut data = reply(&[]);
            data.as_dictionary_mut().unwrap().insert(field.into(), Value::Integer(1.into()));
            assert_eq!(parse_reply(&data), None);
        }
    }
}
