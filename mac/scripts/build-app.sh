#!/bin/bash
# Builds MacKVM.app into mac/build/.
#
#   scripts/build-app.sh             # native architecture, ad-hoc signed
#   scripts/build-app.sh --universal # Apple silicon + Intel
#   scripts/build-app.sh --install   # also copy to /Applications
#
# macOS ties Screen Recording and Accessibility permissions to the code signature.
# An ad-hoc signature changes on every build, so you must re-allow MacKVM after each
# rebuild. To avoid that, create a self-signed "Code Signing" certificate in Keychain
# Access (Certificate Assistant -> Create a Certificate...) and build with:
#   MACKVM_SIGN_IDENTITY="MacKVM Local" scripts/build-app.sh
set -euo pipefail

cd "$(dirname "$0")/.."
MAC_DIR="$(pwd)"
REPO_DIR="$(cd .. && pwd)"

ARCH_ARGS=()
INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --universal) ARCH_ARGS=(--arch arm64 --arch x86_64) ;;
        --install) INSTALL=1 ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

echo "==> Building (release)"
swift build -c release ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_ARGS[@]+"${ARCH_ARGS[@]}"} --show-bin-path)"

# Without this section (see Package.swift) macOS refuses input from the laptop at the login window.
for arch in $(lipo -archs "$BIN_DIR/MacKVM"); do
    if ! otool -arch "$arch" -l "$BIN_DIR/MacKVM" | grep -c 'sectname __cgpreloginapp' >/dev/null; then
        echo "The $arch build has no __CGPreLoginApp section; typing at the login window would not work." >&2
        exit 1
    fi
done

APP="$MAC_DIR/build/MacKVM.app"
echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/web" "$APP/Contents/Resources/windows"
cp "$BIN_DIR/MacKVM" "$APP/Contents/MacOS/MacKVM"
cp "$MAC_DIR/Resources/Info.plist" "$APP/Contents/Info.plist"
# The logo as the app icon (regenerate with: swift mac/scripts/make-icon.swift).
cp "$MAC_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$REPO_DIR"/client/*.html "$REPO_DIR"/client/*.js "$REPO_DIR"/client/*.css "$REPO_DIR"/client/*.svg "$APP/Contents/Resources/web/"
cp "$REPO_DIR"/windows/MacKVM.ps1 "$REPO_DIR"/windows/Install-MacKVM.ps1 "$APP/Contents/Resources/windows/"
# The native Windows app, if windows-app/build.sh has been run: the Mac offers it for download.
if ls "$REPO_DIR"/windows-app/dist/MacKVM-*.exe >/dev/null 2>&1; then
    mkdir -p "$APP/Contents/Resources/windows-app"
    cp "$REPO_DIR"/windows-app/dist/MacKVM-*.exe "$APP/Contents/Resources/windows-app/"
    echo "    including the Windows app: $(cd "$REPO_DIR/windows-app/dist" && ls MacKVM-*.exe | tr '\n' ' ')"
fi

IDENTITY="${MACKVM_SIGN_IDENTITY:--}"
echo "==> Signing with identity: $IDENTITY"
codesign --force --sign "$IDENTITY" --identifier dev.mackvm.MacKVM "$APP"
codesign --verify --strict "$APP"

if [ "$INSTALL" = 1 ]; then
    echo "==> Installing to /Applications"
    pkill -x MacKVM 2>/dev/null || true
    rm -rf /Applications/MacKVM.app
    cp -R "$APP" /Applications/
    APP=/Applications/MacKVM.app
    if [ -f /Library/LaunchAgents/dev.mackvm.loginwindow.plist ]; then
        echo "    The login window still runs the old version. Update it with:"
        echo "    sudo \"$MAC_DIR/scripts/account-switching.sh\" install"
    fi
fi

echo
echo "Done: $APP"
echo "Start it with:  open \"$APP\""
