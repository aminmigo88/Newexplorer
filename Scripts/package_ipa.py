"""Package an unsigned device app and check its bundled dependencies."""
from pathlib import Path
import os
import plistlib
import shutil
import subprocess
import zipfile
import hashlib

app = Path("build/device/Build/Products/Release-iphoneos/Newexplorer.app")
info = plistlib.loads((app / "Info.plist").read_bytes())
assert info["CFBundleShortVersionString"] == "0.17.31"
assert info["CFBundleVersion"] == "31"
assert info["CFBundleShortVersionString"].endswith("." + info["CFBundleVersion"]), "IPA version must end with the build number"
# The bundle ID set for this build: the BUNDLE_ID secret, or the placeholder when it isn't set.
assert info["CFBundleIdentifier"] == (os.environ.get("BUNDLE_ID") or "com.example.newexplorer"), "The app doesn't have the bundle ID set for this build"
assert info["UIFileSharingEnabled"] and info["LSSupportsOpeningDocumentsInPlace"]
assert "iPhoneOS" in info["CFBundleSupportedPlatforms"]
binary = app / info["CFBundleExecutable"]
assert "arm64" in subprocess.check_output(["lipo", "-archs", str(binary)], text=True)

# iOS 17 supplies the Swift runtime in /usr/lib/swift. The SDK publishes
# link stubs for these libraries even though the device stores them in dyld's cache.
sdk = Path(subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip())
swift_stubs = {p.stem + ".dylib" for p in (sdk / "usr/lib/swift").glob("libswift*.tbd")}

def check_dependencies(binary):
    deps = subprocess.check_output(["otool", "-L", str(binary)], text=True).splitlines()[1:]
    for line in deps:
        path = line.strip().split(" ", 1)[0]
        if path.startswith("@rpath/"):
            relative = path.removeprefix("@rpath/")
            if relative in swift_stubs:
                continue
            assert (app / "Frameworks" / relative).exists(), f"Missing embedded dependency {relative}"
    print("Verified dependencies", binary.name)

check_dependencies(binary)
smb = app / "Frameworks/AMSMB2.framework/AMSMB2"
assert smb.exists(), "The SMB framework must be embedded"
check_dependencies(smb)
assert (app / "Assets.car").exists()
for key in ["NSPhotoLibraryUsageDescription", "NSPhotoLibraryAddUsageDescription", "NSLocalNetworkUsageDescription"]:
    assert info[key]
output = Path("output")
output.mkdir(exist_ok=True)
payload = output / "Payload"
payload.mkdir(exist_ok=True)
copy = payload / app.name
shutil.copytree(app, copy, dirs_exist_ok=True)
for signature in list(copy.rglob("_CodeSignature")):
    shutil.rmtree(signature)
ipa = output / f"Newexplorer-v{info['CFBundleShortVersionString']}-unsigned.ipa"
subprocess.run(["ditto", "-c", "-k", "--keepParent", str(payload), str(ipa)], check=True)
with zipfile.ZipFile(ipa) as archive:
    assert archive.testzip() is None
    assert "Payload/Newexplorer.app/Newexplorer" in archive.namelist()
digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
(output / "SHA256.txt").write_text(f"{digest}  {ipa.name}\n")
print(ipa, ipa.stat().st_size, "bytes")
