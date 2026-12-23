#!/usr/bin/env bash
set -euo pipefail

FLUTTER_VERSION="3.44.8"
FLUTTER_ARCHIVE="/tmp/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz"
FLUTTER_URL="https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_${FLUTTER_VERSION}-stable.tar.xz"

echo "Installing Flutter ${FLUTTER_VERSION}..."
curl -fL "$FLUTTER_URL" -o "$FLUTTER_ARCHIVE"
tar -xJf "$FLUTTER_ARCHIVE" -C /tmp

export PATH="/tmp/flutter/bin:$PATH"
export CI=true

git config --global --add safe.directory /tmp/flutter

flutter --version
flutter config --no-analytics
flutter pub get

echo "Building EcoTrack for web..."
# vercel.json enforces a CSP that blocks www.gstatic.com, so CanvasKit must be
# served from our own origin. Without this flag the page stays blank.
flutter build web --release --no-web-resources-cdn

test -f build/web/index.html
echo "EcoTrack web build completed successfully."