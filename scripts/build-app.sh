#!/bin/zsh
# アプリを組み立てる（build/Otowake.app）
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product Otowake

APP=build/Otowake.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/ja.lproj"
cp .build/release/Otowake "$APP/Contents/MacOS/Otowake"
cp Resources/Info.plist "$APP/Contents/Info.plist"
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
echo "できました：$APP"
