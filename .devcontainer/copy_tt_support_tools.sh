#! /bin/sh

set -eu

source_dir=/ttsetup/tt-support-tools
source_rev=$(git -C "$source_dir" rev-parse HEAD)

if [ -e tt ]; then
    local_rev=$(git -c "safe.directory=$(pwd)/tt" -C tt rev-parse HEAD 2>/dev/null || true)
    local_changes=$(git -c "safe.directory=$(pwd)/tt" -C tt status --porcelain 2>/dev/null || true)
    if [ "$local_rev" = "$source_rev" ] && [ -z "$local_changes" ]; then
        exit 0
    fi

    mkdir -p runs/tt-backups
    backup="runs/tt-backups/tt-$(date +%Y%m%dT%H%M%S)-$$"
    mv tt "$backup"
    echo "Saved outdated tt-support-tools at $backup"
fi

cp -R "$source_dir" tt
echo "Installed tt-support-tools $source_rev"
