"""Prepare a separate guarded DeviceHub Rust tree after the pinned bootstrap."""
from pathlib import Path
import shutil
import sys

HERE = Path(__file__).resolve().parent
if __package__:
    from . import diagnostics
else:
    import diagnostics


def replace(path, before, after):
    source = path.read_text()
    if source.count(before) != 1:
        raise ValueError(f"Unexpected upstream pairing source: {path}")
    path.write_text(source.replace(before, after))


def prepare(hub, dest):
    if dest.exists():
        raise FileExistsError(dest)
    shutil.copytree(hub / "Rust", dest / "Rust", ignore=shutil.ignore_patterns("Artifacts", ".build", "target"))
    (dest / "Vendor").mkdir()
    (dest / "Vendor/idevice").symlink_to((hub / "Vendor/idevice").resolve(strict=True), target_is_directory=True)
    crate = dest / "Rust/DeviceHubFFI"
    replace(crate / "Cargo.toml", "[dependencies]", '[dependencies]\nlibc = "0.2"')
    replace(dest / "Rust/Cargo.lock", ' "idevice",\n "plist",', ' "idevice",\n "libc",\n "plist",')
    shutil.copyfile(HERE / "local_peer.rs", crate / "src/local_peer.rs")
    shutil.copyfile(HERE / "readiness.rs", crate / "src/readiness.rs")
    protocol = crate / "src/protocol.rs"
    replace(protocol, "struct DeveloperReady;", '#[path = "readiness.rs"]\nmod readiness;\n\nstruct DeveloperReady;')
    replace(protocol, "verify_developer_readiness(&mut adapter, &mut handshake).await?",
            "verify_developer_readiness(&mut adapter, &mut handshake, &operation.mode).await?")
    replace(protocol, """    handshake: &mut RsdHandshake,
) -> Result<DeveloperReady, PublicFailure> {""",
            """    handshake: &mut RsdHandshake,
    mode: &RemoteMode,
) -> Result<DeveloperReady, PublicFailure> {""")
    replace(protocol, """    if !handshake.services.contains_key(service_name.as_ref()) {
        return Err(developer_image_unavailable());""",
            """    if !handshake.services.get(service_name.as_ref()).is_some_and(|s| s.port != 0) {
        return Err(developer_image_connection_failed());""")
    # Preserve authentication, RSD identity validation and the entire original
    # Developer Mode gate. Only replace the single legacy presence decision.
    replace(protocol, """        Ok(Ok(true)) => Ok(DeveloperReady),
        Ok(Ok(false)) | Ok(Err(IdeviceError::NotFound)) => Err(developer_image_unavailable()),""",
            """        Ok(Ok(present)) => {
            drop(image_mounter);
            readiness::check(provider, handshake, present, mode).await
        }
        Ok(Err(IdeviceError::NotFound)) => {
            drop(image_mounter);
            readiness::check(provider, handshake, false, mode).await
        }""")
    replace(crate / "src/lib.rs", "mod protocol;", "mod local_peer;\nmod protocol;")
    replace(crate / "src/protocol.rs", "    emitter.phase(DhConnectionPhase::Pairing, DhSessionState::Running)?;",
            """    if !crate::local_peer::allowed(stream.local_addr(), stream.peer_addr()) {
        return Err(PublicFailure::new(
            "nonlocal_pairing_peer", "pairing_listener", false,
            "This device could not verify a same-device pairing connection.",
        ));
    }
    emitter.phase(DhConnectionPhase::Pairing, DhSessionState::Running)?;""")
    # The host references this symbol so a previously built unguarded archive
    # cannot silently satisfy a new build.
    with (crate / "src/lib.rs").open("a") as output:
        output.write('\n/// Requires local peer validation before standard pairing.\n#[unsafe(no_mangle)]\npub extern "C" fn sauger_local_pairing_version() -> u32 { 1 }\n')
    with (crate / "include/device_hub_ffi.h").open("a") as output:
        output.write("\nuint32_t sauger_local_pairing_version(void);\n")
        output.write("uint32_t sauger_readiness_version(void);\n")
    diagnostics.prepare(hub, dest, replace)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]), Path(sys.argv[2]))
