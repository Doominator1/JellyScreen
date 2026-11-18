#!/usr/bin/env bash
# Builds build/JellyScreen.app — a self-contained universal (arm64 + x86_64) app with its
# sensor helper, shaders and icon inside.
#
#   ./build.sh            build
#   ./build.sh --open     build, then launch it
#
# Signing: with a stable local identity ("JellyScreen Local Signing", created in your login
# keychain on first build) so macOS keeps Screen Recording / Input Monitoring permissions across
# rebuilds — an ad-hoc signature changes every build and macOS forgets the permissions.
# Set SIGN_IDENTITY to use your own certificate instead, or SIGN_IDENTITY=- for ad-hoc.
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

LOCAL_IDENTITY="JellyScreen Local Signing"
ensure_local_identity() {
    security find-certificate -c "$LOCAL_IDENTITY" >/dev/null 2>&1 && return 0
    step "Creating the local signing identity (one time)"
    local tmp; tmp="$(mktemp -d)"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=$LOCAL_IDENTITY" \
        -keyout "$tmp/key.pem" -out "$tmp/cert.pem" \
        -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" >/dev/null 2>&1
    # -legacy / PBE-SHA1-3DES: the keychain can't read OpenSSL 3+'s default PKCS#12 encryption
    openssl pkcs12 -export -legacy -inkey "$tmp/key.pem" -in "$tmp/cert.pem" -name "$LOCAL_IDENTITY" \
        -out "$tmp/id.p12" -passout pass:jellyscreen 2>/dev/null \
      || openssl pkcs12 -export -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1 -inkey "$tmp/key.pem" \
        -in "$tmp/cert.pem" -name "$LOCAL_IDENTITY" -out "$tmp/id.p12" -passout pass:jellyscreen
    security import "$tmp/id.p12" -P jellyscreen -T /usr/bin/codesign >/dev/null
    rm -rf "$tmp"
}

IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    if ensure_local_identity; then IDENTITY="$LOCAL_IDENTITY"; else IDENTITY="-"; fi
fi
step "Signing ($([[ "$IDENTITY" == "-" ]] && echo ad-hoc || echo "$IDENTITY"))"
sign() { codesign --force --sign "$IDENTITY" "$1" 2>/dev/null || { echo "  (falling back to ad-hoc)"; codesign --force --sign - "$1"; }; }
sign "$APP/Contents/MacOS/${APP_NAME}SensorHelper"
sign "$APP"

step "Done: $APP ($(lipo -archs "$APP/Contents/MacOS/$APP_NAME"))"
if [[ "${1:-}" == "--open" ]]; then open "$APP"; fi
