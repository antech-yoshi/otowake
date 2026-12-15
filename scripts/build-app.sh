#!/bin/bash
# アプリを組み立てる（build/Otowake.app）
# 版の番号は、いまのコミットの日時（UTC、例 20261214.063012）にし、更新を探しに行く GitHub のリポジトリを
# origin の URL から入れる（scripts/app-version.sh）。GitHub の Release に上げるときは scripts/release.sh を使う。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/app-version.sh

swift build -c release --product Otowake

APP=build/Otowake.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/ja.lproj"
cp .build/release/Otowake "$APP/Contents/MacOS/Otowake"
cp Resources/Info.plist "$APP/Contents/Info.plist"
app_stamp_info "$APP/Contents/Info.plist"
cp Resources/ja.lproj/InfoPlist.strings "$APP/Contents/Resources/ja.lproj/InfoPlist.strings"

# 「システムオーディオ録音」の許可は署名にひもづく。その場かぎりの署名だと、
# 組み立て直すたびに許可が外れるので、手元の Apple Development の証明書で署名する
IDENTITY="${OTOWAKE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)}"
if [[ -n "$IDENTITY" ]]; then
    codesign --force --timestamp=none --sign "$IDENTITY" "$APP"
    echo "署名：$IDENTITY"
else
    codesign --force --sign - "$APP"
    echo "注意：Apple Development の証明書が見つからないので、その場かぎりの署名にしました（組み立て直すと許可をやり直すことになります）"
fi
echo "できました：$APP（版 $APP_BUILD${APP_COMMIT:+、コミット $APP_COMMIT}）"
[ -n "$APP_REPOSITORY" ] || echo "（origin が GitHub ではないため、このアプリは新しい版を探しません）"
