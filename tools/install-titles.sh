#!/bin/zsh -f
# Installs the title renderer (HyperFrames 0.8.123) into an Edit Better Library, exactly where the app looks:
#   <Library>/Tools/hyperframes-0.8.123/   (node_modules, package.json, package-lock.json)
#   <Library>/Tools/hyperframes-0.8.123/home/.cache/hyperframes/chrome/...   (its own chrome-headless-shell)
# Usage: install-titles.sh "<path to your Edit Better Library>"
# Safe to rerun: a complete install is left alone; a partial one is finished.
# Uses free npm and Google-Chrome-for-Testing downloads only (about 250 MB).
set -eu

VERSION="0.8.123"
GSAP_VERSION="3.14.2"
HERE="${0:A:h}"

fail() { print -u2 -- "\nERROR: $1"; exit 1; }

[[ $# -eq 1 && -n "$1" ]] || fail 'Usage: install-titles.sh "<path to your Edit Better Library>"'
LIBRARY="$1"
[[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]] || fail "Edit Better's title renderer needs a Mac with Apple silicon (M1 or newer)."

# ---- Node (22 or newer; Edit Better looks at the EditBetterNodePath preference, default /opt/homebrew/opt/node@25/bin/node)
NODE="${EDITBETTER_NODE:-/opt/homebrew/opt/node@25/bin/node}"
if [[ ! -x "$NODE" ]]; then
  print -u2 "Node isn't at $NODE."
  if [[ -x /opt/homebrew/bin/brew ]]; then
    print -u2 "Fix: run   brew install node@25   then rerun this script."
  else
    print -u2 "Fix: install Homebrew from https://brew.sh, then run   brew install node@25   and rerun this script."
  fi
  print -u2 "(Already have Node 22 or newer somewhere else? Run again with  EDITBETTER_NODE=/full/path/to/node  in front, then set Edit Better's EditBetterNodePath preference to that same path.)"
  exit 1
fi
NODE_MAJOR="$("$NODE" -p 'process.versions.node.split(".")[0]')"
(( NODE_MAJOR >= 22 )) || fail "Node at $NODE is version $("$NODE" -v); HyperFrames needs 22 or newer."
NPM="${NODE:h}/npm"
[[ -x "$NPM" ]] || fail "npm isn't next to Node ($NPM). Reinstall Node with Homebrew."

# ---- ffmpeg and ffprobe (Homebrew's, at the path Edit Better checks)
for tool in ffmpeg ffprobe; do
  [[ -x "/opt/homebrew/opt/ffmpeg/bin/$tool" ]] || fail "$tool isn't at /opt/homebrew/opt/ffmpeg/bin/$tool. Fix: run   brew install ffmpeg   then rerun this script."
done

# ---- Library and install folder
mkdir -p "$LIBRARY/Tools"
LIBRARY="${LIBRARY:A}"
INSTALL="$LIBRARY/Tools/hyperframes-$VERSION"
CLI="$INSTALL/node_modules/hyperframes/bin/hyperframes.mjs"
mkdir -p "$INSTALL/home"
chmod 700 "$INSTALL/home"

# Telemetry and update checks off, for this script and for the HyperFrames commands it runs.
export HYPERFRAMES_NO_TELEMETRY=1 HYPERFRAMES_NO_UPDATE_CHECK=1 NO_UPDATE_NOTIFIER=1 DO_NOT_TRACK=1 NEXT_TELEMETRY_DISABLED=1

# Same test Edit Better uses: package.json pins the version, the lockfile lists it, the installed package says it, the CLI is there.
complete() {
  [[ -f "$CLI" ]] || return 1
  "$NODE" -e '
    const fs=require("fs"), v=process.argv[1], d=process.argv[2];
    const j=p=>JSON.parse(fs.readFileSync(d+"/"+p,"utf8"));
    const ok=j("package.json").dependencies.hyperframes===v
      && j("node_modules/hyperframes/package.json").version===v
      && j("package-lock.json").packages["node_modules/hyperframes"].version===v;
    process.exit(ok?0:1)' "$VERSION" "$INSTALL" 2>/dev/null
}

if complete; then
  print "HyperFrames $VERSION is already installed in this library."
else
  print "Installing HyperFrames $VERSION (this downloads about 100 MB from npm)..."
  cat > "$INSTALL/package.json" <<JSON
{
  "name": "editbetter-hyperframes-$VERSION",
  "private": true,
  "description": "Edit Better pinned HyperFrames install. Installed once with network; renders never download.",
  "dependencies": {
    "gsap": "$GSAP_VERSION",
    "hyperframes": "$VERSION"
  }
}
JSON
  # A lockfile shipped beside this script makes the install exactly reproducible.
  if [[ -f "$HERE/hyperframes-$VERSION.package-lock.json" ]]; then
    cp "$HERE/hyperframes-$VERSION.package-lock.json" "$INSTALL/package-lock.json"
    ( cd "$INSTALL" && PATH="${NODE:h}:/usr/bin:/bin" "$NPM" ci --no-audit --no-fund )
  else
    ( cd "$INSTALL" && PATH="${NODE:h}:/usr/bin:/bin" "$NPM" install --save-exact --no-audit --no-fund )
  fi
  complete || fail "npm finished but the install isn't complete in $INSTALL. Delete that folder and rerun."
fi

# ---- Chrome: HyperFrames downloads its own chrome-headless-shell under HOME; Edit Better runs with HOME = <install>/home.
CHROME_ROOT="$INSTALL/home/.cache/hyperframes/chrome/chrome-headless-shell"
find_chrome() { find "$CHROME_ROOT" -type f -name chrome-headless-shell -perm -u+x -path '*chrome-headless-shell-mac-arm64/*' 2>/dev/null | sort | tail -1; }
CHROME="$(find_chrome)"
if [[ -z "$CHROME" ]]; then
  print "Downloading HyperFrames' own Chrome (about 150 MB)..."
  ( cd "$INSTALL" && HOME="$INSTALL/home" "$NODE" "$CLI" browser ensure ) || fail "The Chrome download failed. Check your internet connection and rerun."
  CHROME="$(find_chrome)"
fi
[[ -n "$CHROME" && -x "$CHROME" ]] || fail "Chrome isn't where Edit Better expects it under $CHROME_ROOT."

print ""
print "Titles are ready."
print "  HyperFrames: $CLI"
print "  Chrome:      $CHROME"
print "  Node:        $NODE (Edit Better's default; set the EditBetterNodePath preference if yours lives elsewhere)"
