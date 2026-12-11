#!/bin/sh
# Builds the Debug app and installs it at ~/Applications/AgentUndo.app, then registers its background
# agent with launchd (SMAppService). The registration must point at a stable copy, never at
# DerivedData. Replaces an earlier copy after stopping its agent, and links ~/.local/bin/agentundo
# to its CLI.
#
# Usage: scripts/dev-install.sh
set -eu
cd "$(dirname "$0")/.."

app_dir="$HOME/Applications"
installed="$app_dir/AgentUndo.app"
derived="build/DerivedData"

if [ ! -f Config/Local.xcconfig ]; then
    echo "Config/Local.xcconfig is missing: copy Config/Local.xcconfig.example and set DEVELOPMENT_TEAM." >&2
    exit 1
fi

xcodegen generate --quiet
xcodebuild -project AgentUndo.xcodeproj -scheme AgentUndo -configuration Debug \
    -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" build -quiet
built="$derived/Build/Products/Debug/AgentUndo.app"
codesign --verify --deep --strict "$built"

if [ -d "$installed" ]; then
    echo "Stopping and replacing the installed copy"
    "$installed/Contents/MacOS/AgentUndo" --unregister-agent || true
    rm -rf "$installed"
fi
mkdir -p "$app_dir"
ditto "$built" "$installed"
# LaunchServices must know the copy: Login Items and privacy dialogs show its name and icon.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$installed"

status=0
"$installed/Contents/MacOS/AgentUndo" --register-agent || status=$?
if [ "$status" -eq 3 ]; then
    echo "Approve AgentUndo in System Settings > General > Login Items (opened for you). Waiting up to 3 minutes..."
    tries=0
    until "$installed/Contents/MacOS/AgentUndo" --register-agent >/dev/null 2>&1; do
        tries=$((tries + 1))
        if [ "$tries" -ge 90 ]; then
            echo "Still not approved; run scripts/dev-install.sh again after approving." >&2
            exit 1
        fi
        sleep 2
    done
elif [ "$status" -ne 0 ]; then
    exit "$status"
fi

# The agent starts at once (RunAtLoad). --agent-status exits 0 when it is running, 2 when it
# answers but is not running (starting, recovering or degraded), 1 when it does not answer.
log_hint="log show --last 5m --info --predicate 'subsystem BEGINSWITH \"io.github.decodingafterlife\"'"
tries=0
while :; do
    code=0
    report=$("$installed/Contents/MacOS/AgentUndo" --agent-status 2>&1) || code=$?
    if [ "$code" -eq 0 ]; then
        echo "$report"
        break
    fi
    if [ "$code" -eq 2 ] && echo "$report" | grep -q '^agent: degraded'; then
        echo "$report" >&2
        echo "The agent started but is degraded (reason above). Details: $log_hint" >&2
        exit 1
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge 15 ]; then
        echo "$report" >&2
        echo "The agent is not running after 15 s. Details: $log_hint" >&2
        exit 1
    fi
    sleep 1
done
echo "Installed: $installed"

# The command on PATH: a symlink in ~/.local/bin, replaced only if it is ours (it points into an
# AgentUndo.app); anything else in its place is left alone.
cli="$installed/Contents/Helpers/agentundo"
bin_dir="$HOME/.local/bin"
link="$bin_dir/agentundo"
mkdir -p "$bin_dir"
if [ -L "$link" ]; then
    case "$(readlink "$link")" in
        */AgentUndo.app/Contents/Helpers/agentundo) ln -sfn "$cli" "$link" ;;
        *) echo "Left $link alone: it is a symlink to $(readlink "$link"), not to an AgentUndo.app" >&2 ;;
    esac
elif [ -e "$link" ]; then
    echo "Left $link alone: it is not a symlink" >&2
else
    ln -s "$cli" "$link"
fi
echo "CLI: $link -> $cli"
case ":$PATH:" in
    *":$bin_dir:"*) ;;
    *)
        echo "$bin_dir is not on your PATH. Add it with:"
        echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> ~/.zprofile && source ~/.zprofile"
        ;;
esac
