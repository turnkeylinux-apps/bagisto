#!/bin/bash
set -Eeuo pipefail
umask 077

app_password=${TKL_TEST_APP_PASS:?TKL_TEST_APP_PASS is required}
db_password=${TKL_TEST_DB_PASS:?TKL_TEST_DB_PASS is required}
base=https://127.0.0.1
old_version=2.4.9
old_tag=v2.4.9
old_commit=5477f7037627c27224b0341943baba8720a0344f
old_sha=21e167310282df023bee122c880df73e3bb9c45fd61eee08b4f5adcc29437912
new_version=2.4.10
new_sha=69340e294f7a8408d6380105b306204ffb3be8dc98cb274646aef67a7cce006c
probe_db=bagisto_upgrade_probe
probe_user=bagisto
archive=$(mktemp /var/tmp/bagisto-v2.4.9.XXXXXXXX.tar.gz)
stage=$(mktemp -d /var/www/.bagisto-v2.4.9.XXXXXXXX)
accepted=/var/www/bagisto.accepted-v2.4.10
cookie=$(mktemp /tmp/tkl-bagisto-upgrade-cookie.XXXXXXXX)
page=$(mktemp /tmp/tkl-bagisto-upgrade-page.XXXXXXXX)
response=$(mktemp /tmp/tkl-bagisto-upgrade-response.XXXXXXXX)
update_log=$(mktemp /tmp/tkl-bagisto-upgrade-log.XXXXXXXX)
queue_marker=/tmp/tkl-bagisto-upgrade-queue.$$
psysh_config=$(mktemp -d /tmp/tkl-bagisto-upgrade-psysh.XXXXXXXX)
job_file=/var/www/bagisto/app/Jobs/TklUpgradeProbe.php

report_error() {
    printf 'upgrade_test_failure line=%s status=%s command=%q\n' \
        "$1" "$2" "$3" >&2
    if [[ -s $update_log ]]; then
        printf '%s\n' '--- bagisto-update output ---' >&2
        cat "$update_log" >&2
    fi
    exit "$2"
}
trap 'report_error "$LINENO" "$?" "$BASH_COMMAND"' ERR

csrf_token() {
    python3 - "$1" <<'PYTHON'
import re
import sys

page = open(sys.argv[1], encoding="utf-8").read()
match = re.search(r'name="_token"[^>]*value="([^"]+)"', page)
assert match, "Bagisto page did not contain a CSRF token"
print(match.group(1))
PYTHON
}

set_env() {
    local file=$1 key=$2 value=$3

    if grep -q "^${key}=" "$file"; then
        sed -i "s|^${key}=.*|${key}=${value}|" "$file"
    else
        printf '%s=%s\n' "$key" "$value" >>"$file"
    fi
}

login_admin() {
    local login_url=$base/admin/login csrf

    : >"$cookie"
    curl --insecure --fail --silent --show-error \
        --cookie-jar "$cookie" "$login_url" >"$page"
    csrf=$(csrf_token "$page")
    curl --insecure --fail --silent --show-error --location \
        --cookie "$cookie" --cookie-jar "$cookie" \
        --referer "$login_url" \
        --data-urlencode "_token=$csrf" \
        --data-urlencode 'email=admin@example.invalid' \
        --data-urlencode "password=$app_password" \
        "$login_url" >"$page"
    grep -qi 'Dashboard' "$page"
}

curl --fail --location --silent --show-error \
    --output "$archive" \
    "https://codeload.github.com/bagisto/bagisto/tar.gz/refs/tags/$old_tag"
echo "$old_sha  $archive" | sha256sum --check --strict
tar --extract --gzip --file "$archive" --directory "$stage" \
    --strip-components=1
grep -Fq "BAGISTO_VERSION = '$old_version'" \
    "$stage/packages/Webkul/Core/src/Core.php"

cp "$stage/.env.example" "$stage/.env"
set_env "$stage/.env" APP_ENV local
set_env "$stage/.env" APP_URL https://localhost
set_env "$stage/.env" APP_DEBUG false
set_env "$stage/.env" DB_CONNECTION mariadb
set_env "$stage/.env" DB_HOST localhost
set_env "$stage/.env" DB_PORT 3306
set_env "$stage/.env" DB_DATABASE "$probe_db"
set_env "$stage/.env" DB_USERNAME "$probe_user"
set_env "$stage/.env" DB_PASSWORD "$(sed -n 's/^DB_PASSWORD=//p' /var/www/bagisto/.env)"
set_env "$stage/.env" SESSION_DRIVER database
set_env "$stage/.env" QUEUE_CONNECTION database
set_env "$stage/.env" CACHE_STORE file
set_env "$stage/.env" MAIL_MAILER sendmail
set_env "$stage/.env" ADMIN_MAIL_ADDRESS admin@example.invalid
set_env "$stage/.env" CONTACT_MAIL_ADDRESS admin@example.invalid

mariadb --batch --user=root --password="$db_password" --execute \
    "CREATE DATABASE $probe_db CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; GRANT ALL PRIVILEGES ON $probe_db.* TO '$probe_user'@'localhost'; FLUSH PRIVILEGES;"
chown -R www-data:www-data "$stage"
runuser www-data -s /bin/bash -c \
    "cd $(printf '%q' "$stage"); COMPOSER_HOME=/tmp/tkl-bagisto-v249-composer composer install --no-dev --prefer-dist --no-interaction --no-progress --optimize-autoloader"
runuser www-data -s /bin/bash -c \
    "cd $(printf '%q' "$stage"); php artisan bagisto:install --no-interaction"
set_env "$stage/.env" APP_ENV production
runuser www-data -s /bin/bash -c \
    "cd $(printf '%q' "$stage"); php artisan optimize:clear"

admin_hash=$(php -r 'echo password_hash($argv[1], PASSWORD_BCRYPT);' "$app_password")
mariadb --batch --user=root --password="$db_password" --execute \
    "UPDATE $probe_db.admins SET email='admin@example.invalid', password='$admin_hash' WHERE id=1;"

systemctl stop bagisto-queue.service bagisto-scheduler.timer
mv /var/www/bagisto "$accepted"
mv "$stage" /var/www/bagisto
runuser www-data -s /bin/bash -c \
    'cd /var/www/bagisto; php artisan storage:link --force'
systemctl restart apache2.service
systemctl start bagisto-scheduler.timer bagisto-queue.service

test "$(turnkey-artisan bagisto:version | tr -d '\r' | tail -n 1)" = "$old_tag"
curl --insecure --fail --silent --show-error "$base/up" >"$page"
grep -Fq 'Application up' "$page"
login_admin

products_url=$base/admin/catalog/products
curl --insecure --fail --silent --show-error \
    --cookie "$cookie" --cookie-jar "$cookie" "$products_url" >"$page"
csrf=$(csrf_token "$page")
family_id=$(mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    "SELECT id FROM $probe_db.attribute_families ORDER BY id LIMIT 1")
sku="tkl-upgrade-$RANDOM-$$"
curl --insecure --fail --silent --show-error \
    --cookie "$cookie" --cookie-jar "$cookie" \
    --referer "$products_url" \
    --header 'Accept: application/json' \
    --header 'X-Requested-With: XMLHttpRequest' \
    --data-urlencode "_token=$csrf" \
    --data-urlencode 'type=simple' \
    --data-urlencode "attribute_family_id=$family_id" \
    --data-urlencode "sku=$sku" \
    "$base/admin/catalog/products/create" >"$response"
product_url=$(python3 - "$response" <<'PYTHON'
import json
import sys

payload = json.load(open(sys.argv[1], encoding="utf-8"))
print(payload["data"]["redirect_url"])
PYTHON
)
curl --insecure --fail --silent --show-error \
    --cookie "$cookie" "$product_url" >"$page"
grep -Fq "$sku" "$page"
product_id=$(mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    "SELECT id FROM $probe_db.products WHERE sku='$sku'")
test -n "$product_id"

install -d --owner=www-data --group=www-data \
    /var/www/bagisto/storage/app/public/tkl-upgrade
printf 'pre-existing-upload\n' \
    >/var/www/bagisto/storage/app/public/tkl-upgrade/pre-existing.txt
chown www-data:www-data \
    /var/www/bagisto/storage/app/public/tkl-upgrade/pre-existing.txt
curl --insecure --fail --silent --show-error \
    "$base/storage/tkl-upgrade/pre-existing.txt" | grep -Fxq pre-existing-upload

bagisto-update "$new_version" "$new_sha" >"$update_log" 2>&1 &
updater_pid=$!
stage_seen=false
for _attempt in $(seq 1 300); do
    if find /var/www -maxdepth 1 -type d -name '.bagisto-update.*' \
            -print -quit | grep -q .; then
        stage_seen=true
        break
    fi
    kill -0 "$updater_pid" 2>/dev/null || break
    sleep 0.1
done
test "$stage_seen" = true
printf 'late-upload\n' \
    >/var/www/bagisto/storage/app/public/tkl-upgrade/late.txt
chown www-data:www-data \
    /var/www/bagisto/storage/app/public/tkl-upgrade/late.txt
if ! wait "$updater_pid"; then
    cat "$update_log" >&2
    exit 1
fi
cat "$update_log"

test "$(turnkey-artisan bagisto:version | tr -d '\r' | tail -n 1)" = v2.4.10
# shellcheck disable=SC1091
. /usr/local/share/bagisto-release
test "$BAGISTO_VERSION" = 2.4.10
test "$BAGISTO_TAG" = v2.4.10
test "$BAGISTO_SOURCE_SHA256" = "$new_sha"
systemctl --quiet is-active apache2.service mariadb.service \
    bagisto-queue.service bagisto-scheduler.timer
curl --insecure --fail --silent --show-error "$base/up" >"$page"
grep -Fq 'Application up' "$page"
login_admin
curl --insecure --fail --silent --show-error \
    --cookie "$cookie" "$base/admin/catalog/products/edit/$product_id" >"$page"
grep -Fq "$sku" "$page"
mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    "SELECT sku FROM $probe_db.products WHERE id=$product_id" | grep -Fxq "$sku"
curl --insecure --fail --silent --show-error \
    "$base/storage/tkl-upgrade/pre-existing.txt" | grep -Fxq pre-existing-upload
curl --insecure --fail --silent --show-error \
    "$base/storage/tkl-upgrade/late.txt" | grep -Fxq late-upload
test -L /var/www/bagisto/public/storage
case $(readlink /var/www/bagisto/public/storage) in
    /*) exit 1 ;;
esac
test "$(readlink -f /var/www/bagisto/public/storage)" = \
    /var/www/bagisto/storage/app/public

install -d --owner=www-data --group=www-data /var/www/bagisto/app/Jobs
cat >"$job_file" <<'PHP'
<?php

namespace App\Jobs;

use Illuminate\Contracts\Queue\ShouldQueue;

final class TklUpgradeProbe implements ShouldQueue
{
    public function __construct(public string $path)
    {
    }

    public function handle(): void
    {
        file_put_contents($this->path, 'queue-ok');
    }
}
PHP
chown www-data:www-data "$job_file"
chown www-data:www-data "$psysh_config"
runuser www-data -s /bin/bash -c \
    "cd /var/www/bagisto; XDG_CONFIG_HOME='$psysh_config' php artisan tinker --execute='dispatch(new App\\Jobs\\TklUpgradeProbe(\"$queue_marker\"));'"
for _attempt in $(seq 1 30); do
    [[ -f $queue_marker ]] && break
    sleep 1
done
grep -Fxq queue-ok "$queue_marker"
test "$(mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    "SELECT COUNT(*) FROM $probe_db.failed_jobs")" = 0
systemctl start bagisto-scheduler.service
test "$(systemctl show bagisto-scheduler.service --property=Result --value)" = success
test "$(systemctl show bagisto-scheduler.service --property=ExecMainStatus --value)" = 0

printf 'bagisto_upgrade=official %s (%s) source %s upgraded by production bagisto-update to %s; admin login, product %s, MariaDB, queue, scheduler, pre-existing upload, late upload and relative public/storage passed\n' \
    "$old_tag" "$old_commit" "$old_sha" "$new_version" "$sku"
