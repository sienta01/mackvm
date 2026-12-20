#!/bin/bash
# Builds MacKVM.exe for Windows (works on macOS, Linux and Windows with the .NET 10 SDK).
#
#   ./build.sh            -> dist/MacKVM-x64.exe and dist/MacKVM-arm64.exe
#   ./build.sh x64        -> only the Intel/AMD build
#
# The executables are self-contained (no .NET install needed on the laptop) single files.
set -euo pipefail
cd "$(dirname "$0")"
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
DOTNET="${DOTNET:-$(command -v dotnet || echo "$HOME/.dotnet/dotnet")}"

ARCHS=("${@:-x64 arm64}")
[ $# -eq 0 ] && ARCHS=(x64 arm64)

echo "==> Testing the shared core"
"$DOTNET" test tests/MacKVM.Core.Tests -v q --nologo

mkdir -p dist
for arch in "${ARCHS[@]}"; do
    echo "==> Publishing win-$arch"
    "$DOTNET" publish src/MacKVM.Windows -c Release -r "win-$arch" --self-contained true -v q --nologo \
        -p:PublishSingleFile=true -p:EnableCompressionInSingleFile=true \
        -p:IncludeNativeLibrariesForSelfExtract=true -p:DebugType=none \
        -o "obj/publish/win-$arch"
    cp "obj/publish/win-$arch/MacKVM.exe" "dist/MacKVM-$arch.exe"
    ls -lh "dist/MacKVM-$arch.exe" | awk '{print "    " $9 "  " $5}'
done
