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
assert info["CFBundleShortVersionString"] == "1.0.45"
assert info["CFBundleVersion"] == "45"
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
# The Live Activity for copies and moves: a WidgetKit extension in PlugIns with the app's version, and the
# app must say it supports Live Activities.
assert info.get("NSSupportsLiveActivities") is True, "The app doesn't declare Live Activities"
appex = app / "PlugIns/NewexplorerTransferActivity.appex"
assert appex.exists(), "The Live Activity extension is not embedded"
appex_info = plistlib.loads((appex / "Info.plist").read_bytes())
assert appex_info["NSExtension"]["NSExtensionPointIdentifier"] == "com.apple.widgetkit-extension"
assert appex_info["CFBundleIdentifier"] == info["CFBundleIdentifier"] + ".transferactivity"
assert appex_info["CFBundleShortVersionString"] == info["CFBundleShortVersionString"]
assert appex_info["CFBundleVersion"] == info["CFBundleVersion"]
check_dependencies(appex / appex_info["CFBundleExecutable"])
# Copies keep running outside the app (BGContinuedProcessingTask) only when this identifier is permitted.
assert f"{info['CFBundleIdentifier']}.transfer.*" in info["BGTaskSchedulerPermittedIdentifiers"]

# The Windows NewExplorer Companion built by the companion-windows job travels inside the IPA, so the phone
# can update an older Companion over the USB cable. It must be a 64-bit Windows program of this exact version.
companion = Path("build/companion/newexplorer-companion.exe")
assert companion.exists(), "The Windows Companion from the companion-windows job is missing"
exe = companion.read_bytes()
pe = int.from_bytes(exe[0x3C:0x40], "little")
assert exe[:2] == b"MZ" and exe[pe:pe + 4] == b"PE\0\0" and int.from_bytes(exe[pe + 4:pe + 6], "little") == 0x8664, \
    "The Companion is not a 64-bit Windows program"
marker = f"NewExplorerCompanion/{info['CFBundleShortVersionString']}".encode()
found = exe.find(marker)
assert found >= 0 and exe[found + len(marker):found + len(marker) + 1] not in b"0123456789.", \
    "The Companion's version doesn't match the app"
sums = Path("build/companion/SHA256.txt")
if sums.exists():
    assert sums.read_text().split()[0] == hashlib.sha256(exe).hexdigest(), "The Companion doesn't match its SHA256.txt"
output = Path("output")
output.mkdir(exist_ok=True)
payload = output / "Payload"
payload.mkdir(exist_ok=True)
copy = payload / app.name
shutil.copytree(app, copy, dirs_exist_ok=True)
for signature in list(copy.rglob("_CodeSignature")):
    shutil.rmtree(signature)
shutil.copyfile(companion, copy / companion.name)
ipa = output / f"NewExplorer-v{info['CFBundleShortVersionString']}-unsigned.ipa"
subprocess.run(["ditto", "-c", "-k", "--keepParent", str(payload), str(ipa)], check=True)
with zipfile.ZipFile(ipa) as archive:
    assert archive.testzip() is None
    assert "Payload/Newexplorer.app/Newexplorer" in archive.namelist()
    assert "Payload/Newexplorer.app/PlugIns/NewexplorerTransferActivity.appex/NewexplorerTransferActivity" in archive.namelist()
    assert archive.read("Payload/Newexplorer.app/newexplorer-companion.exe") == exe
digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
(output / "SHA256.txt").write_text(f"{digest}  {ipa.name}\n")
print(ipa, ipa.stat().st_size, "bytes")
