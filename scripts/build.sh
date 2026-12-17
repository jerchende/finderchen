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
if [ -n "${CODE_SIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp=none --sign "$CODE_SIGN_IDENTITY" build/finderchen.app
    codesign --verify --strict build/finderchen.app
else
    echo "Hinweis: Ohne CODE_SIGN_IDENTITY wird ad hoc signiert. Der Vollzugriff auf die Festplatte muss dann nach jedem Build neu erteilt werden."
fi
echo "Built: $(pwd)/build/finderchen.app"
