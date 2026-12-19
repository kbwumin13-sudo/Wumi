#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."
export SIGN_IDENTITY=-
export WUMI_ACCEPTANCE=1
export DIRDESK_APP_PATH="build/Wumi-R2-Trial.app"
if [[ "${2:-}" == "--staged" ]]; then
  export DIRDESK_APP_PATH="build/Wumi-R2-Staged.app"
fi
scripts/build-app.sh "${1:-release}"
python3 - "$DIRDESK_APP_PATH/Contents/Info.plist" <<'PY'
import plistlib,sys
p=sys.argv[1]
with open(p,'rb') as f: data=plistlib.load(f)
for key in ['CFBundleDocumentTypes','CFBundleURLTypes','NSServices','UTExportedTypeDeclarations','UTImportedTypeDeclarations']:
    data.pop(key,None)
data.update(CFBundleName='Wumi R2 Trial',CFBundleDisplayName='Wumi R2 Trial',CFBundleIdentifier='com.kbwumin13.dirdesk.r2trial')
with open(p,'wb') as f: plistlib.dump(data,f)
PY
codesign --force --sign - --timestamp=none "$DIRDESK_APP_PATH"
codesign --verify --strict --deep "$DIRDESK_APP_PATH"
