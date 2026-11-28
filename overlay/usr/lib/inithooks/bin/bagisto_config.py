"""Update only TurnKey-managed Bagisto defaults."""

import ipaddress
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

from mysqlconf import MySQL
from libinithooks import inithooks_cache

ENV = Path('/var/www/bagisto/.env')
SEED_PATHS = {'/contact-us', '/page/about-us', '/page/customer-service',
              '/page/whats-new', '/page/terms-of-use', '/page/terms-conditions',
              '/page/privacy-policy', '/page/payment-policy', '/page/shipping-policy',
              '/page/refund-policy', '/page/return-policy'}


def current_url():
    match = re.search(r'^APP_URL=(.*)$', ENV.read_text(encoding='utf-8'), re.MULTILINE)
    return match.group(1).strip('"\'') if match else ''


def site_url(value):
    value = value.strip()
    if not value or value.upper() == 'DEFAULT':
        return ''
    if any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in value) or '?' in value or '#' in value:
        raise ValueError('Enter an address without whitespace, a query or fragment.')
    if not re.match(r'^https?://', value, re.IGNORECASE):
        value = 'https://' + value
    try:
        parsed = urlsplit(value)
        host, port = parsed.hostname, parsed.port
    except ValueError as exc:
        raise ValueError('Enter a valid hostname or IP address.') from exc
    if (parsed.scheme.lower() not in ('http', 'https') or not host or
            parsed.username is not None or parsed.password is not None or
            parsed.path not in ('', '/') or parsed.query or parsed.fragment or
            (port is not None and not 1 <= port <= 65535)):
        raise ValueError('Enter a hostname or IP address without a path.')
    try:
        ipaddress.ip_address(host)
    except ValueError:
        if (len(host) > 253 or not all(re.fullmatch(
                r'[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?', part)
                for part in host.rstrip('.').split('.'))):
            raise ValueError('Enter a valid hostname or IP address.')
    return value.rstrip('/')


def seeded_links(value):
    if isinstance(value, list):
        return [seeded_links(item) for item in value]
    if isinstance(value, dict):
        result = {key: seeded_links(item) for key, item in value.items()}
        url = result.get('url')
        if isinstance(url, str):
            for prefix in ('http://localhost', 'https://localhost'):
                if url.startswith(prefix) and url[len(prefix):] in SEED_PATHS:
                    result['url'] = url[len(prefix):]
        return result
    return value


def validate_email(email):
    if not re.fullmatch(r'[^\s@]+@[^\s@]+', email):
        raise ValueError('Enter a valid administrator email address.')


def update_settings(domain='', email=''):
    original = ENV.read_text(encoding='utf-8')
    values = dict(re.findall(r'^([A-Z_]+)=(.*)$', original, re.MULTILINE))
    previous_url = inithooks_cache.read('BAGISTO_URL_CHANGE_PREVIOUS', '')
    if domain and not previous_url:
        previous_url = values.get('APP_URL', '').strip('"\'').rstrip('/')
        if previous_url:
            inithooks_cache.write('BAGISTO_URL_CHANGE_PREVIOUS', previous_url)
    changes = {}
    if domain:
        changes['APP_URL'] = domain
    if email:
        validate_email(email)
        previous = inithooks_cache.read('BAGISTO_MANAGED_EMAIL', 'admin@example.com')
        pending_email = inithooks_cache.read('BAGISTO_EMAIL_CHANGE_PENDING', '')
        managed = {value for value in ('admin@example.com', previous, pending_email) if value}
        for key in ('ADMIN_MAIL_ADDRESS', 'CONTACT_MAIL_ADDRESS'):
            if values.get(key, '').strip('"\'') in managed:
                changes[key] = email
        if any(key in changes for key in ('ADMIN_MAIL_ADDRESS', 'CONTACT_MAIL_ADDRESS')):
            inithooks_cache.write('BAGISTO_EMAIL_CHANGE_PENDING', email)
    updated = original
    for key, value in changes.items():
        updated, count = re.subn(r'^' + key + r'=.*$', lambda _m: key + '=' + value,
                                 updated, count=1, flags=re.MULTILINE)
        if count != 1:
            raise RuntimeError('Missing Bagisto setting: ' + key)
    if updated != original:
        inithooks_cache.write('BAGISTO_ENV_RELOAD_PENDING', '1')
        metadata = ENV.stat()
        fd, temporary = tempfile.mkstemp(prefix='.bagisto-env-', dir=ENV.parent)
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as stream:
                os.fchmod(stream.fileno(), metadata.st_mode & 0o7777)
                os.fchown(stream.fileno(), metadata.st_uid, metadata.st_gid)
                stream.write(updated)
            os.replace(temporary, ENV)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    m = MySQL()
    if domain:
        if previous_url:
            m.execute('UPDATE bagisto.channels SET hostname=%s WHERE hostname=%s',
                      (domain, previous_url))
    rows = m.execute('SELECT t.id,t.options,t.draft_options FROM bagisto.theme_section_translations t '
                     'JOIN bagisto.theme_sections s ON s.id=t.section_id '
                     'WHERE s.type=%s', ('footer_links',), output=True)
    for row in rows:
        for column in ('options', 'draft_options'):
            if not row[column]:
                continue
            data = json.loads(row[column])
            result = seeded_links(data)
            if result != data:
                m.execute('UPDATE bagisto.theme_section_translations SET ' + column + '=%s WHERE id=%s',
                          (json.dumps(result, ensure_ascii=False), row['id']))
    if email and any(key in changes for key in ('ADMIN_MAIL_ADDRESS', 'CONTACT_MAIL_ADDRESS')):
        inithooks_cache.write('BAGISTO_MANAGED_EMAIL', email)
        inithooks_cache.write('BAGISTO_EMAIL_CHANGE_PENDING', '')
    if domain:
        inithooks_cache.write('BAGISTO_URL_CHANGE_PREVIOUS', '')
    if inithooks_cache.read('BAGISTO_ENV_RELOAD_PENDING', ''):
        subprocess.run(['/usr/local/bin/turnkey-artisan', 'config:clear'], check=True)
        state = subprocess.run(['systemctl', 'show', 'bagisto-queue',
                                '--property=ActiveState', '--value'], check=True,
                               text=True, stdout=subprocess.PIPE).stdout.strip()
        if state not in ('active', 'activating', 'reloading', 'deactivating', 'inactive', 'failed'):
            raise RuntimeError('Unable to determine Bagisto queue service state')
        if state in ('active', 'activating', 'reloading'):
            subprocess.run(['/usr/local/bin/turnkey-artisan', 'queue:restart'], check=True)
        inithooks_cache.write('BAGISTO_ENV_RELOAD_PENDING', '')
