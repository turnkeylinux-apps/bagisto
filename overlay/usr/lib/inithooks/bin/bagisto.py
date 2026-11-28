#!/usr/bin/python3
"""Set Bagisto admin password and email

Option:
    --pass=     unless provided, will ask interactively
    --email=    unless provided, will ask interactively
"""

import sys
import getopt
import os
import bcrypt

from bagisto_config import current_url, site_url, update_settings, validate_email
from mysqlconf import MySQL
from libinithooks.dialog_wrapper import Dialog
from libinithooks import inithooks_cache


def usage(s=None):
    if s:
        print("Error:", s, file=sys.stderr)
    print("Syntax: %s [options]" % sys.argv[0], file=sys.stderr)
    print(__doc__, file=sys.stderr)
    sys.exit(1)


def main():
    try:
        opts, _args = getopt.gnu_getopt(sys.argv[1:], "h",
                                        ['help', 'pass=', 'email=', 'domain='])
    except getopt.GetoptError as e:
        usage(e)

    email = ""
    password = ""
    domain = ''
    for opt, val in opts:
        if opt in ('-h', '--help'):
            usage()
        elif opt == '--pass':
            password = val
        elif opt == '--email':
            email = val
        elif opt == '--domain':
            domain = val

    configure_account = True
    prompt_site = bool(os.environ.get('_TURNKEY_INIT') and sys.stdin.isatty()
                       and (not domain or domain.upper() == 'DEFAULT'))
    if os.environ.get('_TURNKEY_RECONFIGURE'):
        d = Dialog('TurnKey Linux - Reconfigure')
        choice = d.menu('Bagisto settings', 'Choose the setting to change.',
                        [('account', 'Administrator password and email'),
                         ('address', 'Public store address')])
        configure_account = choice == 'account'
        email = password = domain = ''
        prompt_site = choice == 'address'

    if prompt_site:
        if 'd' not in locals():
            d = Dialog('TurnKey Linux - First boot configuration')
        current = current_url()
        if current in ('https://localhost', 'http://localhost'):
            current = ''
        while True:
            value = d.get_input('Bagisto store address',
                'Enter the hostname or IP address customers will use. '
                'Store and order links will use this address. Leave blank '
                'to configure it later.', current)
            try:
                domain = site_url(value)
                break
            except ValueError as exc:
                d.error(str(exc))
    else:
        try:
            domain = site_url(domain)
        except ValueError as exc:
            print('Invalid Bagisto address:', exc, file=sys.stderr)
            sys.exit(1)

    if not configure_account:
        update_settings(domain=domain)
        return

    if not password:
        d = Dialog('TurnKey Linux - First boot configuration')
        password = d.get_password(
            "Bagisto Password",
            "Enter new password for the Bagisto 'admin' account.")

    if not email:
        if 'd' not in locals():
            d = Dialog('TurnKey Linux - First boot configuration')

        email = d.get_email(
            "Bagisto Email",
            "Enter email address for the Bagisto 'admin' account.",
            "admin@example.com")

    try:
        validate_email(email)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
    inithooks_cache.write('APP_EMAIL', email)

    salt = bcrypt.gensalt()
    hashpass = bcrypt.hashpw(password.encode('utf8'), salt).decode('utf8')

    m = MySQL()
    m.execute('UPDATE bagisto.admins SET password=%s WHERE id=1;', (hashpass,))
    m.execute('UPDATE bagisto.admins SET email=%s WHERE id=1;', (email,))
    update_settings(domain=domain, email=email)


if __name__ == "__main__":
    main()
