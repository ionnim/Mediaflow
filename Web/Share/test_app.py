import json
import unittest
from wsgiref.util import setup_testing_defaults

from app import AASA, PATHS, SCRIPT_HASH, create_app
from entitlements import sharing_entitlements


class ShareWebTests(unittest.TestCase):
    def request(self, target, *, host="share.mediaflow.test", method="GET", language="ru",
                raw_uri=None, app_ids=("ABCDE12345.com.example.fixture",), store_id=""):
        application = create_app(host="share.mediaflow.test", app_ids=app_ids, app_store_id=store_id)
        path, _, query = target.partition("?")
        environ = {}
        setup_testing_defaults(environ)
        environ.update(HTTP_HOST=host, REQUEST_METHOD=method, PATH_INFO=path, QUERY_STRING=query,
                       HTTP_ACCEPT_LANGUAGE=language)
        if raw_uri:
            environ["RAW_URI"] = raw_uri
        response = {}

        def capture(status, headers):
            response.update(status=status, headers=dict(headers))

        response["body"] = b"".join(application(environ, capture)).decode()
        return response

    def test_aasa_is_json_and_claims_only_the_two_share_paths(self):
        response = self.request(AASA)
        self.assertEqual(response["status"], "200 OK")
        self.assertEqual(response["headers"]["Content-Type"], "application/json")
        self.assertNotIn("Location", response["headers"])
        self.assertEqual(json.loads(response["body"]), {"applinks": {"details": [{
            "appIDs": ["ABCDE12345.com.example.fixture"],
            "components": [{"/": "/share/v1/movie"}, {"/": "/share/v1/series"}],
        }]}})
        self.assertEqual(self.request(AASA, app_ids=())["status"], "404 Not Found")

    def test_store_page_has_one_configured_destination_and_keeps_the_manual_action(self):
        for path in PATHS:
            response = self.request(f"{path}?tmdb=42", store_id="101")
            self.assertEqual(response["status"], "200 OK")
            self.assertIn('href="https://apps.apple.com/app/id101"', response["body"])
            self.assertIn("Открыть в App Store", response["body"])
            self.assertIn("window.location.replace", response["body"])
            self.assertNotIn("Location", response["headers"])
            self.assertEqual(response["headers"]["Referrer-Policy"], "no-referrer")
            self.assertIn(f"'sha256-{SCRIPT_HASH}'", response["headers"]["Content-Security-Policy"])

    def test_without_verified_listing_shows_status_without_store_destination(self):
        response = self.request(f"{PATHS[0]}?imdb=tt0000042", language="en")
        self.assertEqual(response["status"], "200 OK")
        self.assertIn("The App Store listing is currently unavailable.", response["body"])
        self.assertNotIn("https://apps.apple.com", response["body"])
        self.assertNotIn("<script>", response["body"])

    def test_unrecognized_routes_hosts_and_queries_never_redirect(self):
        invalid = (
            "/share/v1/episode?tmdb=42", "/share/v1/movie/extra?tmdb=42",
            f"{PATHS[0]}?tmdb=42&url=https://other.example",
            f"{PATHS[0]}?tmdb=42&tmdb=43", f"{PATHS[0]}?tmdb=%34%32",
            f"{PATHS[1]}?tvdb=9223372036854775808", f"{PATHS[1]}?imdb=tt0000000",
            f"{PATHS[1]}?item={'a' * 32}", f"{PATHS[1]}?scope={'a' * 64}",
            f"{PATHS[1]}?item={'0' * 32}&scope={'a' * 64}",
        )
        for target in invalid:
            with self.subTest(target=target):
                response = self.request(target, store_id="101")
                self.assertEqual(response["status"], "404 Not Found")
                self.assertNotIn("Location", response["headers"])
                self.assertNotIn("apps.apple.com", response["body"])
        self.assertEqual(self.request(f"{PATHS[0]}?tmdb=42", host="unrelated.example")["status"], "404 Not Found")
        self.assertEqual(self.request(f"{PATHS[0]}?tmdb=42", raw_uri="/share/v1/%6dovie?tmdb=42")["status"],
                         "404 Not Found")

    def test_scoped_link_and_head(self):
        response = self.request(f"{PATHS[1]}?item={'a' * 32}&scope={'b' * 64}", method="HEAD")
        self.assertEqual(response["status"], "200 OK")
        self.assertEqual(response["body"], "")
        self.assertGreater(int(response["headers"]["Content-Length"]), 0)

    def test_development_entitlements_keep_the_existing_values(self):
        base = {"com.apple.security.app-sandbox": True}
        result = sharing_entitlements(base, "share.mediaflow.test", developer=True)
        self.assertEqual(result["com.apple.developer.associated-domains"], ["applinks:share.mediaflow.test?mode=developer"])
        self.assertEqual(result["com.apple.security.app-sandbox"], True)
        self.assertNotIn("com.apple.developer.associated-domains", base)

    def test_configuration_rejects_urls_and_invalid_app_identifiers(self):
        with self.assertRaises(ValueError):
            create_app(host="https://share.mediaflow.test/")
        with self.assertRaises(ValueError):
            create_app(app_ids=("com.example.missing-prefix",))
        with self.assertRaises(ValueError):
            create_app(app_store_id="https://other.example")


if __name__ == "__main__":
    unittest.main()
