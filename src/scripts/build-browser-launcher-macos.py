"""Build a project-local Dock launcher; does not install it, alter Dock or restart Chrome."""
from pathlib import Path
import argparse, plistlib, shutil, subprocess

p=argparse.ArgumentParser();p.add_argument("--browser",choices=["chrome","yandex"],default="chrome");a=p.parse_args()
root=Path(__file__).resolve().parents[1]
if a.browser=="chrome": path=Path("/Applications/Google Chrome.app"); name="Chrome — @@short@@"; identifier="com.google.Chrome"
else: path=Path("/Applications/Yandex.app"); name="Яндекс — @@short@@"; identifier="ru.yandex.desktop.yandex-browser"
info=plistlib.loads((path/"Contents/Info.plist").read_bytes())
assert info["CFBundleIdentifier"]==identifier
out=root/"dist"/(name+".app");mac=out/"Contents/MacOS";resources=out/"Contents/Resources"
mac.mkdir(parents=True,exist_ok=True);resources.mkdir(parents=True,exist_ok=True)
work=root/".build/browser-launcher";work.mkdir(parents=True,exist_ok=True)
for arch in ("arm64","x86_64"):
 subprocess.run(["xcrun","swiftc","-swift-version","5","-target",arch+"-apple-macosx13.0","-module-cache-path",str(root/".build/module-cache"),str(root/"scripts/BrowserLauncher.swift"),"-o",str(work/arch)],check=True)
subprocess.run(["/usr/bin/lipo","-create",str(work/"arm64"),str(work/"x86_64"),"-output",str(mac/"@@stem@@BrowserLauncher")],check=True)
data=dict(CFBundleName=name,CFBundleDisplayName=name,CFBundleIdentifier="@@namespace@@.@@lower@@-browser."+a.browser,CFBundleExecutable="@@stem@@BrowserLauncher",CFBundlePackageType="APPL",CFBundleShortVersionString="1.0",CFBundleVersion="1",LSUIElement=True,LSMinimumSystemVersion="13.0",@@stem@@BrowserPath=str(path),@@stem@@BrowserIdentifier=identifier)
icon=info.get("CFBundleIconFile","")
if icon:
 if not Path(icon).suffix:icon+=".icns"
 source=path/"Contents/Resources"/icon
 if source.is_file():shutil.copyfile(source,resources/"Browser.icns");data["CFBundleIconFile"]="Browser.icns"
(out/"Contents/Info.plist").write_bytes(plistlib.dumps(data))
subprocess.run(["/usr/bin/codesign","--force","--sign","-",str(out)],check=True)
subprocess.run(["/usr/bin/codesign","--verify","--deep","--strict",str(out)],check=True)
subprocess.run([str(mac/"@@stem@@BrowserLauncher"),"--describe"],check=True)
print(out)
