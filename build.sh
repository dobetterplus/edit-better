#!/bin/zsh
# Builds Edit Better.app into ./build and (with --install) copies it to /Applications.
set -eu
cd "${0:A:h}"
swift build -c release --product EditBetter
swift build -c release --product eb-mcp
APP="build/Edit Better.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Copy beside, then rename, so a running Edit Better keeps its old file until you quit and reopen it.
cp .build/release/EditBetter "$APP/Contents/MacOS/.EditBetter.new" && mv -f "$APP/Contents/MacOS/.EditBetter.new" "$APP/Contents/MacOS/EditBetter"
# The Claude panel's bridge sits next to the app's main program.
cp .build/release/eb-mcp "$APP/Contents/MacOS/.eb-mcp.new" && mv -f "$APP/Contents/MacOS/.eb-mcp.new" "$APP/Contents/MacOS/eb-mcp"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
mkdir -p "$APP/Contents/Resources/Fonts"
cp Resources/Fonts/*.ttf Resources/Fonts/OFL.txt "$APP/Contents/Resources/Fonts/"
# Every bundled title is a self-contained folder with an index.html; MotionAssets holds the icon and animation library.
rm -rf -- "$APP/Contents/Resources/PanelKit"
mkdir -p "$APP/Contents/Resources/PanelKit"
for src in Resources/PanelKit/*(/); do
  [[ -f "$src/index.html" || "${src:t}" == MotionAssets ]] || continue
  rsync -a --exclude '.DS_Store' --exclude 'node_modules' --exclude 'renders' "$src/" "$APP/Contents/Resources/PanelKit/${src:t}/"
done
cp Resources/PanelKit/VENDOR.md "$APP/Contents/Resources/PanelKit/"
# The Claude panel's guide, the starting point for new titles, and the face models.
for res in ClaudePanel MotionTemplate TeethModels; do
  if [[ -d "Resources/$res" ]]; then rm -rf -- "$APP/Contents/Resources/$res"; cp -R "Resources/$res" "$APP/Contents/Resources/$res"; fi
done
# A stable local signature lets macOS remember folder and drive permissions across rebuilds.
# Without one the app is signed ad hoc ("-"), and macOS may ask for those permissions again after each rebuild.
SIGN_ID="${SIGNING_IDENTITY:-Notetaker Local Signing}"
security find-identity -v -p codesigning 2>/dev/null | grep -q "$SIGN_ID" || SIGN_ID="-"
codesign --force --sign "$SIGN_ID" --identifier com.chriscordon.editbetter "$APP"
echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
  rm -rf "/Applications/Edit Better.app"
  cp -R "$APP" "/Applications/Edit Better.app"
  echo "Installed /Applications/Edit Better.app"
fi
