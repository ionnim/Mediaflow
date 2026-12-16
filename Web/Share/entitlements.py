"""Create a copy of an app's entitlements with the title sharing domain enabled."""

import argparse
import plistlib
from pathlib import Path

from app import valid_host


def sharing_entitlements(base, host, developer=False):
    host = host.lower()
    if not valid_host(host):
        raise ValueError("Host must be an exact DNS hostname")
    key = "com.apple.developer.associated-domains"
    domain = f"applinks:{host}" + ("?mode=developer" if developer else "")
    domains = list(dict.fromkeys([*base.get(key, ()), domain]))
    return {**base, key: domains}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True)
    parser.add_argument("--base", type=Path, help="Omit for a target without existing entitlements.")
    parser.add_argument("--developer", action="store_true", help="Fetch AASA directly on development devices.")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        contents = sharing_entitlements(
            plistlib.loads(args.base.read_bytes()) if args.base else {}, args.host, args.developer,
        )
        with args.output.open("xb") as file:
            plistlib.dump(contents, file)
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.error(str(error))
