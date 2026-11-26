#!/bin/bash
# Installs MeetRec: builds it from source and puts it in /Applications.
# curl -fsSL https://raw.githubusercontent.com/tawago/meetrec/main/install.sh | bash
set -euo pipefail
command -v brew >/dev/null || { echo "Homebrew is needed: https://brew.sh"; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Xcode Command Line Tools are needed. Run: xcode-select --install"; exit 1; }
brew list lame >/dev/null 2>&1 || brew install lame
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
git clone --depth 1 https://github.com/tawago/meetrec.git "$dir/meetrec"
make -C "$dir/meetrec" install
echo "MeetRec is installed. Look for the ◉ icon in the menu bar."
