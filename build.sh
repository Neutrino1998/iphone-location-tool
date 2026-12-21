#!/bin/zsh
set -euo pipefail
PROJECT_DIR=${0:A:h}
cd "$PROJECT_DIR"
APP_DIR="$PROJECT_DIR/build/定点.app"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$PROJECT_DIR/.cache/swift"
if [[ ! -x "$PROJECT_DIR/.venv/bin/python" ]]; then
    print -u2 '请先运行：uv venv --python 3.12 .venv && uv pip install --python .venv/bin/python -r requirements.txt'
    exit 1
fi
if ! "$PROJECT_DIR/.venv/bin/python" -c 'import geographiclib.geodesic, pymobiledevice3'; then
    print -u2 '请先运行：uv pip install --python .venv/bin/python -r requirements.txt'
    exit 1
fi
xcrun swiftc -swift-version 5 -parse-as-library -O -target arm64-apple-macos14.0 \
    -module-cache-path "$PROJECT_DIR/.cache/swift" \
    -framework SwiftUI -framework AppKit -framework CoreLocation -framework WebKit \
    Sources/*.swift -o "$APP_DIR/Contents/MacOS/LocationTool"
cp backend.py "$APP_DIR/Contents/Resources/backend.py"
cp Assets/AppIcon.icns "$APP_DIR/Contents/Resources/AppIcon.icns"
cp Assets/AppIcon.png "$APP_DIR/Contents/Resources/AppIcon.png"
cp -R Resources/Map "$APP_DIR/Contents/Resources/"
"$PROJECT_DIR/.venv/bin/python" - "$PROJECT_DIR" "$APP_DIR" <<'PY'
import json, plistlib, sys
from pathlib import Path
project, app = map(Path, sys.argv[1:])
(app/'Contents/Resources/runtime.json').write_text(json.dumps({
    'python': str(project/'.venv/bin/python'), 'project': str(project)
}))
with (app/'Contents/Info.plist').open('wb') as f:
    plistlib.dump({
        'CFBundleExecutable': 'LocationTool', 'CFBundleIdentifier': 'local.neutrino.iphone-location',
        'CFBundleName': '定点', 'CFBundleDisplayName': '定点', 'CFBundlePackageType': 'APPL',
        'CFBundleShortVersionString': '0.2.0', 'CFBundleVersion': '2',
        'CFBundleIconFile': 'AppIcon.icns',
        'LSMinimumSystemVersion': '14.0', 'NSHighResolutionCapable': True,
        'NSPrincipalClass': 'NSApplication',
    }, f)
PY
codesign --force --sign - "$APP_DIR"
print "构建完成：$APP_DIR"
