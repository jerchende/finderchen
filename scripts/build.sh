#!/usr/bin/env bash
# Builds a Release finderchen.app into build/ without the Xcode GUI.
# Signs with $CODE_SIGN_IDENTITY if set (e.g. "Apple Development"), otherwise ad hoc.
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/generate-project.sh

if [ -n "${CODE_SIGN_IDENTITY:-}" ]; then
    signing=(CODE_SIGN_IDENTITY="$CODE_SIGN_IDENTITY")
else
    signing=(CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES)
    echo "Hinweis: Ohne CODE_SIGN_IDENTITY wird ad hoc signiert. Der Vollzugriff auf die Festplatte muss dann nach jedem Build neu erteilt werden."
fi

xcodebuild \
    -project finderchen.xcodeproj \
    -scheme finderchen \
    -configuration Release \
    -derivedDataPath build/DerivedData \
    "${signing[@]}" \
    build

rm -rf build/finderchen.app
cp -R build/DerivedData/Build/Products/Release/finderchen.app build/
echo "Built: $(pwd)/build/finderchen.app"
