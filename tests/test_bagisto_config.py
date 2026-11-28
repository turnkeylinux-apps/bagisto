import importlib.util
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

sys.modules.setdefault('mysqlconf', types.SimpleNamespace(MySQL=object))
spec = importlib.util.spec_from_file_location(
    'bagisto_config', Path(__file__).resolve().parents[1] /
    'overlay/usr/lib/inithooks/bin/bagisto_config.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ConfigTests(unittest.TestCase):
    def test_address_validation(self):
        self.assertEqual(module.site_url('shop.example.test'), 'https://shop.example.test')
        self.assertEqual(module.site_url(''), '')
        for value in ('host/path', 'host?', 'host#', 'https://user@host', 'host:99999'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                module.site_url(value)

    def test_only_known_seeded_urls_become_relative(self):
        data = {'column': [{'url': 'https://localhost/page/about-us', 'title': 'About'},
                           {'url': 'https://custom.example.test/page/about-us'},
                           {'url': 'https://localhost/custom'}]}
        result = module.seeded_links(data)
        self.assertEqual(result['column'][0]['url'], '/page/about-us')
        self.assertEqual(result['column'][1:], data['column'][1:])

    def test_defaults_change_and_custom_email_survives(self):
        class FakeDB:
            def execute(self, query, params, output=False):
                return [] if output else None
        with tempfile.TemporaryDirectory() as directory:
            env = Path(directory) / '.env'
            env.write_text('APP_URL=https://localhost\nADMIN_MAIL_ADDRESS=admin@example.com\n'
                           'CONTACT_MAIL_ADDRESS=help@custom.example.test\n')
            stored = {}
            cache = types.SimpleNamespace(read=lambda key, fallback='': stored.get(key, fallback),
                                          write=lambda key, value: stored.__setitem__(key, value))
            with patch.object(module, 'ENV', env), patch.object(module, 'MySQL', FakeDB), \
                    patch.object(module, 'inithooks_cache', cache), \
                    patch.object(module.subprocess, 'run', return_value=types.SimpleNamespace(stdout='inactive\n')):
                module.update_settings('https://shop.example.test', 'owner@example.test')
            result = env.read_text()
            self.assertIn('APP_URL=https://shop.example.test\n', result)
            self.assertIn('ADMIN_MAIL_ADDRESS=owner@example.test\n', result)
            self.assertIn('CONTACT_MAIL_ADDRESS=help@custom.example.test\n', result)


if __name__ == '__main__':
    unittest.main()
