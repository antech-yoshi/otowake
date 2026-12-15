#!/bin/bash
# いまのコミットから組み立てたアプリを、GitHub の Release に上げる。
# アプリは、起動したとき・1日1回・メニューの「アップデートを確認…」で、ここに上げた新しい版を見つけて知らせる。
# このファイルは app-common からの写し（アプリごとの名前は scripts/app.env に書く）。
#
#   ./scripts/release.sh
#   DRY_RUN=1 ./scripts/release.sh   試しに通す：組み立て・確かめ・zip・説明づくりまで行い、Release は作らない
#                                     （コミットしていない変更や、プッシュしていないコミットがあっても、知らせて進める）
#
# 次の順で進める（gh（GitHub CLI）にログインしている必要がある）。
#   1. コミットしていない変更が無く、いまのコミットが GitHub にプッシュ済みかを確かめる
#      （Release を、そのコミットのソースと結び付けるため。足りなければ何もせずに止まる）
#   2. scripts/build-app.sh で組み立てる（版の番号は、いまのコミットの日時。例 20261214.063012）
#   3. 開発用の証明書（Apple Development など）で署名されているかを確かめる
#      （その場かぎりの署名だと、更新のたびに許可が外れ、アプリの更新も署名の違いで止まるため、上げない）
#   4. タグ mac-<版の番号> の Release を作り、zip を付ける。説明には、前の Release からのコミットの1行目を並べる（アプリの知らせに出る）
# 同じ版の Release がもうあれば、何もしない。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/app.env

DRY_RUN="${DRY_RUN:-0}"
# 本番なら止め、試しなら知らせて進める
stop_or_note() {
  if [ "$DRY_RUN" = 1 ]; then echo "（試し）$1"; else echo "$1"; exit 1; fi
}

if [ "$DRY_RUN" != 1 ]; then
  command -v gh >/dev/null || { echo "gh（GitHub CLI）が必要です（brew install gh のあと gh auth login）"; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "gh にログインしていません（gh auth login）"; exit 1; }
fi
if [ -n "$(git status --porcelain)" ]; then
  stop_or_note "コミットしていない変更があります。コミットしてから実行してください。"
fi
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
git fetch --quiet origin
if ! git rev-parse --verify --quiet "origin/$BRANCH" >/dev/null || ! git merge-base --is-ancestor HEAD "origin/$BRANCH"; then
  stop_or_note "いまのコミットが GitHub（origin/$BRANCH）にありません。プッシュしてから実行してください。"
fi

COMMIT="$(git rev-parse HEAD)"
BUILD="$(TZ=UTC git log -1 --date=format-local:%Y%m%d.%H%M%S --format=%cd)"
TAG="mac-$BUILD"
if command -v gh >/dev/null && gh release view "$TAG" >/dev/null 2>&1; then
  echo "この版の Release（$TAG）はもうあります。"
  [ "$DRY_RUN" = 1 ] || exit 0
fi

$BUILD_COMMAND
APP="$APP_BUILD_DIR/$APP_BUNDLE"
INFO="$APP/Contents/Info.plist"
[ "$(plutil -extract CFBundleVersion raw -o - "$INFO")" = "$BUILD" ] || { echo "組み立てたアプリの版の番号が $BUILD ではありません。"; exit 1; }
[ "$(plutil -extract CFBundleIdentifier raw -o - "$INFO")" = "$BUNDLE_ID" ] || { echo "組み立てたアプリのバンドル ID が $BUNDLE_ID ではありません。"; exit 1; }
[ -n "$(plutil -extract AppUpdateRepository raw -o - "$INFO" 2>/dev/null)" ] \
  || { echo "組み立てたアプリに更新先が入っていません（origin が GitHub のリポジトリか確かめてください）。"; exit 1; }
codesign --verify --deep --strict "$APP"
SIGNER="$(codesign -dvv "$APP" 2>&1 || true)"
if ! grep -q -E '^Authority=(Apple Development|Developer ID Application)' <<<"$SIGNER"; then
  echo "開発用の証明書（Apple Development など）で署名されていません。キーチェーンに証明書があるか確かめてください。"
  exit 1
fi

mkdir -p dist
rm -f "dist/$ASSET"
ditto -c -k --keepParent "$APP" "dist/$ASSET"
if ! zipinfo -1 "dist/$ASSET" | awk -v p="$APP_BUNDLE/" 'index($0, p) != 1 { bad = 1 } END { exit bad }'; then
  echo "zip に $APP_BUNDLE のほかのものが入っています。"
  exit 1
fi

git fetch --quiet --tags origin || true
PREVIOUS="$(git tag --list 'mac-*' --sort=-v:refname --merged HEAD | head -n 1)"
if [ -n "$PREVIOUS" ]; then
  NOTES="$(git log --no-merges --format='- %s' "$PREVIOUS..HEAD" | head -n 30)"
else
  NOTES="$(git log --no-merges --format='- %s' -n 5)"
fi
[ -n "$NOTES" ] || NOTES="- $(git log -1 --format=%s)"
WHEN="$(date -r "$(date -j -u -f '%Y%m%d.%H%M%S' "$BUILD" +%s)" '+%Y-%m-%d %H:%M')"
TITLE="$APP_DISPLAY $WHEN（$(git rev-parse --short HEAD)）"

if [ "$DRY_RUN" = 1 ]; then
  echo "（試し）Release は作りません。本番なら次の Release を作ります。"
  echo "  タグ：$TAG（コミット $(git rev-parse --short HEAD)）"
  echo "  題：$TITLE"
  echo "  付けるファイル：dist/$ASSET（$(du -h "dist/$ASSET" | cut -f1 | tr -d ' ')）"
  echo "  説明："
  printf '%s\n' "$NOTES" | sed 's/^/    /'
  exit 0
fi

gh release create "$TAG" "dist/$ASSET" --target "$COMMIT" --title "$TITLE" --notes "$NOTES"
git fetch --quiet origin "refs/tags/$TAG:refs/tags/$TAG" || true
echo "Release $TAG を作りました。$APP_DISPLAY は、起動したとき・1日1回・「アップデートを確認…」でこの版を見つけます。"
