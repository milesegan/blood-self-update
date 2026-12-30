"""Invoked by the opt-in Blood test with a new TempDir."""
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import time
import uuid
from pathlib import Path

root = Path(sys.argv[1]).resolve()
assert not list(root.iterdir())
identity = os.environ["BLOOD_FIXTURE_IDENTITY"]
assert identity.startswith("Developer ID Application: ")
identifier = "org.example.BloodFixture.x" + uuid.uuid4().hex
entitlements = root / "sandbox.plist"
entitlements.write_bytes(plistlib.dumps({"com.apple.security.app-sandbox": True}))
signer = subprocess.Popen(["node", "fixture/sign.mjs"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
key = signer.stdout.readline().decode().strip()
assert key

def sign(path, *extra):
    subprocess.run(["codesign", "--sign", identity, "--timestamp=none", "--options", "runtime",
                    *extra, path], check=True)

def build(parent, build_number, payload=None, manifest=None, publisher=key):
    app = parent / "Demo.app"
    contents = app / "Contents"
    helper = contents / "XPCServices/Installer.xpc"
    for folder, binary, bid, kind in [(helper, "Installer", identifier + ".installer", "XPC!"),
                                       (app, "Demo", identifier, "APPL")]:
        dest = folder / "Contents/MacOS"
        dest.mkdir(parents=True)
        shutil.copy2(Path(".blood/mac") / binary, dest / binary)
        info = dict(CFBundleExecutable=binary, CFBundleIdentifier=bid, CFBundlePackageType=kind,
                    CFBundleVersion=str(build_number), CFBundleShortVersionString="0.7",
                    LSMinimumSystemVersion="15.0")
        if folder == helper:
            info["XPCService"] = dict(ServiceType="Application", JoinExistingSession=True)
        else:
            info["LSUIElement"] = True
            info["BloodUpdate"] = dict(app="demo", artifact="desktop", channel="stable", key=publisher,
                                       name="Demo", target="darwin-aarch64", directory="https://fixture.invalid/",
                                       feed="https://fixture.invalid/feed.json")
        (folder / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    if payload:
        resources = contents / "Resources"
        resources.mkdir()
        shutil.copyfile(payload, resources / "payload.tar.gz")
        (resources / "feed.json").write_bytes(manifest)
    sign(helper)
    sign(app, "--entitlements", entitlements)
    subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)
    return app

candidate = build(root / "new", 11)
payload = root / "Demo-0.7.0.tar.gz"
with tarfile.open(payload, "w:gz", format=tarfile.USTAR_FORMAT) as stream:
    stream.add(candidate, "Demo.app")
manifest, _ = signer.communicate(payload.read_bytes())
assert signer.returncode == 0
# A valid publisher signature cannot authorize broken macOS code.
bad_signer = subprocess.Popen(["node", "fixture/sign.mjs"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
bad_key = bad_signer.stdout.readline().decode().strip()
broken = root / "broken.tar.gz"
(candidate / "Contents/Info.plist").write_bytes((candidate / "Contents/Info.plist").read_bytes() + b"\n")
with tarfile.open(broken, "w:gz", format=tarfile.USTAR_FORMAT) as stream:
    stream.add(candidate, "Demo.app")
bad_manifest, _ = bad_signer.communicate(broken.read_bytes())
assert bad_signer.returncode == 0
bad = build(root / "invalid", 10, broken, bad_manifest, bad_key)
refused = subprocess.run([bad / "Contents/MacOS/Demo"], capture_output=True, timeout=150)
assert refused.returncode == 6 and b"Event.Staging" in refused.stderr, refused.stderr
assert list(bad.parent.iterdir()) == [bad]
print("Refused valid Rune payload with damaged Developer ID seal")

app = build(root / "live", 10, payload, manifest)
program = app / "Contents/MacOS/Demo"
app.parent.chmod(0o555)
try:
    denied = subprocess.run([program], capture_output=True, timeout=150)
    assert denied.returncode == 7, denied.stderr
    assert b"Download https://fixture.invalid/Demo-0.7.0.tar.gz" in denied.stderr
    assert list(app.parent.iterdir()) == [app], list(app.parent.iterdir())
    assert plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleVersion"] == "10"
    print("Read-only parent returned manual download and preserved build 10")
finally:
    app.parent.chmod(0o755)
for _attempt in range(3):
    abandoned = subprocess.run([program], capture_output=True, timeout=150,
                               env=dict(os.environ, BLOOD_FIXTURE_ABANDON="1"))
    assert abandoned.returncode == 9, abandoned.stderr
    for _ in range(100):
        if list(app.parent.iterdir()) == [app]:
            break
        time.sleep(0.1)
    assert list(app.parent.iterdir()) == [app], list(app.parent.iterdir())
    assert plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleVersion"] == "10"
print("Three unacknowledged handoffs preserved build 10 and cleaned the stage")
cancelled = subprocess.run([program], capture_output=True, timeout=170,
                           env=dict(os.environ, BLOOD_FIXTURE_CANCEL="1"))
assert cancelled.returncode == 8, cancelled.stderr
assert list(app.parent.iterdir()) == [app], list(app.parent.iterdir())
assert plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleVersion"] == "10"
print("Cancelled quit preserved build 10 and cleaned the stage")
result = subprocess.run([program], stdout=subprocess.PIPE, timeout=150)
state = Path(result.stdout.decode().strip())
print("fixture state", state, flush=True)
result.check_returncode()
for _ in range(200):
    if state.with_suffix(".restored").is_file():
        break
    time.sleep(0.1)
else:
    raise AssertionError("Relaunched build failed to restore its draft")
for _ in range(100):
    if not state.with_suffix(".restored").exists() and list(app.parent.iterdir()) == [app]:
        break
    time.sleep(0.1)
assert plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleVersion"] == "11"
subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
assert not state.with_suffix(".restored").exists()
assert list(app.parent.iterdir()) == [app], list(app.parent.iterdir())
print("Build 11 relaunched with draft 42")
