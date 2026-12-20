"""Real process/LaunchServices checks, limited to project-owned fixture apps."""
import os
import plistlib
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

root = Path(__file__).resolve().parents[1]
work = root / ".build/installer-check"
work.mkdir(parents=True, exist_ok=True)
helper = work / "launch-client"
subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-module-cache-path", str(root / ".build/module-cache"), str(root / "scripts/installer-launch.swift"), "-o", str(helper)], check=True)
fixture_source = work / "fixture.swift"
fixture_source.write_text(r'''import AppKit
import Darwin
let version = "VERSION"
let log = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("launch.log")
try! "\(version)|\(getpid())|\(getuid())".write(to: log, atomically: true, encoding: .utf8)
signal(SIGTERM, SIG_IGN)
let shutdown = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
shutdown.setEventHandler { exit(0) }; shutdown.resume()
let app = NSApplication.shared; app.setActivationPolicy(.accessory); app.run()
''')

def bundle(folder, version):
    app = folder / "@@name@@.app"
    (app / "Contents/MacOS").mkdir(parents=True, exist_ok=True)
    with (app / "Contents/Info.plist").open("wb") as f:
        plistlib.dump(dict(CFBundleIdentifier="@@namespace@@.@@lower@@-installer-fixture." + folder.name,
                          CFBundleName="@@stem@@ Installer Fixture", CFBundleExecutable="@@stem@@Agent",
                          CFBundlePackageType="APPL", CFBundleShortVersionString=version,
                          CFBundleVersion=version, LSUIElement=True), f)
    source = folder / "main.swift"
    source.write_text(fixture_source.read_text().replace("VERSION", version))
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(root / ".build/module-cache"), str(source), "-o", str(app / "Contents/MacOS/@@stem@@Agent")], check=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
    return app

def stop(app, timeout=20, check=True):
    return subprocess.run(["/bin/sh", "-c", '. "$1"; @@lower@@_stop "$2" "$3"', "fixture", str(root / "scripts/pkg/runtime.sh"), str(app), str(timeout)], check=check)

def launch(app, version):
    subprocess.run([str(helper), str(app), version, version], check=True)
    actual, pid, uid = (app.parent / "launch.log").read_text().split("|")
    assert actual == version and int(uid) == os.getuid()
    return int(pid)

def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False

app = bundle(work / "installed", "1")
decoy = bundle(work / "other-copy", "9")
old = decoy_pid = new = None
stubborn = None
try:
    # First installation has no previous client; unrelated same-name copy survives.
    stop(app)
    decoy_pid = launch(decoy, "9")
    old = launch(app, "1")
    assert launch(app, "1") == old, "A racing wake must reuse the exact existing GUI"
    stop(app)
    assert not alive(old) and alive(decoy_pid), "Only exact installed executable may stop"
    app = bundle(work / "installed", "2")
    new = launch(app, "2")
    assert new != old and alive(new) and not alive(old), "New binary must be running, old PID gone"
    result = subprocess.run([str(helper), str(app), "wrong", "wrong"])
    assert result.returncode != 0, "Version mismatch must refuse launch"
    stop(app)
    assert not alive(new) and alive(decoy_pid)
    # No forced kill or file replacement when an old client ignores TERM.
    stubborn_app = work / "stubborn/@@name@@.app"
    exe = stubborn_app / "Contents/MacOS/@@stem@@Agent"
    exe.parent.mkdir(parents=True, exist_ok=True)
    source = work / "stubborn.c"
    source.write_text("#include <signal.h>\n#include <unistd.h>\nint main(){signal(SIGTERM,SIG_IGN);for(;;)pause();}\n")
    subprocess.run(["xcrun", "clang", str(source), "-o", str(exe)], check=True)
    stubborn = subprocess.Popen([str(exe)])
    time.sleep(0.2)
    assert stop(stubborn_app, 1, check=False).returncode != 0 and alive(stubborn.pid)
    # Offline target scripts must not touch the live installed client.
    for name in ("preinstall", "postinstall"):
        subprocess.run(["/bin/sh", str(root / "scripts/pkg" / name), "pkg", "destination", str(work / "offline")], check=True)
    print("PASS: exact-path stop, decoy isolation, old→new runtime version/PID/UID, version refusal, timeout/no force-kill, offline target skip")
finally:
    stop(app, check=False)
    stop(decoy, check=False)
    if stubborn is not None:
        stubborn.kill(); stubborn.wait()
