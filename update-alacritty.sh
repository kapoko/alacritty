#!/usr/bin/env bash
set -euo pipefail

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO="$ROOT/alacritty"
PATCH="$ROOT/patches/escape-drop.patch"
VERSION_FILE="$ROOT/.installed-version"

APP="/Applications/Alacritty.app"
STAGED="/Applications/.Alacritty-update.app"
BACKUP="/Applications/Alacritty.app.backup"

LABEL="local.alacritty.updater"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG_DIR="$HOME/Library/Logs/AlacrittyUpdater"
BACKGROUND=false

xml_escape() {
    printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g; s/"/\&quot;/g; s/'"'"'/\&apos;/g'
}

case "${1:-}" in
    --install-launchagent)
        [[ $# -eq 1 ]] || { echo "Expected only --install-launchagent."; exit 1; }
        mkdir -p "$(dirname "$AGENT")" "$LOG_DIR"
        # launchd does not inherit the interactive shell's PATH.
        AGENT_PATH="${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        AGENT_TMP="$(mktemp "$AGENT.XXXXXX")"
        trap 'rm -f "$AGENT_TMP"' EXIT
        cat > "$AGENT_TMP" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$(xml_escape "$ROOT/update-alacritty.sh")</string>
        <string>--background</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PATH</key><string>$(xml_escape "$AGENT_PATH")</string>
        <key>CARGO_HOME</key><string>$(xml_escape "${CARGO_HOME:-$HOME/.cargo}")</string>
        <key>GIT_TERMINAL_PROMPT</key><string>0</string>
    </dict>
    <key>WorkingDirectory</key><string>$(xml_escape "$ROOT")</string>
    <key>RunAtLoad</key><true/>
    <key>StartInterval</key><integer>86400</integer>
    <key>ProcessType</key><string>Background</string>
    <key>StandardOutPath</key><string>$(xml_escape "$LOG_DIR/update.log")</string>
    <key>StandardErrorPath</key><string>$(xml_escape "$LOG_DIR/error.log")</string>
</dict>
</plist>
EOF
        plutil -lint "$AGENT_TMP"
        # Replace an existing registration when reinstalling.
        if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
            launchctl bootout "gui/$(id -u)/$LABEL"
        fi
        mv "$AGENT_TMP" "$AGENT"
        launchctl bootstrap "gui/$(id -u)" "$AGENT"
        echo "Installed daily updater: $AGENT"
        echo "Logs: $LOG_DIR"
        exit 0
        ;;
    --uninstall-launchagent)
        [[ $# -eq 1 ]] || { echo "Expected only --uninstall-launchagent."; exit 1; }
        if launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1; then
            launchctl bootout "gui/$(id -u)/$LABEL"
        fi
        rm -f "$AGENT"
        echo "Removed daily updater. Logs retained at: $LOG_DIR"
        exit 0
        ;;
    --background)
        [[ $# -eq 1 ]] || { echo "Expected only --background."; exit 1; }
        BACKGROUND=true
        echo "Update check: $(date)"
        ;;
    --help|-h)
        echo "Usage: $0 [--install-launchagent | --uninstall-launchagent | --background]"
        exit 0
        ;;
    "")
        [[ $# -eq 0 ]] || { echo "Unexpected empty argument."; exit 1; }
        ;;
    *)
        echo "Unknown option: $1 (use --help)"
        exit 1
        ;;
esac

# Serialize manual and scheduled updates before touching the source or app.
LOCK="$ROOT/.update-lock"
if ! mkdir "$LOCK" 2>/dev/null; then
    echo "Another update is running (lock: $LOCK)."
    exit 0
fi

PATCH_APPLIED=false
cleanup() {
    local status=$?
    if [[ "$PATCH_APPLIED" == true ]]; then
        git -C "$REPO" apply --reverse "$PATCH" || status=1
    fi
    rmdir "$LOCK" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A scheduled check must never interfere with a running terminal.
if [[ "$BACKGROUND" == true ]] && pgrep -x alacritty >/dev/null; then
    echo "Alacritty is running; skipping until the next scheduled check."
    exit 0
fi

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
PATCH_APPLIED=true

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
