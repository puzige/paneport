#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="${1:-.build/Paneport.app}"
info="$app/Contents/Info.plist"
bin="$app/Contents/MacOS/Paneport"
codesign --verify --deep --strict "$app"
[[ "$(plutil -extract CFBundleIdentifier raw "$info")" == io.paneport.preview ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$info")" == 0.4.0 ]]
[[ "$(plutil -extract NSBonjourServices.0 raw "$info")" == _paneport-dev._tcp ]]
[[ "$(lipo -archs "$bin")" == arm64 ]]
loads=$(otool -L "$bin")
if [[ "$loads" == *'@rpath/libswiftCompatibilitySpan.dylib '* ]]; then
    lib="$app/Contents/Frameworks/libswiftCompatibilitySpan.dylib"
    [[ -f "$lib" && ! -L "$lib" ]] || { echo "Missing Swift Span compatibility library" >&2; exit 1; }
    codesign --verify --strict "$lib"
    lipo "$lib" -verify_arch arm64
    commands=$(otool -l "$bin")
    [[ "$commands" == *'path @executable_path/../Frameworks (offset '* ]]
fi
symbols=$(nm -u "$bin")
if grep -Eq '_(SecItem(Add|CopyMatching|Delete|Update)|SecKeychain|Sec(Request|Add)SharedWebCredential)|ASAuthorizationPasswordProvider|ASPasswordCredential' <<<"$symbols"; then
    echo "Unexpected credential-store reference in preview" >&2
    exit 1
fi
if [[ -n "$(find "$app" \( -iname '*.pem' -o -iname '*.p12' -o -iname '*.key' -o -name '.env*' -o -name 'device-identity' -o -name 'login-*' \) -print -quit)" ]]; then
    echo "Unexpected private material in preview" >&2
    exit 1
fi
echo "Preview 0.4.0 signature, isolated ID, Bonjour type, CPU and credential API import checks passed"
