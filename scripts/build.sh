#!/usr/bin/env bash
# Builds a Release finderchen.app into build/ without the Xcode GUI.
# Signs with $CODE_SIGN_IDENTITY if set (e.g. "Apple Development"), otherwise ad hoc.
# Xcode builds ad hoc and codesign re-signs: signing in Xcode would need a team id in the repo.
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/generate-project.sh

xcodebuild \
    -project finderchen.xcodeproj \
    -scheme finderchen \
    -configuration Release \
    -derivedDataPath build/DerivedData \
    CODE_SIGN_IDENTITY=- \
    FINDERCHEN_BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    build

rm -rf build/finderchen.app
cp -R build/DerivedData/Build/Products/Release/finderchen.app build/
# Signed here in both cases, always with the entitlements: under the Hardened Runtime finderchen may not send Apple
# Events (to the Finder, for the Trash without rights) without them.
if [ -z "${CODE_SIGN_IDENTITY:-}" ]; then
    echo "Hinweis: Ohne CODE_SIGN_IDENTITY wird ad hoc signiert. Der Vollzugriff auf die Festplatte und die Erlaubnis, den Finder zu steuern, müssen dann nach jedem Build neu erteilt werden."
fi
codesign --force --options runtime --timestamp=none --entitlements App/finderchen.entitlements \
    --sign "${CODE_SIGN_IDENTITY:--}" build/finderchen.app
codesign --verify --strict build/finderchen.app
echo "Built: $(pwd)/build/finderchen.app"
