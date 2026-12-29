# Reel build recipes
# Usage: just <recipe> [args]

set shell := ["bash", "-cu"]

app_name := "Reel"
bundle_id := "com.rselbach.reel"
app_dir := ".build/" + app_name + ".app"
entitlements := "Reel.entitlements"

# Default recipe: build the app
default: build-app

# Build Blood workspace binary in release mode
build:
    mkdir -p .build/release && blood build reel.main --release -o .build/release/Reel

# Type-check the Blood workspace
check:
    blood check

# Lint the Blood workspace
lint:
    blood lint

# Run the Blood test suite
test:
    blood test

# Verify handwritten production Blood line ratio (> 90%)
ratio:
    python3 scripts/check-blood-ratio.py

# Build aliases with explicit intent for common workflows
build-release: build
    # no-op: kept as a clear command alias

run-release: run

# Create signed installer package
package: dmg-signed

# Create unsigned installer package
package-unsigned: dmg

# Build the .app bundle
build-app: build
    #!/usr/bin/env bash
    set -euo pipefail
    rm -rf "{{ app_dir }}"
    mkdir -p "{{ app_dir }}/Contents/MacOS"
    mkdir -p "{{ app_dir }}/Contents/Resources"
    cp .build/release/Reel "{{ app_dir }}/Contents/MacOS/"
    cp Sources/Info.plist "{{ app_dir }}/Contents/Info.plist"
    version="${VERSION:-}"
    if [[ -n "${version}" ]]; then
        ./scripts/release/set-version.sh "${version}" "{{ app_dir }}/Contents/Info.plist"
    else
        latest_tag="$(git describe --tags --abbrev=0 --match 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null || true)"
        if [[ -n "${latest_tag}" ]] && ./scripts/release/validate-release-tag.sh "${latest_tag#v}" >/dev/null 2>&1; then
            ./scripts/release/set-version.sh "${latest_tag#v}" "{{ app_dir }}/Contents/Info.plist"
        fi
    fi
    git_commit="$(git rev-parse --short HEAD 2>/dev/null || echo "dev")"
    /usr/libexec/PlistBuddy -c "Set :GitCommit ${git_commit}" "{{ app_dir }}/Contents/Info.plist"
    echo "Embedded commit: ${git_commit}"
    cp Sources/AppIcon.icns "{{ app_dir }}/Contents/Resources/"
    sparkle_framework_path="${SPARKLE_FRAMEWORK_PATH:-}"
    if [[ -z "${sparkle_framework_path}" ]]; then
        sparkle_framework_path="$(find .build -type d -ipath "*/release/Sparkle.framework" -print -quit 2>/dev/null || true)"
    fi
    if [[ -n "${sparkle_framework_path}" && -d "${sparkle_framework_path}" ]]; then
        mkdir -p "{{ app_dir }}/Contents/Frameworks"
        cp -R "${sparkle_framework_path}" "{{ app_dir }}/Contents/Frameworks/"
        if ! otool -l "{{ app_dir }}/Contents/MacOS/Reel" | grep -q '@executable_path/../Frameworks'; then
            install_name_tool -add_rpath @executable_path/../Frameworks "{{ app_dir }}/Contents/MacOS/Reel"
        fi
    fi
    echo "Built: {{ app_dir }}"
    echo "Run: open '{{ app_dir }}'"

# Code sign the app (requires SIGNING_IDENTITY env var)
sign: build-app
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -z "${SIGNING_IDENTITY:-}" ]]; then
        echo "Error: SIGNING_IDENTITY not set" >&2
        echo "Find your identity with: security find-identity -v -p codesigning" >&2
        echo "Then: export SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)'" >&2
        exit 1
    fi
    echo "Signing with: ${SIGNING_IDENTITY}"
    sparkle_framework="{{ app_dir }}/Contents/Frameworks/Sparkle.framework"
    if [[ -d "${sparkle_framework}" ]]; then
        if [[ -d "${sparkle_framework}/Versions/Current" ]]; then
            sparkle_root="$(cd "${sparkle_framework}/Versions/Current" && pwd -P)"
        else
            sparkle_root="${sparkle_framework}"
        fi
        for component in \
            "${sparkle_root}/XPCServices/Installer.xpc" \
            "${sparkle_root}/XPCServices/Downloader.xpc" \
            "${sparkle_root}/Autoupdate" \
            "${sparkle_root}/Updater.app"; do
            if [[ -e "${component}" ]]; then
                codesign --force --options runtime --timestamp \
                    --sign "${SIGNING_IDENTITY}" \
                    "${component}"
            fi
        done
        codesign --force --options runtime --timestamp \
            --sign "${SIGNING_IDENTITY}" \
            "${sparkle_framework}"
    fi
    codesign --force --options runtime --timestamp --entitlements "{{ entitlements }}" \
        --sign "${SIGNING_IDENTITY}" \
        "{{ app_dir }}/Contents/MacOS/Reel"
    codesign --force --options runtime --timestamp --entitlements "{{ entitlements }}" \
        --sign "${SIGNING_IDENTITY}" \
        "{{ app_dir }}"
    echo "Verifying signature..."
    codesign --verify --deep --strict --verbose=2 "{{ app_dir }}"
    echo "Signature valid!"

# Sign and notarize the app (requires SIGNING_IDENTITY and NOTARIZE_PROFILE env vars)
notarize: sign
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -z "${NOTARIZE_PROFILE:-}" ]]; then
        echo "Error: NOTARIZE_PROFILE is not set" >&2
        exit 1
    fi
    zip_path=".build/{{ app_name }}.zip"
    trap 'rm -f "${zip_path}"' EXIT
    echo "Creating zip for notarization..."
    ditto -c -k --keepParent "{{ app_dir }}" "${zip_path}"
    ./scripts/release/notarize-and-staple.sh "{{ app_dir }}" "${zip_path}"
    echo "Notarization complete!"

# Create a .dmg installer from existing app bundle (no rebuild)
_dmg-only:
    #!/usr/bin/env bash
    set -euo pipefail
    dmg_path=".build/{{ app_name }}.dmg"
    dmg_staging=".build/dmg"
    echo "Creating DMG..."
    rm -rf "${dmg_staging}" "${dmg_path}"
    mkdir -p "${dmg_staging}"
    cp -R "{{ app_dir }}" "${dmg_staging}/"
    ln -s /Applications "${dmg_staging}/Applications"
    diskutil image create from --format UDZO --volumeName "{{ app_name }}" "${dmg_staging}" "${dmg_path}"
    rm -rf "${dmg_staging}"
    echo "Created: ${dmg_path}"

# Create a .dmg installer (unsigned)
dmg: build-app _dmg-only

# Sign an existing DMG (requires SIGNING_IDENTITY env var)
_sign-dmg:
    #!/usr/bin/env bash
    set -euo pipefail
    dmg_path=".build/{{ app_name }}.dmg"
    if [[ -z "${SIGNING_IDENTITY:-}" ]]; then
        echo "Error: SIGNING_IDENTITY not set" >&2
        exit 1
    fi
    echo "Signing DMG..."
    codesign --force --timestamp --sign "${SIGNING_IDENTITY}" "${dmg_path}"
    echo "Signed: ${dmg_path}"

# Notarize and staple an existing DMG (requires NOTARIZE_PROFILE env var)
_notarize-dmg:
    #!/usr/bin/env bash
    set -euo pipefail
    dmg_path=".build/{{ app_name }}.dmg"
    if [[ -z "${NOTARIZE_PROFILE:-}" ]]; then
        echo "Error: NOTARIZE_PROFILE is not set" >&2
        exit 1
    fi
    if [[ ! -f "${dmg_path}" ]]; then
        echo "Error: DMG not found at ${dmg_path}" >&2
        exit 1
    fi
    echo "Notarizing DMG..."
    ./scripts/release/notarize-and-staple.sh "${dmg_path}" "${dmg_path}"
    echo "Notarized and stapled: ${dmg_path}"

# Create a signed .dmg installer (requires SIGNING_IDENTITY env var)
dmg-signed: sign _dmg-only _sign-dmg

# Create a signed, notarized, and stapled .dmg installer
dmg-notarized: notarize _dmg-only _sign-dmg _notarize-dmg

# Open the built app
run: build-app
    open "{{ app_dir }}"

run-signed: sign
    open "{{ app_dir }}"

# Clean build artifacts
clean:
    rm -rf .build

# Validate feature tracker and manual validation checklist
validate-docs:
    python3 scripts/validate-feature-docs.py

# Validate Blood types, source ratio, docs, scripts, and bundle metadata
validate: check ratio validate-docs
    python3 -m compileall -q scripts
    find scripts -type f -name '*.sh' -exec bash -n {} +
    plutil -lint Sources/Info.plist Reel.entitlements

# Regenerate manual validation checklist from canonical tracker
generate-checklist:
    python3 scripts/generate-manual-validation-checklist.py

# Record a manual validation result in the canonical tracker
[positional-arguments]
record-manual story_id result notes="":
    python3 scripts/record-manual-validation.py --id "$1" --result "$2" --notes "$3"

# Preview a manual validation result without writing files
[positional-arguments]
record-manual-dry-run story_id result notes="":
    python3 scripts/record-manual-validation.py --id "$1" --result "$2" --notes "$3" --dry-run

# Summarize manual validation progress; accepts status script flags
[positional-arguments]
manual-status *args:
    python3 scripts/manual-validation-status.py "$@"

# List available signing identities
list-identities:
    security find-identity -v -p codesigning

# Show help
help:
    @echo "Reel build system"
    @echo ""
    @echo "Recipes:"
    @echo "  build          Build Blood release binary"
    @echo "  build-app      Build the .app bundle (default)"
    @echo "  check          Type-check the Blood workspace"
    @echo "  lint           Lint the Blood workspace"
    @echo "  test           Run the Blood test suite"
    @echo "  ratio          Verify Blood production source ratio (> 90%)"
    @echo "  validate       Validate Blood types, ratio, docs, scripts, and metadata"
    @echo "  sign           Code sign the app"
    @echo "  notarize       Sign and notarize the app"
    @echo "  dmg            Create unsigned .dmg"
    @echo "  dmg-signed     Create signed .dmg"
    @echo "  dmg-notarized  Create signed, notarized, and stapled .dmg"
    @echo "  validate-docs  Validate feature tracker docs"
    @echo "  generate-checklist Regenerate manual checklist from CSV"
    @echo "  record-manual  Record manual validation result in CSV"
    @echo "  record-manual-dry-run Preview manual validation result"
    @echo "  manual-status  Summarize manual validation progress"
    @echo "  run            Build and open the app"
    @echo "  run-signed     Build, sign, and open the app"
    @echo "  clean          Remove build artifacts"
    @echo "  list-identities Show available signing certs"
    @echo ""
    @echo "Environment variables:"
    @echo "  VERSION                 Override bundle version (X.Y.Z)"
    @echo "  SPARKLE_FRAMEWORK_PATH  Optional path to Sparkle.framework to bundle"
    @echo "  SIGNING_IDENTITY        Developer ID Application certificate"
    @echo "  NOTARIZE_PROFILE        Keychain profile for notarytool"
