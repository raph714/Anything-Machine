#!/bin/zsh
# Written by Anything Machine, which recognized an Xcode app in the build folder.
# It runs with the build folder as its working directory, so it starts there.
set -e
APP=$(find "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 5 -type d -name "*.app" -path "*/Build/Products/*" 2>/dev/null \
  | grep -iF "Anything Machine" \
  | while read -r candidate; do echo "$(stat -f '%m' "$candidate") $candidate"; done \
  | sort -rn | head -1 | cut -d' ' -f2-)
if [ -z "$APP" ]; then
  echo "No built app found. Build the Xcode project first."
  exit 1
fi
echo "Opening $APP"
open "$APP"