#!/usr/bin/env bash
set -euo pipefail

if [ -z "${ARC_COPIED:-}" ]; then
  tmp=$(mktemp -t ardia-arc-release); cp "$0" "$tmp"; ARC_COPIED=1 exec bash "$tmp" "$@"
fi

export LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8
export PATH="$HOME/.nvm/versions/node/v22.17.1/bin:/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"

FORK=pgirzalsky/ardia
UPSTREAM=mantrakp04/ardia
BRANCH=arc-style-spacing
BUNDLE_ID=com.pgirzalsky.ardia.arc
APP_NAME="Ardia Arc"
FEED="https://github.com/$FORK/releases/latest/download/appcast.xml"
SPARKLE_ACCOUNT=ardia-arc
SIGN_IDENTITY="Apple Development: philipp@pgirzalsky.com (K7B6Z9RDQH)"
PUBLIC_KEY=pwnwmkKBU2ycLqRZE41NGuAfDdhYGjvJcMImQuW7etI=
SOURCE="${ARC_SOURCE:-$HOME/Developer/ardia}"
TREE="${ARC_TREE:-$HOME/Developer/ardia-arc-build}"
STATE="$HOME/Library/Application Support/ardia-arc-build"
KEEP_RELEASES=20
UPDATE_CHECK_SECONDS=3600
export TAG_PATTERN='^v[0-9]'
mkdir -p "$STATE"

force=0 publish=1 sync=1
for a in "$@"; do
  case "$a" in
    --force) force=1 ;;
    --no-publish) publish=0 ;;
    --no-sync) sync=0 ;;
    --help|-h) echo "release.sh [--force] [--no-publish] [--no-sync]"; exit 0 ;;
  esac
done

exec > >(tee -a "$STATE/release.log") 2>&1
echo "== $(date '+%F %T') =="

step=starting
notify() {
  osascript -e "display notification \"$1\" with title \"Ardia Arc\"" >/dev/null 2>&1 || true
}
notify_once() {
  [ "$(cat "$STATE/notified" 2>/dev/null || true)" = "$1" ] && return 0
  echo "$1" > "$STATE/notified"
  notify "$2"
}

lock="$STATE/lock"
if ! mkdir "$lock" 2>/dev/null; then
  pid=$(cat "$lock/pid" 2>/dev/null || true)
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "already running ($pid)"; exit 0; fi
  rm -rf "$lock"; mkdir "$lock"
fi
echo $$ > "$lock/pid"
finish() {
  rc=$?
  rm -rf "$lock"
  if [ "$rc" -ne 0 ]; then
    echo "failed at: $step"
    notify_once "failed:$step" "The update job stopped at: $step. See release.log."
  fi
}
trap finish EXIT

git_source() { git -C "$SOURCE" "$@"; }

prepare_tree() {
  if [ ! -d "$TREE" ]; then git_source worktree add --detach "$TREE" "$1"; fi
  git -C "$TREE" checkout -q --detach "$1"
  git -C "$TREE" clean -fdq -e build-release -e node_modules -e Pods -e build-ardiacore -e Frameworks -e target
}

without_workflows() {
  local idx; idx=$(mktemp -u)
  GIT_INDEX_FILE="$idx" git_source read-tree "$1"
  GIT_INDEX_FILE="$idx" git_source rm -r -q --cached --ignore-unmatch .github/workflows >/dev/null
  GIT_INDEX_FILE="$idx" git_source write-tree
  rm -f "$idx"
}

take_upstream_files() {
  local tree=$1 sha=$2; shift 2
  local idx; idx=$(mktemp -u)
  GIT_INDEX_FILE="$idx" git_source read-tree "$tree"
  for f in "$@"; do
    blob=$(git_source rev-parse "$sha:$f" 2>/dev/null || true)
    [ -n "$blob" ] && GIT_INDEX_FILE="$idx" git_source update-index --add --cacheinfo "100644,$blob,$f"
  done
  GIT_INDEX_FILE="$idx" git_source write-tree
  rm -f "$idx"
}

block() {
  echo "blocked: $2"
  echo "$1 $(git_source rev-parse "origin/$BRANCH")" > "$STATE/blocked"
  notify_once "blocked:$1" "$2"
}

sync_upstream() {
  step="finding the latest upstream release"
  git_source remote get-url upstream >/dev/null 2>&1 || git_source remote add upstream "https://github.com/$UPSTREAM.git"
  tag=$(gh api "repos/$UPSTREAM/releases?per_page=30" --jq '[.[] | select(.draft | not) | select(.prerelease | not) | select(.tag_name | test(env.TAG_PATTERN))][0].tag_name')
  [ -n "$tag" ] || { echo "no upstream release found"; return 0; }
  step="fetching upstream $tag"
  git_source fetch -q --no-tags upstream "+refs/tags/$tag:refs/tags/upstream-$tag"
  tagsha=$(git_source rev-parse "refs/tags/upstream-$tag^{commit}")
  git_source fetch -q origin main "$BRANCH"
  echo "$tag" > "$STATE/upstream-tag"

  step="updating main to $tag"
  if ! git_source merge-base --is-ancestor "$tagsha" origin/main; then
    tree=$(without_workflows "$tagsha")
    merge=$(git_source commit-tree "$tree" -p origin/main -p "$tagsha" -m "Merge upstream $tag into main")
    git_source push -q origin "${merge}:refs/heads/main"
    echo "main now has $tag"
  fi

  if git_source merge-base --is-ancestor "$tagsha" "origin/$BRANCH"; then
    echo "$BRANCH already has $tag"
    rm -f "$STATE/blocked"
    return 0
  fi

  tip=$(git_source rev-parse "origin/$BRANCH")
  if [ "$(cat "$STATE/blocked" 2>/dev/null || true)" = "$tag $tip" ]; then
    echo "$tag is still blocked, waiting for a fix on $BRANCH"
    return 0
  fi

  step="merging $tag into $BRANCH"
  out=$(git_source merge-tree --write-tree --name-only "origin/$BRANCH" "$tagsha" 2>/dev/null) && clean=1 || clean=0
  tree=$(printf '%s\n' "$out" | head -1)
  case "$tree" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]*) ;;
    *) block "$tag" "Could not merge upstream $tag."; return 0 ;;
  esac
  if [ "$clean" = 0 ]; then
    conflicts=$(printf '%s\n' "$out" | awk 'NR>1 && /^$/ {exit} NR>1')
    others=$(printf '%s\n' "$conflicts" | grep -v -E '(^\.github/workflows/|project\.pbxproj$)' || true)
    if [ -n "$others" ]; then
      block "$tag" "Upstream $tag conflicts with your layout in: $(printf '%s' "$others" | head -3 | tr '\n' ' ')"
      return 0
    fi
    theirs=$(printf '%s\n' "$conflicts" | grep -E 'project\.pbxproj$' || true)
    # shellcheck disable=SC2086
    [ -n "$theirs" ] && tree=$(take_upstream_files "$tree" "$tagsha" $theirs)
  fi
  tree=$(without_workflows "$tree")
  merge=$(git_source commit-tree "$tree" -p "origin/$BRANCH" -p "$tagsha" -m "Merge upstream $tag into $BRANCH")

  step="checking that $tag still builds with your layout"
  git_source cat-file -e "$merge"
  prepare_tree "$merge"
  ( cd "$TREE" && pnpm install --frozen-lockfile >/dev/null )
  if ! ( cd "$TREE/apps/browser" && ../../node_modules/.bin/tsc --noEmit ); then
    block "$tag" "Upstream $tag merges but no longer typechecks with your layout."
    return 0
  fi

  step="pushing $tag to $BRANCH"
  git_source push -q origin "${merge}:refs/heads/$BRANCH"
  rm -f "$STATE/blocked"
  echo "$BRANCH now has $tag"
}

[ "$sync" = 1 ] && sync_upstream

step="looking for a new commit on $BRANCH"
git_source fetch -q origin "$BRANCH"
sha=$(git_source rev-parse "origin/$BRANCH")
last=$(cat "$STATE/last-sha" 2>/dev/null || true)
if [ "$force" = 0 ] && [ "$sha" = "$last" ]; then echo "nothing new ($sha)"; rm -f "$STATE/notified"; exit 0; fi
echo "building $sha"

step="checking out $sha"
prepare_tree "$sha"
mkdir -p "$STATE/bin"
cp "$TREE/scripts/arc/release.sh" "$STATE/bin/release.sh.new" && mv "$STATE/bin/release.sh.new" "$STATE/bin/release.sh"
cd "$TREE"

build=$(git rev-list --count HEAD)
version=$(sed -n 's/.*MARKETING_VERSION = "\{0,1\}\([^";]*\).*/\1/p' apps/browser/macos/Ardia.xcodeproj/project.pbxproj | head -1)
echo "version $version build $build"

step="installing dependencies"
pnpm install --frozen-lockfile
step="installing pods"
( cd apps/browser/macos && pod install )

step="building the app"
cd apps/browser
xcodebuild -workspace macos/Ardia.xcworkspace -scheme Ardia-macOS -derivedDataPath build-release \
  -destination 'platform=macOS,arch=arm64' -quiet -configuration Release -xcconfig macos/AdHoc.xcconfig \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" CURRENT_PROJECT_VERSION="$build"

step="packaging the app"
src=build-release/Build/Products/Release/Ardia.app
out="$STATE/dist/$build"; rm -rf "$out"; mkdir -p "$out"
app="$out/$APP_NAME.app"
ditto "$src" "$app"

plist="$app/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$plist"; }
pb "Set :SUFeedURL $FEED"
pb "Set :SUPublicEDKey $PUBLIC_KEY"
pb "Set :CFBundleIdentifier $BUNDLE_ID"
pb "Set :CFBundleVersion $build"
pb "Set :SUScheduledCheckInterval $UPDATE_CHECK_SECONDS" 2>/dev/null || pb "Add :SUScheduledCheckInterval integer $UPDATE_CHECK_SECONDS"
pb "Set :SUAutomaticallyUpdate true" 2>/dev/null || pb "Add :SUAutomaticallyUpdate bool true"
pb "Add :CFBundleDisplayName string $APP_NAME" 2>/dev/null || pb "Set :CFBundleDisplayName $APP_NAME"
cp "$TREE/scripts/arc/AppIcon.icns" "$app/Contents/Resources/AppIcon.icns"
pb "Delete :CFBundleIconName" 2>/dev/null || true
pb "Set :CFBundleIconFile AppIcon"
codesign --force --deep --sign "$SIGN_IDENTITY" "$app"
codesign --verify --deep --strict "$app"

step="signing the update"
zip="$out/Ardia-Arc-$build.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
sign=$("$TREE/apps/browser/macos/Pods/Sparkle/bin/sign_update" --account "$SPARKLE_ACCOUNT" "$zip")
echo "signed: $sign"
minos=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist" 2>/dev/null || echo 13.0)
tag="arc-$build"
cat > "$out/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$APP_NAME</title>
    <item>
      <title>$APP_NAME $version ($build)</title>
      <pubDate>$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')</pubDate>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$minos</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/$FORK/releases/download/$tag/Ardia-Arc-$build.zip" type="application/octet-stream" $sign/>
    </item>
  </channel>
</rss>
XML

if [ "$publish" = 0 ]; then echo "built, not published: $out"; exit 0; fi
step="publishing the update"
upstream_tag=$(cat "$STATE/upstream-tag" 2>/dev/null || echo unknown)
gh release create "$tag" "$zip" "$out/appcast.xml" --repo "$FORK" --target "$sha" --latest \
  --title "$APP_NAME $version ($build)" \
  --notes "Built from \`$BRANCH\` at $sha, on upstream $upstream_tag. Installed copies pick this up through Sparkle."
echo "$sha" > "$STATE/last-sha"
echo "published $tag"

step="removing old releases"
gh release list --repo "$FORK" --limit 200 --json tagName --jq '.[].tagName | select(startswith("arc-"))' \
  | tail -n +$((KEEP_RELEASES + 1)) \
  | while read -r old; do gh release delete "$old" --repo "$FORK" --cleanup-tag --yes || true; done
find "$STATE/dist" -mindepth 1 -maxdepth 1 -type d | sort -r | tail -n +4 | while read -r d; do rm -rf "$d"; done
rm -f "$STATE/notified"
