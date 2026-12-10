// Puts the NewExplorer app icon into newexplorer-companion.exe on Windows (resource 1, used by the tray
// and the desktop window too). Other targets build without it.
fn main() {
    println!("cargo:rerun-if-changed=assets/companion.rc");
    println!("cargo:rerun-if-changed=assets/newexplorer.ico");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let result = embed_resource::compile("assets/companion.rc", embed_resource::NONE);
    if cfg!(windows) {
        // A Windows build must carry the icon.
        result.manifest_required().unwrap();
    } else {
        // Cross-checking from another system may have no resource compiler.
        result.manifest_optional().unwrap();
    }
}
