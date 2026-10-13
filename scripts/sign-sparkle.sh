#!/bin/bash
# Re-sign Sparkle's nested helpers with our identity, inside-out. Xcode's normal
# Embed & Sign does not re-sign the XPC services for a plain build workflow.
# Official recipe: https://sparkle-project.org/documentation/sandboxing/
set -euo pipefail
FRAMEWORK="${1:?Sparkle.framework path is required}"
IDENTITY="${2:?Code signing identity is required}"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" == "NO" ]]; then exit 0; fi
[[ -d "$FRAMEWORK/Versions/B" ]] || { echo "Sparkle framework not embedded" >&2; exit 1; }
for part in XPCServices/Installer.xpc Autoupdate Updater.app; do
  /usr/bin/codesign --force --sign "$IDENTITY" --options runtime "$FRAMEWORK/Versions/B/$part"
done
/usr/bin/codesign --force --sign "$IDENTITY" --options runtime --preserve-metadata=entitlements \
  "$FRAMEWORK/Versions/B/XPCServices/Downloader.xpc"
/usr/bin/codesign --force --sign "$IDENTITY" --options runtime "$FRAMEWORK"
