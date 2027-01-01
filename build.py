#!/usr/bin/env python3
"""Локальная сборка утилиты для MacBook Pro M5 Max."""
import argparse
import hashlib
import re
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("destination", type=Path, nargs="?", default=Path.home() / "Applications" / "Термометр.app")
parser.add_argument("--test", action="store_true", help="Проверить программу без записи в оборудование")
parser.add_argument("--window-test", action="store_true", help="Проверить окно и обновление показаний в фоне")
parser.add_argument("--eset-fixture", action="store_true", help="Проверить паузу и возобновление ESET на временной папке")
args = parser.parse_args()
target = args.destination.resolve()

def run(*items):
    subprocess.run(list(map(str, items)), check=True, cwd=root)

def swift(files, out, optimize=True):
    run("xcrun", "swiftc", "-swift-version", "5", "-target", "arm64-apple-macosx14.0",
        "-O" if optimize else "-Onone", "-whole-module-optimization", *files, "-o", out)

def sign(item, *options):
    run("codesign", "--sign", "-", "--force", "--options", "runtime", *options, item)

src = lambda *files: [root / "Sources" / (f+".swift") for f in files]
common = src("Sensors", "Policy", "IPC")
eset = src("ESETLoad", "ESETScan")
interface = eset + src("ESETMonitor", "ESETPanel", "Client", "Installer", "Preferences", "Model", "FanSlider", "Dashboard",
                "HistoryStore", "History", "HistoryPanel", "ProcessKey", "CPUBrake", "ApplicationControl", "ProcessorSampler", "ProcessorPanel")
with tempfile.TemporaryDirectory(prefix="thermo-") as directory:
    work = Path(directory)
    fingerprint = work / "Hash.swift"
    brake = work / "ThermoBrake"
    swift(src("ProcessKey", "BrakeWorker"), brake)
    sign(brake, "--identifier", "ru.local.thermo.brake")
    if args.window_test:
        fingerprint.write_text('let helperFingerprint = "' + 'a'*64 + '"\nlet helperCodeHash = "' + 'b'*40 + '"\n')
        check = work / "Check.swift"
        check.write_text((root/"Sources/App.swift").read_text() + "\n" + (root/"Tests/Window.swift").read_text())
        run("xcrun", "swiftc", "-swift-version", "5", "-target", "arm64-apple-macosx14.0",
            "-D", "WINDOW_CHECK", *common, *interface, fingerprint, root / "Tests/PreferencesTests.swift", check,
            "-o", work / "Check")
        run(work / "Check")
    elif args.test or args.eset_fixture:
        fingerprint.write_text('let helperFingerprint = "' + 'a'*64 + '"\nlet helperCodeHash = "' + 'b'*40 + '"\n')
        swift(common + eset + src("Client", "Installer", "Preferences", "HistoryStore", "Power", "Fans", "Controller", "Service", "ProcessKey", "CPUBrake", "ApplicationControl", "ProcessorSampler") + [fingerprint] + sorted((root / "Tests").glob("*.swift")),
              work / "tests", False)
        sign(work / "tests", "--identifier", "ru.local.thermo")
        run(work / "tests", *(["--eset-fixture"] if args.eset_fixture else []))
    else:
        if target.suffix != ".app" or target.exists():
            raise SystemExit("Укажите свободный путь с расширением .app. Существующее приложение не заменено.")
        bundle = work / "Термометр.app"
        contents = bundle / "Contents"
        for directory in ["MacOS", "Resources", "Helpers"]:
            (contents / directory).mkdir(parents=True)
        shutil.copyfile(brake, contents / "Helpers/ThermoBrake")
        (contents / "Helpers/ThermoBrake").chmod(0o755)
        helper = contents / "Helpers/ThermoControl"
        swift(common + src("Fans", "Power", "Controller", "Service", "Helper"), helper)
        sign(helper, "--identifier", "ru.local.thermo.control")
        info = subprocess.check_output(["codesign", "-dvvv", helper], stderr=subprocess.STDOUT, text=True)
        helper_hash = re.search(r"^CDHash=([a-f0-9]{40})$", info, flags=re.MULTILINE).group(1)
        fingerprint.write_text('let helperFingerprint = "' + hashlib.sha256(helper.read_bytes()).hexdigest() +
                               '"\nlet helperCodeHash = "' + helper_hash + '"\n')
        swift(common + interface + src("App") + [fingerprint], contents / "MacOS/Thermo")
        shutil.copyfile(root / "Resources/Info.plist", contents / "Info.plist")
        icons = work / "Thermo.iconset"
        icons.mkdir()
        run("xcrun", "swift", "Tools/Icon.swift", icons)
        run("iconutil", "-c", "icns", icons, "-o", contents / "Resources/AppIcon.icns")
        sign(bundle)
        run("codesign", "--verify", "--deep", "--strict", bundle)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copytree(bundle, target)
        run("codesign", "--verify", "--deep", "--strict", target)
        print(target)
