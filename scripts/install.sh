#!/bin/zsh
# 組み立てて /Applications に入れ、起動し直す
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build-app.sh

# 動いていれば終わらせる（終わるときに、アプリの音を元に戻す）
if pgrep -x Otowake >/dev/null; then
    pkill -TERM -x Otowake || true
    for _ in {1..50}; do
        pgrep -x Otowake >/dev/null || break
        sleep 0.2
    done
fi

rm -rf /Applications/Otowake.app
ditto build/Otowake.app /Applications/Otowake.app
open /Applications/Otowake.app
echo "入れました：/Applications/Otowake.app"
