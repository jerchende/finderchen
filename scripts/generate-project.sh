#!/usr/bin/env bash
# Generates finderchen.xcodeproj from project.yml (the project file itself is not committed).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate --spec project.yml
