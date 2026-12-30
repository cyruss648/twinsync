#!/bin/bash
# Produce only the integration files. Never touch a browser profile.
set -euo pipefail
if [[ $# != 1 || -z "$1" ]]; then
    echo "Usage: Extensions/build.sh <output-directory>" >&2
    exit 2
fi

src="$(cd "$(dirname "$0")" && pwd -P)"
checker="$src/../Scripts/extension_versions.py"
python3 -I -B "$checker" check
mkdir -p "$1"
dest="$(cd "$1" && pwd -P)"
if [[ "$dest" == "$src" || "$dest" == "/" ]]; then
    echo "Choose a dedicated output directory." >&2
    exit 2
fi
common=(background.js bridge.js bookmarks.js fill.js popup.html popup.css popup.js icon16.png icon32.png icon48.png icon128.png)
for side in chrome zen; do
    mkdir -p "$dest/$side"
    for file in "${common[@]}"; do
        install -m 0644 "$src/shared/$file" "$dest/$side/$file"
    done
    install -m 0644 "$src/$side/manifest.json" "$dest/$side/manifest.json"
done
install -m 0644 "$src/versions.json" "$dest/versions.json"
python3 -I -B "$checker" check --bundle "$dest"
