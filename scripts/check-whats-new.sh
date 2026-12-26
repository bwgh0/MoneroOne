#!/bin/bash
# Release gate: fails when a version has no What's New entry in
# MoneroOne/Shared/Services/WhatsNew.swift, unless that version is listed in
# WhatsNewNotes.hotfixesWithoutNotes. Run it before a tag.
# The unit test WhatsNewReleaseGateTests checks the built app the same way.
#
# Usage: scripts/check-whats-new.sh [VERSION]   (default: MARKETING_VERSION)
# Example: scripts/check-whats-new.sh 1.1.2
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$ROOT/MoneroOne/Shared/Services/WhatsNew.swift"
VERSION="${1:-$(grep -m1 -o 'MARKETING_VERSION = [0-9.]*' "$ROOT/MoneroOne.xcodeproj/project.pbxproj" | awk '{print $3}')}"

# "1.1" and "1.1.0" are the same version.
normalize() {
    echo "$1" | awk -F. '{ printf "%d.%d.%d\n", $1, $2, ($3 == "" ? 0 : $3) }'
}

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
    echo "check-whats-new: '$VERSION' is not a version like 1.1.2" >&2
    exit 2
fi
WANT="$(normalize "$VERSION")"

# NotesVersion(major: 1, minor: 1, patch: 2) -> 1.1.2
versions() {
    grep -oE 'NotesVersion\(major: [0-9]+, minor: [0-9]+(, patch: [0-9]+)?\)' |
        sed -E 's/NotesVersion\(major: ([0-9]+), minor: ([0-9]+)(, patch: ([0-9]+))?\)/\1.\2.\4/' |
        while read -r v; do normalize "$v"; done
}

ENTRIES="$(grep -E '^[[:space:]]*version: NotesVersion\(' "$SOURCE" | versions)"
HOTFIXES="$(awk '/static let hotfixesWithoutNotes/ { inside = 1; next } inside && /^[[:space:]]*\]/ { exit } inside' "$SOURCE" | grep -v '^[[:space:]]*//' | versions || true)"

if grep -qx "$WANT" <<<"$ENTRIES"; then
    echo "What's New OK: $VERSION has an entry."
elif grep -qx "$WANT" <<<"$HOTFIXES"; then
    echo "What's New OK: $VERSION is a hotfix with no notes."
else
    echo "What's New MISSING: $VERSION has no entry in WhatsNewNotes.entries and is not in WhatsNewNotes.hotfixesWithoutNotes ($SOURCE)." >&2
    echo "Entries: $(echo $ENTRIES)  Hotfixes: $(echo $HOTFIXES)" >&2
    exit 1
fi
