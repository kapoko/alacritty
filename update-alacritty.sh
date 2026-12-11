#!/usr/bin/env bash
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$ROOT/alacritty"
PATCH="$ROOT/patches/escape-drop.patch"
VERSION_FILE="$ROOT/.installed-version"

APP="/Applications/Alacritty.app"
STAGED="/Applications/.Alacritty-update.app"
BACKUP="/Applications/Alacritty.app.backup"

cd "$REPO"

# Check required files
[[ -f "$PATCH" ]] || {
    echo "Patch not found: $PATCH"
    exit 1
}

# Fetch latest releases
echo "Fetching releases..."
git fetch --tags origin

# Find latest stable release (exclude betas and RCs)
VERSION=$(
    git tag -l 'v[0-9]*' |
    grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' |
    sort -V |
    tail -1
)

[[ -n "$VERSION" ]] || {
    echo "No stable release found."
    exit 1
}

echo "Latest stable: $VERSION"

# Include patch checksum so editing the patch triggers a rebuild
BUILD_ID="$VERSION:$(shasum -a 256 "$PATCH" | awk '{print $1}')"

# Don't overwrite unexpected local source changes
if ! git diff --cached --quiet; then
    echo "Staged source changes found. Aborting."
    exit 1
fi

if ! git diff --quiet; then
    if ! git diff | cmp -s "$PATCH" -; then
        echo "Unexpected local modifications. Aborting."
        exit 1
    fi

    # Remove the patch left behind by an earlier updater.
    git apply --reverse "$PATCH"
fi

if [[ -n "$(git ls-files --others --exclude-standard)" ]]; then
    echo "Untracked source files found. Aborting."
    exit 1
fi

# Skip if the installed version and patch haven't changed
if [[ -f "$VERSION_FILE" ]] &&
   [[ "$(cat "$VERSION_FILE")" == "$BUILD_ID" ]] &&
   [[ -d "$APP" ]]; then
    echo "Alacritty $VERSION is already up to date (including patch)."
    exit 0
fi

# Don't rebuild if Alacritty is running
if pgrep -x alacritty >/dev/null; then
    echo "Quit Alacritty before updating (run this from Terminal)."
    exit 1
fi

# Switch to latest stable release
git restore .
git checkout --detach "$VERSION"

# Apply our custom drag-and-drop patch
if ! git apply --check "$PATCH"; then
    echo "Patch incompatible with $VERSION. Aborting."
    exit 1
fi

git apply "$PATCH"

# Remove only our patch, on both successful and failed updates.
trap 'git apply --reverse "$PATCH"' EXIT

# Build macOS application
echo "Building $VERSION..."
make app

BUILT="$REPO/target/release/osx/Alacritty.app"

[[ -d "$BUILT" ]] || {
    echo "Build failed: application not found."
    exit 1
}

# Clean up staging leftovers from interrupted updates
if [[ -e "$STAGED" ]]; then
    echo "Removing leftover staging directory..."
    rm -rf "$STAGED"
fi

# Stage new application
echo "Staging application..."
ditto "$BUILT" "$STAGED"

# Prevent conflicts with an existing backup
if [[ -e "$BACKUP" ]]; then
    echo "Existing backup found: $BACKUP"
    echo "Move or remove it before updating."
    exit 1
fi

# Back up currently installed version
if [[ -d "$APP" ]]; then
    mv "$APP" "$BACKUP"
fi

# Install with rollback on failure
echo "Installing..."
if ! mv "$STAGED" "$APP"; then
    echo "Installation failed. Restoring backup..."

    if [[ -d "$BACKUP" ]]; then
        mv "$BACKUP" "$APP"
    fi

    exit 1
fi

# Move previous version to Trash after successful installation
if [[ -d "$BACKUP" ]]; then
    echo "Moving previous version to Trash..."
    if ! osascript -e "tell application \"Finder\" to delete POSIX file \"$BACKUP\""; then
        echo "Warning: Could not move backup to Trash: $BACKUP"
    fi
fi

# Record successful installation
echo "$BUILD_ID" > "$VERSION_FILE"

echo
echo "Alacritty $VERSION installed successfully (patched)."
