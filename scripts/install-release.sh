#!/bin/bash
# GitHub の Release のアプリ（zip）を確かめてから、/Applications に入れて起動する。
# 新しい Mac に初めて入れるときや、アプリの中から更新できない古い版を入れ替えるときに使う。
# このリポジトリを取ってきた（git clone した）Mac で実行する（gh は要らない）。
# このファイルは app-common からの写し（アプリごとの名前は scripts/app.env に書く）。
#
#   ./scripts/install-release.sh           いちばん新しい Release から入れる
#   ./scripts/install-release.sh <zip>     手元の zip（Release に付けた zip）から入れる
#
# 入れたあとの更新は、アプリの「アップデートを確認…」（起動したとき・1日1回も自分で確かめる）でできる。
# curl で取ってくるので、ブラウザで落としたときのような「開発元を確認できません」の確認は出ない。
#
# 確かめること：zip の中がアプリだけ・バンドル ID・署名が壊れていない・開発用の証明書の署名。
# すでに入っているアプリと署名の要件（同じ証明書・同じバンドル ID）が違えば止める
# （FORCE=1 を付けると入れ替える。そのときは、アクセシビリティなどの許可をやり直すことがある）。
#
# 試すとき用：INSTALL_DIR（入れる先。ふだんは /Applications）・BACKUP_DIR（前の版を残す先）・OPEN=0（入れたあと起動しない）
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/app.env

DEST="${INSTALL_DIR:-/Applications}/$APP_BUNDLE"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [ $# -ge 1 ]; then
  ZIP="$1"
  [ -f "$ZIP" ] || { echo "$ZIP がありません。"; exit 1; }
else
  source scripts/app-version.sh
  [ -n "$APP_REPOSITORY" ] || { echo "origin が GitHub のリポジトリではないため、Release の場所が分かりません。"; exit 1; }
  URL="https://github.com/$APP_REPOSITORY/releases/latest/download/$ASSET"
  echo "取ってきます：$URL"
  curl -fL --retry 2 --progress-bar -o "$WORK/$ASSET" "$URL"
  ZIP="$WORK/$ASSET"
fi

# どの項目も「<アプリ>.app/」で始まり、「..」を含まないか
if ! zipinfo -1 "$ZIP" | awk -v p="$APP_BUNDLE/" 'index($0, p) != 1 || $0 ~ /(^|\/)\.\.(\/|$)/ { bad = 1 } END { exit bad }'; then
  echo "zip の中に、$APP_BUNDLE のほかのものが入っています。入れずに止めます。"
  exit 1
fi
mkdir "$WORK/x"
ditto -x -k --noqtn "$ZIP" "$WORK/x"
NEW="$WORK/x/$APP_BUNDLE"
[ "$(plutil -extract CFBundleIdentifier raw -o - "$NEW/Contents/Info.plist")" = "$BUNDLE_ID" ] \
  || { echo "zip のアプリが $APP_DISPLAY（$BUNDLE_ID）ではありません。"; exit 1; }
codesign --verify --deep --strict "$NEW" || { echo "zip のアプリの署名が壊れています。"; exit 1; }
SIGNER="$(codesign -dvv "$NEW" 2>&1 || true)"
grep -q -E '^Authority=(Apple Development|Developer ID Application)' <<<"$SIGNER" \
  || { echo "zip のアプリが、開発用の証明書で署名されていません。"; exit 1; }
VERSION="$(plutil -extract CFBundleVersion raw -o - "$NEW/Contents/Info.plist")"

if [ -d "$DEST" ]; then
  # その場かぎりの署名のアプリは「# designated => cdhash …」と出る（そのアプリにしか合わない要件）
  REQUIREMENT="$(codesign -d -r- "$DEST" 2>&1 | sed -n -E 's/^(# )?designated => //p')"
  if [ -n "$REQUIREMENT" ] && ! codesign --verify -R="$REQUIREMENT" "$NEW" 2>/dev/null; then
    if [ "${FORCE:-}" != 1 ]; then
      echo "入っている $APP_BUNDLE と署名が違います（作った証明書が違うか、その場かぎりの署名で入れたもの）。"
      echo "入れ替えるなら FORCE=1 を付けて実行してください（アクセシビリティなどの許可をやり直すことがあります）。"
      exit 1
    fi
    echo "署名の違う $APP_BUNDLE を入れ替えます（FORCE=1）。"
  fi
  OLD_VERSION="$(plutil -extract CFBundleVersion raw -o - "$DEST/Contents/Info.plist" 2>/dev/null || echo '?')"
  # 前の版を zip で1つだけ残す（アプリの中から更新したときと同じ場所）
  BACKUP_DIR="${BACKUP_DIR:-$HOME/Library/Application Support/$SUPPORT_FOLDER}"
  mkdir -p "$BACKUP_DIR"
  ditto -c -k --keepParent "$DEST" "$BACKUP_DIR/${ASSET%.zip}-previous.zip"
  echo "入っている版 $OLD_VERSION を $BACKUP_DIR/${ASSET%.zip}-previous.zip に残しました。"
fi

# 入れる先のアプリが動いていれば終わらせる（終わるときに後始末をするアプリもあるので、TERM で頼んで待つ）
RUNNING="$DEST/Contents/MacOS/$EXECUTABLE"
if pgrep -f "^$RUNNING" >/dev/null; then
  pkill -TERM -f "^$RUNNING" || true
  for _ in $(seq 1 75); do pgrep -f "^$RUNNING" >/dev/null || break; sleep 0.2; done
  if pgrep -f "^$RUNNING" >/dev/null; then echo "$APP_DISPLAY が終わりません。終わらせてから、もう一度実行してください。"; exit 1; fi
fi

rm -rf "$DEST"
ditto "$NEW" "$DEST"
if [ "${OPEN:-1}" = 0 ]; then
  echo "$DEST（版 $VERSION）を入れました。"
else
  open "$DEST"
  echo "$DEST（版 $VERSION）を入れて起動しました。"
fi
