#!/usr/bin/env bash
# Builds build/JellyScreen.app — a self-contained universal (arm64 + x86_64) app with its
# sensor helper, shaders and icon inside.
#
#   ./build.sh            build
#   ./build.sh --open     build, then launch it
#
# Signing: ad-hoc by default. Set SIGN_IDENTITY to a certificate name to sign with it instead
# (a stable identity keeps macOS privacy permissions across rebuilds).
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="JellyScreen"
MIN_MACOS="14.0"
ARCHS=(arm64 x86_64)
BUILD="build"
APP="$BUILD/$APP_NAME.app"
OBJ="$BUILD/obj"
SDK="$(xcrun --sdk macosx --show-sdk-path)"
FRAMEWORKS=(-framework Cocoa -framework Metal -framework MetalKit -framework IOKit
            -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo -framework QuartzCore)

APP_SOURCES=()
while IFS= read -r f; do APP_SOURCES+=("$f"); done < <(find Sources/App Sources/Engine Sources/Input Sources/Sensors \
    Sources/Feedback Sources/UI Sources/Shared -name '*.swift' | sort)
HELPER_SOURCES=(Sources/Helper/main.swift Sources/Shared/IMUWire.swift)

step() { printf '\033[1m▸ %s\033[0m\n' "$*"; }

compile() {   # compile <output-name> <arch> <sources...>
    local out="$1" arch="$2"; shift 2
    swiftc -O -swift-version 5 -sdk "$SDK" -target "$arch-apple-macos$MIN_MACOS" \
        -module-name "$out" "$@" "${FRAMEWORKS[@]}" -o "$OBJ/$out-$arch"
}

universal() { # universal <name> → lipo the per-arch binaries into the bundle
    local name="$1" inputs=()
    for a in "${ARCHS[@]}"; do inputs+=("$OBJ/$name-$a"); done
    lipo -create "${inputs[@]}" -output "$APP/Contents/MacOS/$name"
}

mkdir -p "$OBJ"

for arch in "${ARCHS[@]}"; do
    step "Compiling $APP_NAME ($arch)"
    compile "$APP_NAME" "$arch" "${APP_SOURCES[@]}"
    step "Compiling sensor helper ($arch)"
    compile "${APP_NAME}SensorHelper" "$arch" "${HELPER_SOURCES[@]}"
done

# App icon — regenerated only when its drawing code changes
ICNS="$BUILD/AppIcon.icns"
if [[ ! -f "$ICNS" || Tools/MakeIcon/main.swift -nt "$ICNS" || Sources/Shared/JellyShape.swift -nt "$ICNS" ]]; then
    step "Drawing the app icon"
    swiftc -O -sdk "$SDK" Tools/MakeIcon/main.swift Sources/Shared/JellyShape.swift -o "$OBJ/MakeIcon"
    "$OBJ/MakeIcon" "$OBJ/icon-1024.png"
    ICONSET="$OBJ/AppIcon.iconset"
    rm -rf "$ICONSET"; mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$OBJ/icon-1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s * 2)) $((s * 2)) "$OBJ/icon-1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$ICNS"
fi

step "Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
universal "$APP_NAME"
universal "${APP_NAME}SensorHelper"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/Shaders.metal "$APP/Contents/Resources/"
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"

step "Signing (${SIGN_IDENTITY:-ad-hoc})"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP/Contents/MacOS/${APP_NAME}SensorHelper"
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"

step "Done: $APP ($(lipo -archs "$APP/Contents/MacOS/$APP_NAME"))"
if [[ "${1:-}" == "--open" ]]; then open "$APP"; fi
