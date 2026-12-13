#!/bin/bash
# Stage a local, certificate-signed Daily Preview from the tested optimized
# Debug build (ENABLE_DEBUG_DYLIB=NO). Never write to /Applications here.
set -euo pipefail
if [[ $# != 3 ]]; then
    echo "Usage: $0 /path/to/Debug/FineTune.app new-staging-directory revision" >&2
    exit 2
fi
identity=${FINETUNE_SIGNING_SHA1:?Set the exact Apple Development identity fingerprint}
team=${FINETUNE_SIGNING_TEAM:?Set the expected Apple Development team ID}
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ && "$team" =~ ^[A-Z0-9]{10}$ ]] || exit 2
root=$(cd "$(dirname "$0")/.." && pwd)
name="FineTune Daily Preview"
identifier=com.finetuneapp.FineTune.MasterVolumeTest
sourceContents="$1/Contents"
app="$2/$name.app"
contents="$app/Contents"
plist="$contents/Info.plist"
[[ "$1" == */Debug/FineTune.app && -x "$sourceContents/MacOS/FineTune" && -n "$3" ]]
[[ ! -e "$sourceContents/MacOS/FineTune.debug.dylib" ]]
[[ "$(plutil -extract CFBundleIdentifier raw "$sourceContents/Info.plist")" == com.finetuneapp.FineTune ]]
# Require a fresh directory. Do not copy test plug-ins into the preview.
mkdir "$2"
mkdir -p "$contents"
for item in Info.plist PkgInfo MacOS Resources Frameworks; do
    ditto "$sourceContents/$item" "$contents/$item"
done
plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
plutil -replace CFBundleName -string "$name" "$plist"
plutil -replace CFBundleDisplayName -string "$name" "$plist"
plutil -replace FineTunePreviewRevision -string "$3" "$plist"
plutil -replace FineTuneDebugSettingsDirectoryName -string 'FineTune Master Volume Test' "$plist"
for key in SUFeedURL SUEnableInstallerLauncherService CFBundleURLTypes; do
    plutil -remove "$key" "$plist"
done
plutil -replace SUEnableAutomaticChecks -bool NO "$plist"
plutil -replace SUAllowsAutomaticUpdates -bool NO "$plist"

# Use the default Apple designated requirement. Never fall back to ad hoc
# signing or reuse the hash-based requirement from the test host.
for framework in "$contents"/Frameworks/*.framework; do
    codesign --force --sign "$identity" --timestamp=none --preserve-metadata=flags,entitlements "$framework"
done
codesign --force --sign "$identity" --timestamp=none --entitlements "$root/FineTune/FineTune.entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app"
codesign --verify -R="identifier \"$identifier\" and anchor apple generic and certificate leaf[subject.OU] = \"$team\" and certificate leaf[field.1.2.840.113635.100.6.1.12] exists" "$app"
codesign -dr - "$app"
