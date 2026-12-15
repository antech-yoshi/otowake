# 組み立てるときに Info.plist へ入れる値を決める（scripts/build-app.sh から source する）。
# このファイルは app-common からの写し。直すときは app-common の側を直してから、scripts/copy-to.sh で各アプリへ写す。
#
#   APP_BUILD       版の番号＝いまのコミットの日時（UTC、例 20261214.063012）。同じコミットから作れば、どの Mac でも同じ番号になる。
#                   アプリの「アップデートを確認…」は、これより後のコミットから作った版だけを新しい版として扱う
#   APP_COMMIT      コミットの短い番号（コミットしていない変更を含むときは、末尾に + を付ける）
#   APP_REPOSITORY  新しい版を探しに行く GitHub のリポジトリ（origin の URL から。GitHub でなければ空で、新しい版は探さない）
#
#   app_stamp_info <Info.plist>   上の3つを Info.plist に書き込む（CFBundleVersion・AppGitCommit・AppUpdateRepository）

APP_BUILD="$(TZ=UTC git log -1 --date=format-local:%Y%m%d.%H%M%S --format=%cd 2>/dev/null || true)"
[ -n "$APP_BUILD" ] || APP_BUILD="$(TZ=UTC date +%Y%m%d.%H%M%S)"
APP_COMMIT="$(git rev-parse --short HEAD 2>/dev/null || true)"
if [ -n "$APP_COMMIT" ] && [ -n "$(git status --porcelain 2>/dev/null)" ]; then APP_COMMIT="$APP_COMMIT+"; fi
_app_remote="$(git remote get-url origin 2>/dev/null || true)"
APP_REPOSITORY="$(printf '%s' "$_app_remote" | sed -E -e 's#^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)##' -e 's#\.git$##')"
if [[ "$_app_remote" != *github.com* || ! "$APP_REPOSITORY" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then APP_REPOSITORY=""; fi
unset _app_remote

app_stamp_info() {
  plutil -replace CFBundleVersion -string "$APP_BUILD" "$1"
  plutil -replace AppGitCommit -string "$APP_COMMIT" "$1"
  plutil -replace AppUpdateRepository -string "$APP_REPOSITORY" "$1"
}
