#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build_configuration="${ICLOUDY_BUILD_CONFIGURATION:-release}"
case "$build_configuration" in
    debug|release) ;;
    *) echo "Configuración no válida: $build_configuration (usa debug o release)." >&2; exit 2 ;;
esac
oauth_config="${ICLOUDY_OAUTH_CONFIG:-$PWD/Configuration/OAuth.local.plist}"
if [[ ! -f "$oauth_config" ]]; then
    oauth_config="$PWD/Configuration/OAuth.example.plist"
fi
swift scripts/configure-oauth.swift --validate "$oauth_config" "${1:-}"

# The login keychain ties each item to the build that created it: to its Team ID when the signature has one, and to its
# code-directory hash otherwise, which changes with every build. An Apple-issued identity (a free Apple Development
# certificate is enough) therefore never asks again; any other identity asks once per new build. docs/OAUTH.md has both.
identity="${ICLOUDY_SIGNING_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    # First choice: an identity Apple itself validates.
    identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application|Apple Development|Mac Developer/ { print $2; exit }')"
fi
if [[ -z "$identity" ]]; then
    # Second choice: the local development certificate. `codesign` accepts it even though the system does not trust
    # a self-signed root, which is why this lookup drops the -v flag that filters out untrusted identities.
    identity="$(security find-identity -p codesigning 2>/dev/null \
        | awk -F'"' '/iCloudy Development/ { print $2; exit }')"
fi
if [[ -z "$identity" ]]; then
    identity="-"
    echo "Aviso: no hay identidad de firma; se usa firma ad hoc. Tras cada compilación macOS pedirá una vez acceso al Llavero." >&2
    echo "       Define ICLOUDY_SIGNING_IDENTITY o crea un certificado local de firma de código (docs/OAUTH.md, sección Firma local)." >&2
fi

# `-emit-const-values` makes the compiler write the constant values the App Intents processor reads below. Without
# that pass the bundle has no Metadata.appintents, and the Shortcuts app does not list the intents at all.
# A release bundle runs on both Apple silicon and Intel Macs: macOS 14 still supports Intel, and somebody who pays for
# the app on one must not find it will not open. A debug bundle is built for this Mac only, which is much faster.
# ICLOUDY_UNIVERSAL=0 or =1 overrides either default.
universal="${ICLOUDY_UNIVERSAL:-$([[ "$build_configuration" == "release" ]] && echo 1 || echo 0)}"
arch_flags=()
if [[ "$universal" == "1" ]]; then arch_flags=(--arch arm64 --arch x86_64); fi
swift build -c "$build_configuration" ${arch_flags[@]+"${arch_flags[@]}"} -Xswiftc -emit-const-values
binary_dir="$(swift build -c "$build_configuration" ${arch_flags[@]+"${arch_flags[@]}"} --show-bin-path)"
app_dir="$PWD/dist/iCloudy.app"
if [[ "$build_configuration" == "debug" ]]; then
    app_dir="$PWD/dist/debug/iCloudy.app"
fi
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources"
# The binary is the small `iCloudyMain` launcher; the app itself is the `iCloudy` library linked into it.
cp "$binary_dir/iCloudyMain" "$app_dir/Contents/MacOS/iCloudy"
cp Resources/Info.plist "$app_dir/Contents/Info.plist"
# Version: the VERSION file is the only place it is written by hand; the build number counts commits, so it grows with
# every release and two builds of one commit agree. scripts/release.py check keeps the README and CHANGELOG in step.
short_version="$(scripts/version.sh)"; build_number="$(scripts/version.sh --build)"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${short_version}" \
    -c "Set :CFBundleVersion ${build_number}" "$app_dir/Contents/Info.plist"
if [[ -n "${ICLOUDY_BUNDLE_ID:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${ICLOUDY_BUNDLE_ID}" "$app_dir/Contents/Info.plist"
fi
if [[ ! -f Resources/AppIcon.icns ]]; then
    swift scripts/make-icon.swift Resources
fi
cp Resources/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"
# The AppleScript dictionary named by OSAScriptingDefinition.
cp Resources/iCloudy.sdef "$app_dir/Contents/Resources/iCloudy.sdef"
cp "$oauth_config" "$app_dir/Contents/Resources/OAuth.plist"
# Localizations live in Bundle.main so both SwiftUI's LocalizedStringKey and String(localized:) find them.
for lproj in Resources/*.lproj; do [[ -d "$lproj" ]] && cp -R "$lproj" "$app_dir/Contents/Resources/"; done
# App Intents metadata. Shortcuts and Automator only list an app's intents when the bundle carries
# Contents/Resources/Metadata.appintents. Xcode generates it as a build phase; `swift build` does not, so the same
# processor is run here over the constant values the compiler just extracted.
metadata_ok=false
processor="$(xcrun --find appintentsmetadataprocessor 2>/dev/null || true)"
if [[ -n "$processor" ]]; then
    const_list="$(mktemp)"; source_list="$(mktemp)"
    find "$binary_dir/iCloudy.build" "$PWD" -maxdepth 1 -name '*.swiftconstvalues' 2>/dev/null > "$const_list" || true
    find "$binary_dir/iCloudy.build" -name '*.swiftconstvalues' 2>/dev/null >> "$const_list" || true
    # Xcode's SwiftPM build system puts target intermediates beside Products, not inside the binary directory.
    # Select this configuration and the executable target only; test targets carry duplicate intent declarations.
    if [[ "$build_configuration" == "release" ]]; then configuration_title="Release"; else configuration_title="Debug"; fi
    # The intents live in the `iCloudy` library target, which the Xcode build system files under `-t.build`;
    # `-p.build` is where they were when that target was the executable product.
    for suffix in iCloudy-t.build iCloudy-p.build; do
        xcode_intermediates="$PWD/.build/out/Intermediates.noindex/iCloudy.build/$configuration_title/$suffix"
        if [[ -d "$xcode_intermediates" ]]; then
            find "$xcode_intermediates" -name '*.swiftconstvalues' >> "$const_list"
        fi
    done
    sort -u -o "$const_list" "$const_list"
    find "$PWD/Sources/iCloudy" -name '*.swift' > "$source_list"
    if [[ -s "$const_list" ]]; then
        toolchain="$(dirname "$(dirname "$(dirname "$(xcrun --find swift)")")")"
        xcode_build="$(xcodebuild -version 2>/dev/null | awk '/Build version/ { print $3 }')"
        if "$processor" --output "$app_dir/Contents/Resources" --toolchain-dir "$toolchain" --module-name iCloudy \
            --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "${xcode_build:-0}" --platform-family macOS \
            --deployment-target 14.0 --target-triple "$(uname -m)-apple-macos14.0" \
            --source-file-list "$source_list" --swift-const-vals-list "$const_list" --force --quiet-warnings \
            && [[ -d "$app_dir/Contents/Resources/Metadata.appintents" ]]; then
            metadata_ok=true
        fi
    fi
    rm -f "$const_list" "$source_list"
    # Constant values the compiler may have dropped beside the package instead of inside .build.
    find "$PWD" -maxdepth 1 -name '*.swiftconstvalues' -delete 2>/dev/null || true
fi
if [[ "$metadata_ok" != true ]]; then
    echo "Aviso: no se generó Metadata.appintents; las acciones de iCloudy no aparecerán en Atajos ni en Automator." >&2
fi
# The Finder extension. It shares accounts with the app through an App Group and credentials through a keychain
# access group, and both need a Team ID, so it is built and embedded only when ICLOUDY_APP_GROUP names the group
# (for example group.com.example.icloudy). Without it the app is exactly what it was.
app_entitlements_source="Resources/iCloudy.entitlements"
# A bundle left by an earlier run must not keep an extension this run did not build.
rm -rf "$app_dir/Contents/PlugIns"
if [[ -n "${ICLOUDY_APP_GROUP:-}" ]]; then
    app_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app_dir/Contents/Info.plist")"
    appex_dir="$app_dir/Contents/PlugIns/iCloudyFileProvider.appex"
    mkdir -p "$appex_dir/Contents/MacOS"
    cp "$binary_dir/iCloudyFileProvider" "$appex_dir/Contents/MacOS/iCloudyFileProvider"
    cp Resources/FileProvider-Info.plist "$appex_dir/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier ${app_id}.FileProvider" "$appex_dir/Contents/Info.plist"
    # An extension has to carry the version of the app that embeds it.
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${short_version}" \
        -c "Set :CFBundleVersion ${build_number}" "$appex_dir/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :iCloudyAppGroup string ${ICLOUDY_APP_GROUP}" "$appex_dir/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :iCloudyAppGroup string ${ICLOUDY_APP_GROUP}" "$app_dir/Contents/Info.plist"
    appex_entitlements="$(mktemp)"
    cp Resources/iCloudyFileProvider.entitlements "$appex_entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" -c "Add :com.apple.security.application-groups:0 string ${ICLOUDY_APP_GROUP}" "$appex_entitlements"
    /usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" -c "Add :keychain-access-groups:0 string ${ICLOUDY_APP_GROUP}" "$appex_entitlements"
    codesign --force --options runtime --timestamp=none --entitlements "$appex_entitlements" --sign "$identity" "$appex_dir"
    rm -f "$appex_entitlements"
    app_entitlements_source="$(mktemp)"
    cp Resources/iCloudy.entitlements "$app_entitlements_source"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.application-groups array" -c "Add :com.apple.security.application-groups:0 string ${ICLOUDY_APP_GROUP}" "$app_entitlements_source"
    /usr/libexec/PlistBuddy -c "Add :keychain-access-groups array" -c "Add :keychain-access-groups:0 string ${ICLOUDY_APP_GROUP}" "$app_entitlements_source"
fi
# The command-line companion, signed on its own before the app seals its bundle. It is not sandboxed: it only opens
# icloudy:// links and listens on 127.0.0.1 for the app's answer. Install it with
#   ln -s /Applications/iCloudy.app/Contents/Helpers/icloudy /usr/local/bin/icloudy
mkdir -p "$app_dir/Contents/Helpers"
cp "$binary_dir/iCloudyCLI" "$app_dir/Contents/Helpers/icloudy"
helper_id="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$app_dir/Contents/Info.plist").cli"
codesign --force --options runtime --timestamp=none --identifier "$helper_id" --sign "$identity" "$app_dir/Contents/Helpers/icloudy"
# Self-signed certificates cannot be timestamped by Apple; Developer ID builds get a timestamp automatically.
entitlements="$app_entitlements_source"
if [[ "$build_configuration" == "debug" ]]; then
    # Debugger attachment is allowed only in the local debug bundle, never in the release entitlement file.
    entitlements="$(mktemp)"
    cp "$app_entitlements_source" "$entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.get-task-allow bool true" "$entitlements"
    trap 'rm -f "$entitlements"' EXIT
fi
codesign --force --options runtime --timestamp=none --entitlements "$entitlements" --sign "$identity" "$app_dir"
echo "Aplicación creada: $app_dir (versión ${short_version} (${build_number}), firma: ${identity})"
