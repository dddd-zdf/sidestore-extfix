#!/usr/bin/env bash

set -euo pipefail

if (( $# != 1 )); then
    echo "Usage: $0 SideStore.ipa" >&2
    exit 2
fi

die() {
    echo "package-livecontainer: $*" >&2
    exit 1
}

input_ipa=$1
[[ -f "$input_ipa" ]] || die "SideStore IPA not found: $input_ipa"
output_ipa="$PWD/LiveContainer+SideStore.ipa"
work=$(mktemp -d "${TMPDIR:-/tmp}/package-livecontainer.XXXXXX")
trap 'rm -rf -- "$work"' EXIT

curl --fail --location --retry 3 --silent --show-error \
    "https://github.com/LiveContainer/LiveContainer/releases/download/nightly/LiveContainer+SideStore.ipa" \
    --output "$work/template.ipa"
if [[ "$(uname -m)" == "arm64" ]]; then
    curl --fail --location --retry 3 --silent --show-error \
        "https://github.com/LiveContainer/dylibify/releases/download/1.0/dylibify" \
        --output "$work/dylibify"
    chmod +x "$work/dylibify"
else
    curl --fail --location --retry 3 --silent --show-error \
        "https://raw.githubusercontent.com/LiveContainer/dylibify/master/main.m" \
        --output "$work/dylibify.m"
    clang "$work/dylibify.m" -framework Foundation -fobjc-arc -o "$work/dylibify"
fi

unzip -q "$work/template.ipa" -d "$work/template"
unzip -q "$input_ipa" -d "$work/built"

livecontainer="$work/template/Payload/LiveContainer.app"
sidestore="$work/built/Payload/SideStore.app"
frameworks="$livecontainer/Frameworks"
guest="$frameworks/SideStoreApp.framework"
widget="$livecontainer/PlugIns/LiveWidgetExtension.appex"
built_widget="$sidestore/PlugIns/AltWidgetExtension.appex"

[[ -f "$guest/LCAppInfo.plist" ]] || die "Missing template SideStoreApp.framework/LCAppInfo.plist"
[[ -f "$widget/Info.plist" ]] || die "Missing template LiveWidgetExtension.appex/Info.plist"
[[ -f "$sidestore/SideStore" ]] || die "Missing built SideStore executable"
[[ -f "$built_widget/Info.plist" ]] || die "Missing built AltWidgetExtension.appex/Info.plist"
[[ -f "$sidestore/Metadata.appintents/extract.actionsdata" ]] || die "Missing built App Intents metadata"

if [[ -d "$frameworks/SideStore.framework" && ! -d "$frameworks/SideStoreSupport.framework" ]]; then
    intent_module=9SideStore
elif [[ -d "$frameworks/SideStoreSupport.framework" && ! -d "$frameworks/SideStore.framework" ]]; then
    intent_module=16SideStoreSupport
else
    die "Expected exactly one of SideStore.framework or SideStoreSupport.framework in the template"
fi

widget_id=$(plutil -extract CFBundleIdentifier raw -o - "$widget/Info.plist")
widget_executable=$(plutil -extract CFBundleExecutable raw -o - "$widget/Info.plist")
built_widget_executable=$(plutil -extract CFBundleExecutable raw -o - "$built_widget/Info.plist")
ldid -e "$widget/$widget_executable" > "$work/widget.entitlements"
[[ -s "$work/widget.entitlements" ]] || die "Template widget has no extractable entitlements"
copy_widget_frameworks=false
if [[ -d "$widget/Frameworks" ]]; then
    copy_widget_frameworks=true
fi

cp "$guest/LCAppInfo.plist" "$sidestore/LCAppInfo.plist"
rm -rf -- "$guest"
mv "$sidestore" "$guest"
"$work/dylibify" "$guest/SideStore" "$guest/SideStore.dylib"
mv -f "$guest/SideStore.dylib" "$guest/SideStore"
chmod +x "$guest/SideStore"
ldid -S "$guest/SideStore"

for intent in Intents.intentdefinition ViewApp.intentdefinition; do
    if [[ -f "$guest/$intent" ]]; then
        cp "$guest/$intent" "$livecontainer/$intent"
    elif [[ ! -f "$livecontainer/$intent" ]]; then
        die "Missing $intent in both IPAs"
    fi
done

# LiveContainer resolves these two host-side intents through its support framework.
echo "Packaging App Intents for $intent_module"
rm -rf -- "$livecontainer/Metadata.appintents"
cp -a "$guest/Metadata.appintents" "$livecontainer/Metadata.appintents"
if [[ "$intent_module" == 16SideStoreSupport ]]; then
    perl -pi -e 's/9SideStore(20RefreshAllAppsIntentV|26RefreshAllAppsWidgetIntentV)/16SideStoreSupport$1/g' \
        "$livecontainer/Metadata.appintents/extract.actionsdata"
fi

rm -rf -- "$widget"
mv "$guest/PlugIns/AltWidgetExtension.appex" "$widget"
plutil -replace CFBundleIdentifier -string "$widget_id" "$widget/Info.plist"
plutil -replace CFBundleExecutable -string "$widget_executable" "$widget/Info.plist"
if [[ "$built_widget_executable" != "$widget_executable" ]]; then
    mv "$widget/$built_widget_executable" "$widget/$widget_executable"
fi
if [[ "$copy_widget_frameworks" == true ]]; then
    mkdir -p "$widget/Frameworks"
    cp -a "$guest/Frameworks/." "$widget/Frameworks/"
fi

find "$livecontainer" -type d -name _CodeSignature -prune -exec rm -rf -- {} +
ldid "-S$work/widget.entitlements" "$widget/$widget_executable"

(
    cd "$work/template"
    zip -qry "$work/combined.ipa" Payload -x '*/.DS_Store' '*/._*'
)
mv -f "$work/combined.ipa" "$output_ipa"
echo "Wrote $output_ipa"
