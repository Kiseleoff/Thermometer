#!/usr/bin/env python3
"""Универсальная сборка «Термометра» для Mac с чипом Apple или Intel, macOS 14+."""
import argparse
import hashlib
import platform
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
testing = args.test or args.window_test or args.eset_fixture
architectures = ("arm64", "x86_64")
native = platform.machine()
# Запускаем тесты нативно, даже если установлен Python для Intel под Rosetta.
if native == "x86_64" and subprocess.check_output(
        ["/usr/sbin/sysctl", "-in", "sysctl.proc_translated"], text=True).strip() == "1":
    native = "arm64"
if native not in architectures:
    raise SystemExit("Для сборки нужен Mac с чипом Apple или Intel.")

def run(*items):
    subprocess.run(list(map(str, items)), check=True, cwd=root)

def swift(files, out, optimize=True):
    def compile_slice(arch, binary):
        run("xcrun", "swiftc", "-swift-version", "5", "-target", f"{arch}-apple-macosx14.0",
            "-O" if optimize else "-Onone", "-whole-module-optimization", *files, "-o", binary)

    if testing:
        compile_slice(native, out)
        return
    slices = []
    for arch in architectures:
        binary = work / arch / out.name
        binary.parent.mkdir(exist_ok=True)
        compile_slice(arch, binary)
        slices.append(binary)
    run("xcrun", "lipo", "-create", *slices, "-output", out)
    actual = subprocess.check_output(["xcrun", "lipo", "-archs", out], text=True)
    if set(actual.split()) != set(architectures):
        raise SystemExit(f"Неполная сборка {out.name}. Найденные архитектуры - {actual.strip()}.")

def sign(item, *options):
    run("codesign", "--sign", "-", "--force", "--options", "runtime", *options, item)

def code_hash(item, arch):
    info = subprocess.check_output(["codesign", "-dvvv", "-a", arch, item],
                                   stderr=subprocess.STDOUT, text=True)
    result = re.search(r"^CDHash=([a-f0-9]{40})$", info, flags=re.MULTILINE)
    if not result:
        raise SystemExit(f"Не удалось прочитать подпись {item.name} для {arch}.")
    return result.group(1)

def write_hashes(destination, digest, arm_hash, intel_hash):
    # У всего файла одна контрольная сумма, но у каждой архитектуры своя подпись.
    destination.write_text(f"""let helperFingerprint = "{digest}"
let helperArmHash = "{arm_hash}"
let helperIntelHash = "{intel_hash}"
#if arch(arm64)
let helperCodeHash = helperArmHash
#elseif arch(x86_64)
let helperCodeHash = helperIntelHash
#endif
""")

src = lambda *files: [root / "Sources" / (f+".swift") for f in files]
common = src("Sensors", "Policy", "IPC", "Power", "Fans")
eset = src("ESETLoad", "ESETScan")
interface = eset + src("ESETMonitor", "ESETPanel", "Client", "Installer", "Preferences", "Model", "FanSlider", "Dashboard",
                "HistoryStore", "History", "HistoryPanel", "ProcessKey", "CPUBrake", "ApplicationControl", "ProcessorSampler", "ProcessorPanel")
with tempfile.TemporaryDirectory(prefix="thermo-") as directory:
    work = Path(directory)
    fingerprint = work / "Hash.swift"
    brake = work / "ThermoBrake"
    swift(src("ProcessKey", "BrakeWorker"), brake)
    sign(brake, "--identifier", "ru.local.thermo.brake")
    if testing:
        write_hashes(fingerprint, "a"*64, "b"*40, "c"*40)
    if args.window_test:
        check = work / "Check.swift"
        check.write_text((root/"Sources/App.swift").read_text() + "\n" + (root/"Tests/Window.swift").read_text())
        run("xcrun", "swiftc", "-swift-version", "5", "-target", f"{native}-apple-macosx14.0",
            "-D", "WINDOW_CHECK", *common, *interface, fingerprint, root / "Tests/PreferencesTests.swift", check,
            "-o", work / "Check")
        run(work / "Check")
    elif args.test or args.eset_fixture:
        swift(common + eset + src("Client", "Installer", "Preferences", "HistoryStore", "Controller", "Service", "ProcessKey", "CPUBrake", "ApplicationControl", "ProcessorSampler") + [fingerprint] + sorted((root / "Tests").glob("*.swift")),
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
        swift(common + src("Controller", "Service", "Helper"), helper)
        sign(helper, "--identifier", "ru.local.thermo.control")
        write_hashes(fingerprint, hashlib.sha256(helper.read_bytes()).hexdigest(),
                     code_hash(helper, "arm64"), code_hash(helper, "x86_64"))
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
