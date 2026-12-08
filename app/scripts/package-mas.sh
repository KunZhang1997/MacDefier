#!/usr/bin/env bash
# Build & optionally upload a Mac App Store (MAS) archive/.pkg for MacDefier
# without altering the existing Developer ID / website distribution flow
# (scripts/package-release.sh) or /Applications/MacDefier.app.
#
# Usage:
#   ./scripts/package-mas.sh --upload [VERSION] [BUILD]
#   MACDEFIER_MAS_ALLOW_UNSIGNED=1 ./scripts/package-mas.sh [VERSION] [BUILD]
#   MACDEFIER_MAS_PROFILE_PATH=/path/to/MacDefier_MAS.provisionprofile \
#     ./scripts/package-mas.sh [VERSION] [BUILD]
set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin:$PATH"

UPLOAD_MODE=0
POSITIONAL=()
for arg in "$@"; do
  case "$arg" in
    --upload) UPLOAD_MODE=1 ;;
    *) POSITIONAL+=("$arg") ;;
  esac
done

VERSION="${POSITIONAL[0]:-0.22}"
BUILD_NUMBER="${POSITIONAL[1]:-22}"
ARCHS="${MACDEFIER_MAS_ARCHS:-arm64 x86_64}"
TEAM_ID="${MACDEFIER_MAS_TEAM_ID:?Set MACDEFIER_MAS_TEAM_ID to your Apple Developer Team ID}"
ALLOW_UNSIGNED="${MACDEFIER_MAS_ALLOW_UNSIGNED:-0}"
MAS_PROFILE="${MACDEFIER_MAS_PROFILE_PATH:-}"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VAULT_APP="$ROOT/app"
DIST_MAS="$ROOT/dist/mas"
LIFECYCLE="$VAULT_APP/scripts/single_app_build.py"
if [[ "${SINGLE_APP_PRODUCT:-}" != MacDefier ]]; then
  exec python3 "$LIFECYCLE" run /bin/bash "$0" "$@"
fi

ENTITLEMENTS="${MACDEFIER_MAS_ENTITLEMENTS:-$VAULT_APP/scripts/MacDefier-MAS.entitlements}"
HELPER_ENTITLEMENTS="${MACDEFIER_MAS_HELPER_ENTITLEMENTS:-$VAULT_APP/scripts/MacDefier-Helper-MAS.entitlements}"
CACHE="${MACDEFIER_MAS_BUILD_CACHE:-$HOME/Library/Caches/MacDefier-mas-build}"

assert_safe_scratch() {
  local requested="$1" label="$2" marker="$3"
  case "$requested" in
    "$HOME/Library/Caches/MacDefier-"*|/private/tmp/MacDefier-*|/tmp/MacDefier-*) ;;
    *) echo "拒绝不安全的 ${label} 路径: ${requested}" >&2; exit 2 ;;
  esac
  case "$requested" in
    *"/../"*|*"/.."|*"/./"*|*"//"*) echo "拒绝未规范化的 ${label} 路径: ${requested}" >&2; exit 2 ;;
  esac
  local parent="$(dirname "$requested")" leaf="$(basename "$requested")"
  [[ -d "$parent" ]] || mkdir -p "$parent"
  local path="$(cd "$parent" && pwd -P)/$leaf"
  [[ ! -L "$requested" ]] || { echo "拒绝符号链接 ${label}: ${requested}" >&2; exit 2; }
  mkdir -p "$path"
  local markerPath="$path/.macdefier-$marker"
  if [[ -f "$markerPath" ]]; then
    [[ "$(<"$markerPath")" == "macdefier-scratch-v1" ]] \
      || { echo "${label} marker 无效: ${markerPath}" >&2; exit 2; }
  elif [[ -z "$(find "$path" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
    printf '%s\n' 'macdefier-scratch-v1' > "$markerPath"
  else
    echo "拒绝复用没有 marker 的非空 ${label}: ${path}" >&2; exit 2
  fi
  printf '%s\n' "$path"
}

resolve_identity() {
  local pattern="$1"
  security find-identity -v 2>/dev/null \
    | grep -E "$pattern" \
    | head -n 1 \
    | sed -E 's/^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]{40}[[:space:]]+"([^"]+)".*$/\1/' || true
}

APP_IDENTITY="${MACDEFIER_MAS_APP_IDENTITY:-}"
if [[ -z "$APP_IDENTITY" ]]; then
  APP_IDENTITY="$(resolve_identity 'Apple Distribution:|3rd Party Mac Developer Application:')"
fi

INSTALLER_IDENTITY="${MACDEFIER_MAS_INSTALLER_IDENTITY:-}"
if [[ -z "$INSTALLER_IDENTITY" ]]; then
  INSTALLER_IDENTITY="$(resolve_identity '3rd Party Mac Developer Installer:|Mac Installer Distribution:')"
fi

DEV_IDENTITY="${MACDEFIER_MAS_DEV_IDENTITY:-}"
if [[ -z "$DEV_IDENTITY" ]]; then
  DEV_IDENTITY="$(resolve_identity 'Apple Development:|Mac Developer:')"
fi

if [[ "$UPLOAD_MODE" == "1" ]]; then
  if [[ -z "$DEV_IDENTITY" ]]; then
    echo "ERROR: --upload mode requires an Apple Development signing identity in Keychain." >&2
    exit 2
  fi
elif [[ "$ALLOW_UNSIGNED" != "1" ]]; then
  if [[ -z "$APP_IDENTITY" ]]; then
    echo "ERROR: missing Mac App Store app signing certificate (Apple Distribution or 3rd Party Mac Developer Application)." >&2
    exit 2
  fi
  if [[ -z "$INSTALLER_IDENTITY" ]]; then
    echo "ERROR: missing Mac App Store installer certificate (3rd Party Mac Developer Installer or Mac Installer Distribution)." >&2
    exit 2
  fi
  if [[ -z "$MAS_PROFILE" || ! -f "$MAS_PROFILE" ]]; then
    echo "ERROR: missing Mac App Store provisioning profile (set MACDEFIER_MAS_PROFILE_PATH)." >&2
    exit 2
  fi
fi

CACHE="$(assert_safe_scratch "$CACHE" "MAS build cache" mas-build-cache)"
python3 "$LIFECYCLE" track "$CACHE"

command -v xcodegen >/dev/null
command -v xcodebuild >/dev/null
plutil -lint "$ENTITLEMENTS" >/dev/null
plutil -lint "$HELPER_ENTITLEMENTS" >/dev/null

echo "==> [1/6] rsync vault app → isolated MAS cache ($CACHE)"
rsync -a --delete \
  --exclude '.macdefier-*' \
  --exclude '.build' --exclude 'build' --exclude 'DerivedData' \
  --exclude '.git' --exclude '*.xcodeproj/project.xcworkspace/xcuserdata' \
  --exclude '*.xcodeproj/xcuserdata' \
  "$VAULT_APP/" "$CACHE/"

echo "==> [2/6] patch isolated MAS project.yml & Info.plist (strip Sparkle self-updater only; vault untouched)"
python3 - "$CACHE/project.yml" "$CACHE/Config/Info.plist" <<'PY'
import plistlib, re, sys
from pathlib import Path

yml_path = Path(sys.argv[1])
plist_path = Path(sys.argv[2])

text = yml_path.read_text(encoding="utf-8")

# 1) Remove Sparkle remote package from packages:
text = re.sub(
    r"  Sparkle:\n    url: https://github\.com/sparkle-project/Sparkle\n    exactVersion: [^\n]+\n",
    "",
    text,
)
# 2) Remove SU* properties from MacDefier info.properties
text = re.sub(r"        SU[A-Za-z]+: [^\n]+\n", "", text)
# 3) Remove Vendor/Sparkle-LICENSE.txt resource entry
text = re.sub(r"      - path: Vendor/Sparkle-LICENSE\.txt\n        buildPhase: resources\n", "", text)
# 4) Add MACDEFIER_MAS compilation condition
text = text.replace(
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited)"',
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) MACDEFIER_MAS"',
)
# 5) Remove Sparkle dependency from MacDefier target
text = re.sub(r"      - package: Sparkle\n        product: Sparkle\n", "", text)
# 6) Drop scheme testTargets & MacDefierTests target in isolated MAS project
text = re.sub(r"\n    scheme:\n      testTargets:\n        - MacDefierTests\n  MacDefierTests:[\s\S]*\Z", "\n", text)

yml_path.write_text(text, encoding="utf-8")

with plist_path.open("rb") as f:
    info = plistlib.load(f)
for k in [k for k in list(info.keys()) if k.startswith("SU")]:
    del info[k]
with plist_path.open("wb") as f:
    plistlib.dump(info, f)
PY

cd "$CACHE"
echo "==> [3/6] xcodegen generate (isolated MAS project)"
xcodegen generate

echo "==> [4/6] xcodebuild Release (${VERSION} build ${BUILD_NUMBER}, archs: ${ARCHS})"
rm -rf "$CACHE/DerivedData"
xcodebuild -project MacDefier.xcodeproj -scheme MacDefier -configuration Release \
  -derivedDataPath "$CACHE/DerivedData" \
  -destination 'generic/platform=macOS' \
  build \
  ARCHS="$ARCHS" \
  ONLY_ACTIVE_ARCH=NO \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  ENABLE_HARDENED_RUNTIME=YES \
  MARKETING_VERSION="$VERSION" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER"

BUILT_APP="$CACHE/DerivedData/Build/Products/Release/MacDefier.app"
[[ -d "$BUILT_APP" ]] || { echo "ERROR: missing built app: $BUILT_APP" >&2; exit 1; }

echo "==> [5/6] stage MAS .app + verify Assets.car, Info.plist, and zero Sparkle/debug residue"
STAGE_ROOT="$SINGLE_APP_WORK/mas-stage"
mkdir -p "$STAGE_ROOT"
APP_BUNDLE="$STAGE_ROOT/MacDefier.app"
ditto "$BUILT_APP" "$APP_BUNDLE"

# Copy NOTICE into Resources
[[ -f "$VAULT_APP/NOTICE" ]] || { echo "ERROR: missing NOTICE" >&2; exit 1; }
ditto "$VAULT_APP/NOTICE" "$APP_BUNDLE/Contents/Resources/NOTICE"

# Ensure no Sparkle framework, debug/preview dylibs, or stray zip archives
if [[ -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]]; then
  echo "ERROR: Sparkle.framework must not be embedded in MAS build" >&2
  exit 1
fi
if find "$APP_BUNDLE" \( -name '*.debug.dylib' -o -name '__preview.dylib' \) | grep -q .; then
  echo "ERROR: debug/preview dylib found in MAS stage" >&2
  exit 1
fi
if find "$APP_BUNDLE/Contents/Resources" -name '*.zip' -print -quit | grep -q .; then
  echo "ERROR: stray .zip archive found in Resources" >&2
  exit 1
fi

# Verify Assets.car & AppIcon.icns (fixes ITMS-90546); fallback to actool if missing
if [[ ! -f "$APP_BUNDLE/Contents/Resources/Assets.car" || ! -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]]; then
  echo "    -> Compiling Assets.xcassets via actool fallback…"
  xcrun actool "$CACHE/MacDefier/Assets.xcassets" \
    --compile "$APP_BUNDLE/Contents/Resources" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --app-icon AppIcon \
    --output-partial-info-plist "$SINGLE_APP_WORK/actool-partial.plist" \
    --errors --warnings --notices
fi
[[ -f "$APP_BUNDLE/Contents/Resources/Assets.car" ]] || { echo "ERROR: Assets.car missing (ITMS-90546 risk)" >&2; exit 1; }
[[ -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]] || { echo "ERROR: AppIcon.icns missing" >&2; exit 1; }

# Sync MAS compliance & SDK Info.plist keys
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
SDK_BUILD="$(xcrun --sdk macosx --show-sdk-build-version)"
XCODE_VER_RAW="$(xcodebuild -version | awk '/^Xcode /{print $2}')"
XCODE_BUILD="$(xcodebuild -version | awk '/^Build version /{print $3}')"
XCODE_DT_NUM="$(python3 -c 'v="'"$XCODE_VER_RAW"'".split("."); print(f"{int(v[0]):02d}{int(v[1]) if len(v)>1 else 0}{int(v[2]) if len(v)>2 else 0}")')"
PLATFORM_PLIST="$(xcode-select -p)/Platforms/MacOSX.platform/Info.plist"
PLATFORM_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :BuildVersion' "$PLATFORM_PLIST" 2>/dev/null || echo "$SDK_BUILD")"

set_plist_str() {
  /usr/libexec/PlistBuddy -c "Delete :$1" "$APP_BUNDLE/Contents/Info.plist" >/dev/null 2>&1 || true
  /usr/libexec/PlistBuddy -c "Add :$1 string $2" "$APP_BUNDLE/Contents/Info.plist"
}

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER}" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string ${BUILD_NUMBER}" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :CFBundleSupportedPlatforms" "$APP_BUNDLE/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string MacOSX" "$APP_BUNDLE/Contents/Info.plist"
set_plist_str "BuildMachineOSBuild" "$(sw_vers -buildVersion)"
set_plist_str "DTCompiler" "com.apple.compilers.llvm.clang.1_0"
set_plist_str "DTPlatformBuild" "$PLATFORM_BUILD"
set_plist_str "DTPlatformName" "macosx"
set_plist_str "DTPlatformVersion" "$SDK_VERSION"
set_plist_str "DTSDKBuild" "$SDK_BUILD"
set_plist_str "DTSDKName" "macosx${SDK_VERSION}"
set_plist_str "DTXcode" "$XCODE_DT_NUM"
set_plist_str "DTXcodeBuild" "$XCODE_BUILD"
/usr/libexec/PlistBuddy -c "Delete :ITSAppUsesNonExemptEncryption" "$APP_BUNDLE/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :ITSAppUsesNonExemptEncryption bool false" "$APP_BUNDLE/Contents/Info.plist"

plutil -lint "$APP_BUNDLE/Contents/Info.plist" >/dev/null
# Ensure all files inside the .app bundle are world-readable (fixes MAS installer root-only read error).
chmod -R a+rX "$APP_BUNDLE"
chmod a+rx "$APP_BUNDLE/Contents/MacOS/MacDefier"
if [[ -f "$APP_BUNDLE/Contents/MacOS/MacDefier-UninstallHelper" ]]; then
  chmod a+rx "$APP_BUNDLE/Contents/MacOS/MacDefier-UninstallHelper"
fi
rm -f "$APP_BUNDLE/Icon"$'\r' 2>/dev/null || true
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

if [[ "$ALLOW_UNSIGNED" == "1" ]]; then
  echo "==> Dry verification succeeded (MACDEFIER_MAS_ALLOW_UNSIGNED=1)."
  echo "    Bundle verified: ${APP_BUNDLE}"
  echo "    Architectures: $(lipo -archs "$APP_BUNDLE/Contents/MacOS/MacDefier")"
  echo "    Assets.car: $(ls -lh "$APP_BUNDLE/Contents/Resources/Assets.car" | awk '{print $5}')"
  exit 0
fi

sign_bundle() {
  local target_app="$1" identity="$2"
  local helper="$target_app/Contents/MacOS/MacDefier-UninstallHelper"
  if [[ -x "$helper" ]]; then
    codesign --force --options runtime --timestamp \
      --identifier com.macdefier.app.uninstall-helper \
      --entitlements "$HELPER_ENTITLEMENTS" \
      --sign "$identity" \
      "$helper"
  fi
  codesign --force --options runtime --timestamp \
    --identifier com.macdefier.app \
    --entitlements "$ENTITLEMENTS" \
    --sign "$identity" \
    "$target_app"
  codesign --verify --deep --strict --verbose=2 "$target_app"
}

if [[ "$UPLOAD_MODE" == "1" ]]; then
  echo "==> [6/6] Pre-signing .app with ${DEV_IDENTITY} & uploading via Xcode Cloud Signing…"
  sign_bundle "$APP_BUNDLE" "$DEV_IDENTITY"

  ARCHIVE_PATH="$SINGLE_APP_WORK/MacDefier-macOS-${VERSION}.xcarchive"
  EXPORT_PLIST="$SINGLE_APP_WORK/ExportOptions-MAS.plist"
  EXPORT_OUT="$SINGLE_APP_WORK/mas-export-out"
  mkdir -p "$ARCHIVE_PATH/Products/Applications" "$ARCHIVE_PATH/dSYMs"
  mv "$APP_BUNDLE" "$ARCHIVE_PATH/Products/Applications/MacDefier.app"
  APP_BUNDLE="$ARCHIVE_PATH/Products/Applications/MacDefier.app"
  for dsym in "$CACHE/DerivedData/Build/Products/Release/"*.dSYM; do
    [[ -d "$dsym" ]] && ditto "$dsym" "$ARCHIVE_PATH/dSYMs/$(basename "$dsym")"
  done

  ARCH_XML=""
  for a in $ARCHS; do
    ARCH_XML="${ARCH_XML}\n\t\t\t<string>${a}</string>"
  done

  CREATION_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  cat <<EOF > "$ARCHIVE_PATH/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>ApplicationProperties</key>
	<dict>
		<key>ApplicationPath</key>
		<string>Applications/MacDefier.app</string>
		<key>Architectures</key>
		<array>$(printf '%b' "$ARCH_XML")
		</array>
		<key>CFBundleIdentifier</key>
		<string>com.macdefier.app</string>
		<key>CFBundleShortVersionString</key>
		<string>${VERSION}</string>
		<key>CFBundleVersion</key>
		<string>${BUILD_NUMBER}</string>
		<key>SigningIdentity</key>
		<string>${DEV_IDENTITY}</string>
		<key>Team</key>
		<string>${TEAM_ID}</string>
	</dict>
	<key>ArchiveVersion</key>
	<integer>2</integer>
	<key>CreationDate</key>
	<date>${CREATION_DATE}</date>
	<key>Name</key>
	<string>MacDefier</string>
	<key>SchemeName</key>
	<string>MacDefier</string>
</dict>
</plist>
EOF

  cat <<EOF > "$EXPORT_PLIST"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>teamID</key>
	<string>${TEAM_ID}</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
	<key>stripSwiftSymbols</key>
	<true/>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
EOF

  echo "==> Exporting and uploading MacDefier ${VERSION} (build ${BUILD_NUMBER}) to App Store Connect…"
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportOptionsPlist "$EXPORT_PLIST" \
    -exportPath "$EXPORT_OUT" \
    -allowProvisioningUpdates
  echo ""
  echo "========================================"
  echo " Mac App Store 上传完成 / MAS upload succeeded"
  echo "  MacDefier ${VERSION} (build ${BUILD_NUMBER})"
  echo "========================================"
  exit 0
fi

mkdir -p "$DIST_MAS"
OUT_PKG="$DIST_MAS/MacDefier-${VERSION}-b${BUILD_NUMBER}-mas.pkg"
if [[ -e "$OUT_PKG" ]]; then
  echo "ERROR: output already exists; refusing to overwrite: $OUT_PKG" >&2
  exit 1
fi

echo "==> [6/6] Embedding provisioning profile, signing .app & building .pkg…"
cp -f "$MAS_PROFILE" "$APP_BUNDLE/Contents/embedded.provisionprofile"
chmod 0644 "$APP_BUNDLE/Contents/embedded.provisionprofile"
sign_bundle "$APP_BUNDLE" "$APP_IDENTITY"

productbuild \
  --component "$APP_BUNDLE" /Applications \
  --sign "$INSTALLER_IDENTITY" \
  "$OUT_PKG"

pkgutil --check-signature "$OUT_PKG"
ls -lh "$OUT_PKG"
echo ""
echo "========================================"
echo " Mac App Store 安装包已生成 / MAS .pkg ready"
echo "  ${OUT_PKG}"
echo "========================================"
