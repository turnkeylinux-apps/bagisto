#!/bin/bash
set -Eeuo pipefail
umask 077

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
updater="$repo_root/overlay/usr/local/sbin/bagisto-update"
fixture=$(mktemp -d /tmp/bagisto-update-fixture.XXXXXXXX)

cleanup() {
    case "$fixture" in
        /tmp/bagisto-update-fixture.*) rm -rf -- "$fixture" ;;
        *) printf 'refusing to remove unexpected fixture path: %s\n' "$fixture" >&2 ;;
    esac
}
trap cleanup EXIT

line_number() {
    local pattern=$1

    grep -nF -- "$pattern" "$updater" | cut -d: -f1
}

maintenance_line=$(line_number '/usr/local/bin/turnkey-artisan down --retry=60')
worker_stop_line=$(line_number 'systemctl stop bagisto-queue.service bagisto-scheduler.timer')
upload_sync_line=$(line_number 'cp --archive "$current/storage/app/public/." "$stage/storage/app/public/"')
relative_link_line=$(line_number 'php artisan storage:link --relative --force')
activate_line=$(line_number 'mv "$stage" "$current"')

test "$(printf '%s\n' "$upload_sync_line" | wc -l)" -eq 1
test "$maintenance_line" -lt "$worker_stop_line"
test "$worker_stop_line" -lt "$upload_sync_line"
test "$upload_sync_line" -lt "$relative_link_line"
test "$relative_link_line" -lt "$activate_line"

current="$fixture/bagisto"
stage="$fixture/.bagisto-update.stage"
previous="$fixture/bagisto.previous"
mkdir -p "$current/storage/app/public" "$stage/storage/app/public" \
    "$stage/public"

# This upload arrives after dependency staging but before maintenance begins.
printf 'upload-created-during-staging\n' \
    >"$current/storage/app/public/sentinel.txt"

# Model the updater's final synchronized snapshot and staged activation.
cp --archive "$current/storage/app/public/." "$stage/storage/app/public/"
ln -s ../storage/app/public "$stage/public/storage"
mv "$current" "$previous"
mv "$stage" "$current"

test -L "$current/public/storage"
test "$(readlink "$current/public/storage")" = ../storage/app/public
test "$(realpath "$current/public/storage")" = \
    "$current/storage/app/public"
grep -Fxq upload-created-during-staging \
    "$current/public/storage/sentinel.txt"

printf 'bagisto updater fixture: PASS\n'
