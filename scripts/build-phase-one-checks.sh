#!/bin/zsh
# Build a disposable local workspace. The app seeds a fresh temporary folder per launch.
set -euo pipefail
cd "${0:A:h}/.."
export SIGN_IDENTITY=- WUMI_ACCEPTANCE=1
export WUMI_BUILD_SCRATCH="$PWD/build/stage1/SwiftPM"
export DIRDESK_APP_PATH="build/stage1/Wumi Stage One Final.app"
scripts/build-app.sh "${1:-release}"
python3 - "$DIRDESK_APP_PATH/Contents/Info.plist" <<'PY'
import plistlib
import subprocess
import sys
from pathlib import Path

path = Path(sys.argv[1])
binary = path.parent / "MacOS" / "DirDesk"
if b"PhaseOneFixture" not in subprocess.check_output(["xcrun", "nm", str(binary)]):
    raise SystemExit("Missing PhaseOneFixture. Refusing to package a non-isolated binary.")
info = plistlib.loads(path.read_bytes())
for key in ("CFBundleDocumentTypes", "CFBundleURLTypes", "NSServices",
            "UTExportedTypeDeclarations", "UTImportedTypeDeclarations"):
    info.pop(key, None)
info.update(CFBundleIdentifier="com.kbwumin13.dirdesk.stage1check",
            CFBundleName="Wumi Stage One", CFBundleDisplayName="Wumi Stage One")
path.write_bytes(plistlib.dumps(info))
PY
codesign --force --sign - --timestamp=none "$DIRDESK_APP_PATH"
codesign --verify --strict --deep "$DIRDESK_APP_PATH"
