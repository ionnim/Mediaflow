"""Public title sharing routes, independent of Jellyfin."""

import hashlib
import os
import re
from base64 import b64encode
from json import dumps


HOST = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?", re.ASCII)
APP_IDENTIFIER = re.compile(r"[A-Z0-9]{10}\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")
POSITIVE_ID = re.compile(r"[1-9][0-9]{0,18}")
PATHS = ("/share/v1/movie", "/share/v1/series")
AASA = "/.well-known/apple-app-site-association"

COPY = {
    "en": {
        "opening": "Open this link on a device with Mediaflow to find the title in your Jellyfin library.",
        "install": "Open in App Store",
        "unpublished": "The App Store listing is currently unavailable.",
    },
    "ru": {
        "opening": "Откройте ссылку на устройстве с Mediaflow, чтобы найти фильм или сериал в своей медиатеке Jellyfin.",
        "install": "Открыть в App Store",
        "unpublished": "Страница Mediaflow в App Store пока недоступна.",
    },
}

STORE_SCRIPT = """if (/iPhone|iPad|iPod|Macintosh|AppleTV/i.test(navigator.userAgent)) {
    window.setTimeout(() => window.location.replace(document.querySelector('#store').href), 300);
}"""
SCRIPT_HASH = b64encode(hashlib.sha256(STORE_SCRIPT.encode()).digest()).decode()


def valid_host(host):
    return len(host) <= 253 and HOST.fullmatch(host) is not None


def valid_share_query(query):
    if not query or len(query) > 400:
        return False
    fields = {}
    for pair in query.split("&"):
        key, equals, value = pair.partition("=")
        if not equals or key not in {"tmdb", "imdb", "tvdb", "item", "scope"} or key in fields:
            return False
        fields[key] = value
        if key in {"tmdb", "tvdb"} and (
            not POSITIVE_ID.fullmatch(value) or int(value) > 2**63 - 1
        ):
            return False
        if key == "imdb" and (not re.fullmatch(r"tt[0-9]{7,16}", value) or not int(value[2:])):
            return False
        if key == "item" and (not re.fullmatch(r"[a-f0-9]{32}", value) or not int(value, 16)):
            return False
        if key == "scope" and not re.fullmatch(r"[a-f0-9]{64}", value):
            return False
    return ("item" in fields) == ("scope" in fields)


def landing_page(language, store_url):
    copy = COPY[language]
    action = (
        f'<a id="store" href="{store_url}" rel="noreferrer">{copy["install"]}</a>'
        f"<script>{STORE_SCRIPT}</script>"
        if store_url else f'<p class="unpublished">{copy["unpublished"]}</p>'
    )
    return f"""<!doctype html>
<html lang="{language}">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Mediaflow</title>
<style>
    :root {{ color-scheme: light dark; font-family: system-ui, sans-serif; }}
    body {{ margin: 0; min-height: 100svh; display: grid; place-items: center; }}
    main {{ max-width: 27rem; padding: 2rem; }}
    h1 {{ font-size: clamp(2.5rem, 9vw, 4rem); margin: 0; letter-spacing: -.05em; }}
    p {{ line-height: 1.55; margin: .85rem 0 1.5rem; }}
    .unpublished {{ color: GrayText; margin: 0; }}
    a {{ display: inline-block; padding: .8rem 1.2rem; border-radius: 2rem;
         background: #1460d2; color: white; font-weight: 600; text-decoration: none; }}
    a:focus-visible {{ outline: 2px solid currentColor; outline-offset: 3px; }}
</style>
<main>
    <h1>Mediaflow</h1>
    <p>{copy["opening"]}</p>
    {action}
</main>
</html>"""


def create_app(host="", app_ids=(), app_store_id=""):
    host = host.lower()
    if host and not valid_host(host):
        raise ValueError("MEDIAFLOW_SHARE_HOST must be an exact DNS hostname")
    if any(not APP_IDENTIFIER.fullmatch(identifier) for identifier in app_ids):
        raise ValueError("MEDIAFLOW_SHARE_APP_IDS must contain signed application identifiers")
    if app_store_id and not POSITIVE_ID.fullmatch(app_store_id):
        raise ValueError("MEDIAFLOW_APP_STORE_ID must be the numeric Mediaflow App Store ID")
    store_url = f"https://apps.apple.com/app/id{app_store_id}" if app_store_id else ""
    aasa = dumps({"applinks": {"details": [{
        "appIDs": list(dict.fromkeys(app_ids)),
        "components": [{"/": path} for path in PATHS],
    }]}}).encode()

    def app(environ, start_response):
        def respond(status, body=b"", content_type="text/plain; charset=utf-8", headers=()):
            start_response(status, [
                ("Content-Type", content_type),
                ("Content-Length", str(len(body))),
                ("Referrer-Policy", "no-referrer"),
                ("X-Content-Type-Options", "nosniff"),
                ("Cache-Control", "no-store"),
                *headers,
            ])
            return [body] if environ["REQUEST_METHOD"] != "HEAD" else []

        if not host or environ.get("HTTP_HOST", "").lower() != host:
            return respond("404 Not Found")
        if environ["REQUEST_METHOD"] not in ("GET", "HEAD"):
            return respond("405 Method Not Allowed", headers=(("Allow", "GET, HEAD"),))

        path = environ["PATH_INFO"]
        raw_uri = environ.get("RAW_URI", environ.get("REQUEST_URI"))
        if raw_uri is not None and raw_uri.partition("?")[0] != path:
            return respond("404 Not Found")
        query = environ.get("QUERY_STRING", "")
        if path == AASA and app_ids and not query:
            return respond("200 OK", aasa, "application/json")
        if path not in PATHS or not valid_share_query(query):
            return respond("404 Not Found")

        accept = environ.get("HTTP_ACCEPT_LANGUAGE", "").lower().split(",", 1)[0].split(";", 1)[0]
        language = "ru" if accept.split("-", 1)[0] == "ru" else "en"
        policy = (
            "default-src 'none'; style-src 'unsafe-inline'; "
            f"script-src 'sha256-{SCRIPT_HASH}'; base-uri 'none'; frame-ancestors 'none'"
        )
        return respond("200 OK", landing_page(language, store_url).encode(), "text/html; charset=utf-8",
                       (("Content-Security-Policy", policy), ("Vary", "Accept-Language")))

    return app


application = create_app(
    host=os.environ.get("MEDIAFLOW_SHARE_HOST", ""),
    app_ids=tuple(value.strip() for value in os.environ.get("MEDIAFLOW_SHARE_APP_IDS", "").split(",") if value.strip()),
    app_store_id=os.environ.get("MEDIAFLOW_APP_STORE_ID", ""),
)


if __name__ == "__main__":
    from wsgiref.simple_server import WSGIRequestHandler, make_server

    class LocalRequestHandler(WSGIRequestHandler):
        def get_environ(self):
            environ = super().get_environ()
            environ["RAW_URI"] = self.path
            return environ

        def log_request(self, *args):
            pass

    with make_server("127.0.0.1", int(os.environ.get("MEDIAFLOW_SHARE_PORT", "8080")), application,
                     handler_class=LocalRequestHandler) as server:
        print(f"Mediaflow Share listening on {server.server_address[0]}:{server.server_port}", flush=True)
        server.serve_forever()
