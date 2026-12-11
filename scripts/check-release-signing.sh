#!/bin/sh
# Build phase: fail a Release build whose team or XPC client requirement is missing or a placeholder.
set -eu
# The phase's output: Xcode runs the phase again when this script or the build settings change.
stamp="${SCRIPT_OUTPUT_FILE_0:-}"
checked() { [ -z "$stamp" ] || touch "$stamp"; exit 0; }
[ "${CONFIGURATION:-}" = "Release" ] || checked

fail() { echo "error: $1" >&2; exit 1; }

case "${DEVELOPMENT_TEAM:-}" in
  "" ) fail "DEVELOPMENT_TEAM is not set. Copy Config/Local.xcconfig.example to Config/Local.xcconfig." ;;
  YOUR_TEAM_ID ) fail "DEVELOPMENT_TEAM is still the placeholder in Config/Local.xcconfig." ;;
esac

req="${AGENTUNDO_CLIENT_REQUIREMENT:-}"
[ -n "$req" ] || fail "AGENTUNDO_CLIENT_REQUIREMENT is empty."
case "$req" in
  *YOUR_TEAM_ID*|*'subject.OU] = ""'* ) fail "AGENTUNDO_CLIENT_REQUIREMENT contains a placeholder or empty team." ;;
esac
case "$req" in
  *"certificate 1[field.1.2.840.113635.100.6.2.6]"* ) ;;
  * ) fail "Release AGENTUNDO_CLIENT_REQUIREMENT must require a Developer ID certificate." ;;
esac
checked
