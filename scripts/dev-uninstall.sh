#!/bin/sh
# Unregisters the dev install's background agent, boots out any stale launchd job with our label,
# and removes ~/Applications/AgentUndo.app. Run it before switching build locations.
#
# Usage: scripts/dev-uninstall.sh [--reset-privacy] [--delete-data]
#   --reset-privacy  forget the Files and Folders answers given to AgentUndo (tccutil), so the
#                    dialogs appear again
#   --delete-data    also delete ~/Library/Application Support/AgentUndo (history and every stored
#                    copy); asks for confirmation
set -eu
cd "$(dirname "$0")/.."

reset_privacy=0
delete_data=0
for argument in "$@"; do
    case "$argument" in
        --reset-privacy) reset_privacy=1 ;;
        --delete-data) delete_data=1 ;;
        *) echo "usage: scripts/dev-uninstall.sh [--reset-privacy] [--delete-data]" >&2; exit 2 ;;
    esac
done

installed="$HOME/Applications/AgentUndo.app"
prefix=$(sed -n 's/^ *BUNDLE_ID_PREFIX: *//p' project.yml)
slug=$(sed -n 's/^ *PRODUCT_SLUG: *//p' project.yml)
app_id="$prefix.$slug"
label="$app_id.agent"

if [ -d "$installed" ]; then
    "$installed/Contents/MacOS/AgentUndo" --unregister-agent || true
    if [ "$reset_privacy" -eq 1 ]; then
        # Needs the bundle still registered with LaunchServices, so before the copy is removed.
        tccutil reset All "$app_id" || true
        tccutil reset All "$label" || true
    fi
elif [ "$reset_privacy" -eq 1 ]; then
    echo "No installed copy: privacy answers can only be reset while it is installed." >&2
fi

# A job left from another build location (or a failed unregister): SIGTERM, so it stops cleanly.
if launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; then
    echo "Booting out launchd job $label"
    launchctl bootout "gui/$(id -u)/$label" || true
fi

if [ -d "$installed" ]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$installed" || true
    rm -rf "$installed"
    echo "Removed $installed"
fi

if [ "$delete_data" -eq 1 ]; then
    data="$HOME/Library/Application Support/AgentUndo"
    if [ -d "$data" ]; then
        du -sh "$data"
        printf 'Delete %s and every stored copy in it? Type "delete" to confirm: ' "$data"
        read -r answer
        if [ "$answer" = "delete" ]; then
            # Stored copies keep their originals' locks (uchg) and ACLs: clear them first.
            chflags -R nouchg,nouappnd "$data" 2>/dev/null || true
            chmod -R -N "$data" 2>/dev/null || true
            chmod -R u+rwX "$data" 2>/dev/null || true
            rm -rf "$data"
            echo "Deleted $data"
        else
            echo "Kept $data"
        fi
    fi
fi
