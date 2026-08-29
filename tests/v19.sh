#!/bin/bash
set -Eeuo pipefail
umask 077

result=${TKL_TEST_RESULT:?TKL_TEST_RESULT is required}
app_password=${TKL_TEST_APP_PASS:?TKL_TEST_APP_PASS is required}
db_password=${TKL_TEST_DB_PASS:?TKL_TEST_DB_PASS is required}
base=https://127.0.0.1
cookie=/tmp/tkl-bagisto-cookie.$$
page=/tmp/tkl-bagisto-page.$$
response=/tmp/tkl-bagisto-response.$$
schedule=/tmp/tkl-bagisto-schedule.$$
policy=/tmp/tkl-bagisto-policy.$$
queue_marker=/tmp/tkl-bagisto-queue.$$
psysh_config=$(mktemp -d /tmp/tkl-bagisto-psysh.XXXXXXXX)
job_file=/var/www/bagisto/app/Jobs/TklV19Probe.php
chown www-data:www-data "$psysh_config"

report_error() {
    printf 'test_failure line=%s status=%s command=%q\n' \
        "$1" "$2" "$3" >&2
    exit "$2"
}
trap 'report_error "$LINENO" "$?" "$BASH_COMMAND"' ERR

cleanup() {
    rm -f -- "$cookie" "$page" "$response" "$schedule" "$policy" \
        "$queue_marker" "$job_file"
    rm -rf -- "$psysh_config"
}
trap cleanup EXIT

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

systemctl --quiet is-active apache2.service mariadb.service \
    bagisto-queue.service bagisto-scheduler.timer multi-user.target
systemctl --quiet is-enabled apache2.service mariadb.service \
    bagisto-queue.service bagisto-scheduler.timer
apache2ctl -t

bagisto_version=$(turnkey-artisan bagisto:version | tr -d '\r' | tail -n 1)
test "$bagisto_version" = v2.4.10
php_version=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')
test "$php_version" = 8.4
composer_version=$(dpkg-query -W -f='${Version}' composer)
mariadb_version=$(dpkg-query -W -f='${Version}' mariadb-server)
apache_version=$(dpkg-query -W -f='${Version}' apache2)

# shellcheck disable=SC1091
. /usr/local/share/bagisto-release
: "${BAGISTO_VERSION:?}"
: "${BAGISTO_TAG:?}"
: "${BAGISTO_COMMIT:?}"
: "${BAGISTO_SOURCE_SHA256:?}"
test "$BAGISTO_VERSION" = 2.4.10
test "$BAGISTO_TAG" = v2.4.10
test "$BAGISTO_COMMIT" = 72beea139e644e9e1b6981b717d57dfa68ad3106
test "$BAGISTO_SOURCE_SHA256" = \
    69340e294f7a8408d6380105b306204ffb3be8dc98cb274646aef67a7cce006c
test -x /usr/local/sbin/bagisto-update

curl --insecure --fail --silent --show-error --location \
    http://127.0.0.1/ >"$page"
grep -qi 'Bagisto' "$page"
curl --insecure --fail --silent --show-error "$base/up" >"$page"
grep -Fq 'Application up' "$page"

login_url=$base/admin/login
curl --insecure --fail --silent --show-error \
    --cookie-jar "$cookie" "$login_url" >"$page"
grep -qi 'Sign In' "$page"
csrf=$(csrf_token "$page")
curl --insecure --fail --silent --show-error --location \
    --cookie "$cookie" --cookie-jar "$cookie" \
    --referer "$login_url" \
    --data-urlencode "_token=$csrf" \
    --data-urlencode 'email=admin@example.invalid' \
    --data-urlencode "password=$app_password" \
    "$login_url" >"$page"
grep -qi 'Dashboard' "$page"

products_url=$base/admin/catalog/products
curl --insecure --fail --silent --show-error \
    --cookie "$cookie" --cookie-jar "$cookie" \
    "$products_url" >"$page"
grep -qi 'Create Product' "$page"
csrf=$(csrf_token "$page")
family_id=$(mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    'SELECT id FROM bagisto.attribute_families ORDER BY id LIMIT 1')
test -n "$family_id"
sku="tkl-v19-$RANDOM-$$"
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
test -n "$product_url"
curl --insecure --fail --silent --show-error \
    --cookie "$cookie" "$product_url" >"$page"
grep -Fq "$sku" "$page"
product_id=$(mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    "SELECT id FROM bagisto.products WHERE sku='$sku'")
test -n "$product_id"
mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    "SELECT CONCAT(type, ':', attribute_family_id, ':', sku) FROM bagisto.products WHERE id=$product_id" |
    grep -Fxq "simple:$family_id:$sku"

cd /var/www/bagisto
runuser www-data -s /bin/bash -c \
    "XDG_CONFIG_HOME='$psysh_config' php artisan tinker --execute='if (config(\"database.default\") !== \"mariadb\" || DB::connection()->getDatabaseName() !== \"bagisto\" || DB::selectOne(\"SELECT 1 AS healthy\")->healthy !== 1) { exit(1); }'"
install -d --owner=www-data --group=www-data /var/www/bagisto/app/Jobs
cat >"$job_file" <<'PHP'
<?php

namespace App\Jobs;

use Illuminate\Contracts\Queue\ShouldQueue;

final class TklV19Probe implements ShouldQueue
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
runuser www-data -s /bin/bash -c \
    "XDG_CONFIG_HOME='$psysh_config' php artisan tinker --execute='dispatch(new App\\Jobs\\TklV19Probe(\"$queue_marker\"));'"
for _attempt in $(seq 1 30); do
    [[ -f $queue_marker ]] && break
    sleep 1
done
grep -Fxq queue-ok "$queue_marker"
test "$(mariadb --batch --skip-column-names --user=root \
    --password="$db_password" --execute \
    'SELECT COUNT(*) FROM bagisto.failed_jobs')" = 0

turnkey-artisan schedule:list >"$schedule"
grep -q 'invoice:cron' "$schedule"
grep -q 'product:price-rule:index' "$schedule"
systemctl start bagisto-scheduler.service
test "$(systemctl show bagisto-scheduler.service --property=Result --value)" = success
test "$(systemctl show bagisto-scheduler.service --property=ExecMainStatus --value)" = 0

update_result=$(bagisto-update --check)
latest=$(sed -n 's/^latest=//p' <<<"$update_result")
test -n "$latest"
test "$(printf '%s\n%s\n' 2.4.10 "$latest" | sort -V | tail -n 1)" = "$latest"

before="$composer_version|$mariadb_version|$apache_version"
apt-get update >/dev/null
for package in php composer mariadb-server apache2; do
    apt-cache policy "$package" >"$policy"
    candidate=$(awk '/Candidate:/ {print $2}' "$policy")
    test -n "$candidate"
    test "$candidate" != '(none)'
    grep -Eq 'trixie|deb13' "$policy"
done
after="$(dpkg-query -W -f='${Version}' composer)|$(dpkg-query -W -f='${Version}' mariadb-server)|$(dpkg-query -W -f='${Version}' apache2)"
test "$after" = "$before"
grep -Rqs '^Suites: trixie' /etc/apt/sources.list.d
if grep -Rqi bookworm /etc/apt/sources.list.d; then
    exit 1
fi

bash /run/tkl-v19-tests/tests/bagisto-upgrade.sh

cat >"$result" <<EOF
package_source=Debian 13 Trixie APT repositories for PHP 8.4, Composer, Apache and MariaDB; official Bagisto v2.4.10 GitHub release source
installed_version=Bagisto 2.4.10; PHP $php_version; Composer $composer_version; Apache $apache_version; MariaDB $mariadb_version
runtime_checks=normal init; HTTPS storefront and health endpoint; administrator HTTP login; administrator product create and read with MariaDB readback; Laravel MariaDB connection; supervised database queue execution; registered and successful systemd scheduler run; post-upgrade storefront, admin authentication, product, MariaDB, queue, scheduler and upload smoke
updater_command=bagisto-update --check; bagisto-update 2.4.10 69340e294f7a8408d6380105b306204ffb3be8dc98cb274646aef67a7cce006c
updater_result=official GitHub release candidate $latest discovered; disposable official v2.4.9 state upgraded through the production updater to pinned v2.4.10 with representative administrator, product, MariaDB and upload state preserved, including an upload created after staging began and a valid relative public/storage link
updater_channel=official bagisto/bagisto GitHub releases and Debian Trixie APT repositories
integrity_evidence=Bagisto tag v2.4.10 commit 72beea139e644e9e1b6981b717d57dfa68ad3106 source SHA-256 69340e294f7a8408d6380105b306204ffb3be8dc98cb274646aef67a7cce006c; upgrade origin tag v2.4.9 commit 5477f7037627c27224b0341943baba8720a0344f source SHA-256 21e167310282df023bee122c880df73e3bb9c45fd61eee08b4f5adcc29437912; Composer locks installed; APT accepted signed Trixie metadata; no Bookworm source remained
EOF
