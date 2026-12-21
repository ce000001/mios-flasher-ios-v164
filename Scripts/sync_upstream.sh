#!/usr/bin/env bash
# Auto-sync the iOS port with the latest upstream miosflasher release.
#
# - compares upstream latest release tag with the newest tag in this repo
# - downloads old + new APK, decompiles both with jadx, diffs the protocol layer
# - if only MainActivity constants / copy changed: extracts assets, validates
#   firmware + themes with MiOSFlasherCore, rewrites constants / tests / CI /
#   README, commits, tags and pushes (which makes the build job run)
# - if protocol classes changed: opens an issue and stops without publishing
#
# Env: DRY_RUN=1 -> perform everything except git commit/tag/push (local test)
set -euo pipefail

UPSTREAM="${UPSTREAM:-ampm801031-ux/ninebot-tft-miui-firmware}"
REPO="${GITHUB_REPOSITORY:-xmgzxmgz/mios-flasher-ios}"
DRY_RUN="${DRY_RUN:-0}"
JADX_VER="1.5.1"

out_new_tag() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "new_tag=$1" >> "$GITHUB_OUTPUT" || true; }

latest=$(gh api "repos/$UPSTREAM/releases/latest" --jq .tag_name)
current=$(git tag --sort=-v:refname | head -n1 || true)
echo "upstream latest=$latest current=$current"

if [ -z "$latest" ] || [ "$latest" = "$current" ]; then
  echo "no new upstream release"
  out_new_tag ""
  exit 0
fi
if [ -n "$current" ]; then
  newest=$(printf '%s\n%s\n' "$current" "$latest" | sort -V | tail -n1)
  if [ "$newest" != "$latest" ]; then
    echo "upstream latest ($latest) is not newer than current ($current)"
    out_new_tag ""
    exit 0
  fi
fi
old_tag="${current:-v0.0.0}"
new_tag="$latest"
old_ver="${old_tag#v}"
new_ver="${new_tag#v}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

echo "==> download APKs"
mkdir -p "$work/apk_old" "$work/apk_new"
if [ -n "$current" ]; then
  gh release download "$old_tag" --repo "$UPSTREAM" --pattern 'miosflasher_*.apk' -D "$work/apk_old" --clobber
fi
gh release download "$new_tag" --repo "$UPSTREAM" --pattern 'miosflasher_*.apk' -D "$work/apk_new" --clobber
new_apk=$(ls "$work"/apk_new/*.apk | head -n1)
old_apk=$(ls "$work"/apk_old/*.apk 2>/dev/null | head -n1 || true)

echo "==> fetch release notes"
gh api "repos/$UPSTREAM/releases/tags/$new_tag" --jq .body > "$work/notes.md" || true

echo "==> jadx"
JADX="jadx"
if ! command -v jadx >/dev/null 2>&1; then
  mkdir -p "$work/jadx"
  gh release download "v$JADX_VER" --repo skylot/jadx --pattern "jadx-$JADX_VER.zip" -D "$work/jadx" --clobber
  unzip -q "$work/jadx/jadx-$JADX_VER.zip" -d "$work/jadx/dist"
  JADX="$work/jadx/dist/bin/jadx"
fi
"$JADX" -d "$work/src_new" --no-res "$new_apk" > "$work/jadx_new.log" 2>&1 || true
[ -n "$old_apk" ] && "$JADX" -d "$work/src_old" --no-res "$old_apk" > "$work/jadx_old.log" 2>&1 || true
[ -d "$work/src_new/sources/com/mios/flasher" ] || { echo "decompile failed: no com/mios/flasher in new APK"; tail -20 "$work/jadx_new.log"; exit 1; }

echo "==> protocol layer diff"
mkdir -p "$work/proto_new" "$work/proto_old"
cp "$work/src_new/sources/com/mios/flasher/"*.java "$work/proto_new/"
if [ -d "$work/src_old/sources/com/mios/flasher" ]; then
  cp "$work/src_old/sources/com/mios/flasher/"*.java "$work/proto_old/"
fi
rm -f "$work/proto_new/MainActivity.java" "$work/proto_old/MainActivity.java"
changed=0
if [ -n "$old_apk" ]; then
  if ! diff -rq "$work/proto_old" "$work/proto_new" > "$work/proto.diff" 2>&1; then
    changed=1
  fi
else
  echo "WARN: no previous APK to compare against; skipping protocol diff"
fi

if [ "$changed" = "1" ]; then
  echo "protocol layer changed:"
  cat "$work/proto.diff"
  if [ "$DRY_RUN" != "1" ]; then
    title="[auto-sync] 上游 ${new_tag} 协议层有变化，需人工评估"
    if ! gh issue list --repo "$REPO" --state open --search "in:title 上游 ${new_tag} 协议层" --json number --jq '.[0].number' | grep -q .; then
      body=$(printf '上游发布 `%s`，`com/mios/flasher` 下除 `MainActivity` 外以下文件发生变化，自动同步已中止，未发布新版本。\n\n```\n%s\n```\n\n请人工核对协议差异并按 README 第 7 节移植。' "$new_tag" "$(cat "$work/proto.diff")")
      gh issue create --repo "$REPO" --title "$title" --body "$body" || true
    fi
  fi
  out_new_tag ""
  exit 0
fi

echo "==> extract assets"
mkdir -p "$work/assets_old" "$work/assets_new" App/Resources
unzip -j -o "$new_apk" 'assets/*' -d "$work/assets_new" >/dev/null
[ -n "$old_apk" ] && unzip -j -o "$old_apk" 'assets/*' -d "$work/assets_old" >/dev/null || true
cp "$work/assets_new/"* App/Resources/

new_fw="$(grep -m1 -o -E '[0-9a-f]{64}' <<< "$(grep -m1 'SHA256_MIOS_TFT' "$work/src_new/sources/com/mios/flasher/MainActivity.java")")"
new_fw_size="$(sed -nE 's/.*SIZE_MIOS_TFT = ([0-9]+);.*/\1/p' "$work/src_new/sources/com/mios/flasher/MainActivity.java" | head -n1)"
real_fw_sha=$(shasum -a 256 "$work/assets_new/mios-tft.bin" | awk '{print $1}')
real_fw_size=$(stat -f%z "$work/assets_new/mios-tft.bin" 2>/dev/null || stat -c%s "$work/assets_new/mios-tft.bin")
if [ "$new_fw" != "$real_fw_sha" ] || [ "$new_fw_size" != "$real_fw_size" ]; then
  echo "MainActivity constants (sha=$new_fw size=$new_fw_size) != actual asset (sha=$real_fw_sha size=$real_fw_size)"
  out_new_tag ""
  exit 1
fi
new_stock="$(grep -m1 -o -E '[0-9a-f]{64}' <<< "$(grep -m1 'SHA256_STOCK_ROLLBACK' "$work/src_new/sources/com/mios/flasher/MainActivity.java")")"
real_stock_sha=$(shasum -a 256 "$work/assets_new/Stock_TFT_2.5.15_FullAB_Rollback.bin" | awk '{print $1}')
if [ "$new_stock" != "$real_stock_sha" ]; then
  echo "Stock rollback sha mismatch: MainActivity=$new_stock asset=$real_stock_sha"
  out_new_tag ""
  exit 1
fi

echo "==> validate firmware and themes"
swift build --disable-sandbox --package-path Packages/MiOSFlasherCore --product mios-validate >/dev/null
BIN_DIR="$(swift build --disable-sandbox --package-path Packages/MiOSFlasherCore --show-bin-path)"
theme_args=()
for f in App/Resources/*.ntm; do theme_args+=("$f"); done
"$BIN_DIR/mios-validate" App/Resources/mios-tft.bin "${theme_args[@]}" | tee "$work/validate.txt"

echo "==> apply changes to sources"
python3 Scripts/apply_upstream.py "$work/assets_old" "$work/assets_new" "$old_tag" "$new_tag" "$work/validate.txt" "$work/notes.md"

if [ "$DRY_RUN" = "1" ]; then
  echo "DRY_RUN=1: skipping commit/tag/push"
  out_new_tag ""
  exit 0
fi

echo "==> commit & push"
git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git add -A
git -c commit.gpgsign=false commit -m "sync upstream ${new_tag}: 自动同步内置固件/主题哈希与版本文案（协议层零改动）"
git tag "$new_tag"
git push origin HEAD:main
git push origin "$new_tag"
out_new_tag "$new_tag"
echo "pushed ${new_tag}"
