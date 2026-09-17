#!/bin/zsh
# Launch the most recently built Anything Machine app from Xcode's DerivedData.

APP=$(find "$HOME/Library/Developer/Xcode/DerivedData" -name "Anything Machine.app" -type d 2>/dev/null | head -1)

if [ -z "$APP" ]; then
  echo "No built product found. Open the project in Xcode and build it first (⌘B)."
  exit 1
fi

echo "Launching $APP"
open "$APP"
