"""Run isolated native AppKit checks via the signed Cua Driver."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import time


def launch(app, output, fixture):
    scratch = output / "scratch"
    scratch.mkdir()
    arguments = [
        "-DirDeskApplicationSupport", str(scratch),
        "-DirDeskSnapshotHidden", "YES",
        "-WumiActivityEnabled", "NO",
        "-WumiTrialShowActivity", "NO",
        "-WumiFolderShortcut", "NO",
        "-WumiTrialHotZone", "NO",
        "-DirDeskSnapshotAction", "performance" if fixture else "projectAcceptance",
        "-DirDeskSnapshotDir", str(output),
    ]
    if fixture:
        arguments += ["-DirDeskPerformanceFixture", str(fixture)]
    request = dict(name=str(app), creates_new_application_instance=True,
                   additional_arguments=arguments, session="wumi-acceptance")
    response = json.loads(subprocess.check_output(
        ["cua-driver", "call", "launch_app", json.dumps(request)], timeout=30))
    if not response.get("pid"):
        raise RuntimeError("Isolated app was not launched")
    print("PID", response["pid"], output, flush=True)


def run(app, folder, fixture):
    output = Path(tempfile.mkdtemp(prefix="projects-", dir=folder)).resolve()
    report = output / ("performance-done" if fixture else "checks.txt")
    start = time.monotonic()
    launch(app, output, fixture)
    while time.monotonic() - start < 100:
        if report.is_file() and report.stat().st_size:
            break
        time.sleep(0.4)
    else:
        raise TimeoutError(str(report))
    text = report.read_text().strip()
    print(text, flush=True)
    if fixture:
        result = json.loads((output / "performance.json").read_text())
        if text != "PASS" or not result["passed"] or result["failures"]:
            raise RuntimeError("Native performance check failed")
    elif "FAIL" in text or not text.startswith("PASS ") or "AX trusted=" not in text:
        raise RuntimeError("Incomplete or failed project acceptance")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--output", type=Path, default=Path("build/finish"))
    parser.add_argument("--fixture", type=Path, help="Run native performance phases with this fixture")
    parser.add_argument("--repeat", type=int, default=1)
    options = parser.parse_args()
    app = options.app.resolve(strict=True)
    bundle = subprocess.check_output(
        ["plutil", "-extract", "CFBundleIdentifier", "raw", str(app / "Contents/Info.plist")],
        text=True).strip()
    if bundle != "com.kbwumin13.dirdesk.r2trial" or options.repeat < 1:
        parser.error("Use only the isolated Wumi trial and a positive run count")
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    folder = options.output.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    fixture = options.fixture.resolve(strict=True) if options.fixture else None
    if fixture and not (fixture / "manifest.json").is_file():
        parser.error("Missing fixture manifest")
    for _ in range(options.repeat):
        run(app, folder, fixture)


if __name__ == "__main__":
    main()
