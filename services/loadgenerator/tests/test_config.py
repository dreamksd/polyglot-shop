import unittest

from loadgenerator import config


class ConfigTest(unittest.TestCase):
    def test_defaults(self):
        c = config.load({})
        self.assertEqual((c.target_url, c.users, c.members, c.duration_seconds), ("http://frontend:8080", 10, 3, 300))
        self.assertRegex(c.run_id, r"^[a-z0-9]{8}$")
        self.assertNotEqual(c.run_id, config.load({}).run_id)

    def test_default_members_follow_users(self):
        self.assertEqual(config.load({"LOAD_USERS": "2"}).members, 2)

    def test_limits(self):
        for name, good, bad in (
            ("LOAD_USERS", ("1", "100"), ("0", "101", "-1", "1.5", "a", "１", " 1", "9" * 5000)),
            ("LOAD_MEMBERS", ("0", "10"), ("11", "-1", "x")),
            ("LOAD_DURATION_SECONDS", ("10", "3600"), ("9", "3601", "1m")),
            ("LOAD_RUN_ID", ("a", "0123456789abcdef"), ("A", "a" * 17, "a-b", "a b", "가", "a\n")),
            ("TARGET_URL", ("http://a", "https://a.b:1/", "http://[::1]:80"),
             ("a", "ftp://a", "http://", "http://a/x", "http://u:p@a", "http://a?b", "http://a:99999", "http://a#b")),
        ):
            for value in good:
                with self.subTest(name=name, good=value):
                    config.load({name: value})
            for value in bad:
                with self.subTest(name=name, bad=value), self.assertRaisesRegex(ValueError, name):
                    config.load({name: value})

    def test_members_cannot_exceed_users(self):
        config.load({"LOAD_USERS": "5", "LOAD_MEMBERS": "5"})
        with self.assertRaisesRegex(ValueError, "LOAD_MEMBERS"):
            config.load({"LOAD_USERS": "4", "LOAD_MEMBERS": "5"})

    def test_target_has_no_trailing_slash(self):
        self.assertEqual(config.load({"TARGET_URL": "http://a:1/"}).target_url, "http://a:1")
