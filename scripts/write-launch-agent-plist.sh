#!/bin/sh
# Build phase (app target): writes the agent's launchd plist into
# AgentUndo.app/Contents/Library/LaunchAgents/, using identifiers from build settings.
set -eu
dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Library/LaunchAgents"
out="$dir/$AGENT_BUNDLE_ID.plist"
mkdir -p "$dir"
rm -f "$out"
pb=/usr/libexec/PlistBuddy
$pb -c "Add :Label string $AGENT_BUNDLE_ID" "$out" >/dev/null
$pb -c "Add :BundleProgram string Contents/MacOS/$AGENT_EXECUTABLE_NAME" "$out"
# Always running from login, restarted if it exits, so the hook never waits for a cold start.
$pb -c "Add :RunAtLoad bool true" "$out"
$pb -c "Add :KeepAlive bool true" "$out"
# On SIGTERM the agent records pending changes and a clean stop (a watchdog ends it after 15 s);
# launchd sends SIGKILL only after this many seconds.
$pb -c "Add :ExitTimeOut integer 20" "$out"
# Not Background: background jobs get throttled disk I/O and CPU, which would delay recording.
$pb -c "Add :ProcessType string Standard" "$out"
$pb -c "Add :MachServices dict" "$out"
$pb -c "Add :MachServices:$AGENT_MACH_SERVICE bool true" "$out"
$pb -c "Add :AssociatedBundleIdentifiers array" "$out"
$pb -c "Add :AssociatedBundleIdentifiers:0 string $APP_BUNDLE_ID" "$out"
plutil -lint "$out" >/dev/null
