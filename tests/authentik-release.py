#!/usr/bin/env python3
"""Prints the version of the newest release of Authentik, such as 2026.8.7.

Authentik tags its images with the version of each release and carries no tag
`latest`, so tests/oidc.sh and tests/forward-auth.sh build their identity
provider and start its proxy outpost from the images of the newest release
that GitHub names. With GITHUB_TOKEN in the environment, as in a CI job, the
request is authenticated. OPENCLAW_E2E_AUTHENTIK_RELEASES_URL names another
address of the same answer, such as a mirror of the GitHub API; the token is
sent to GitHub only, and not to the address of a redirect.

Usage: tests/authentik-release.py
"""
import json
import os
import re
import sys
import urllib.request

GITHUB = "https://api.github.com/repos/goauthentik/authentik/releases/latest"
RELEASES = os.environ.get("OPENCLAW_E2E_AUTHENTIK_RELEASES_URL", "").strip() or GITHUB


def main():
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "authentik-release-check"}
    request = urllib.request.Request(RELEASES, headers=headers)
    token = os.environ.get("GITHUB_TOKEN", "").strip()
    if token and RELEASES == GITHUB:
        # urllib carries the headers of a request across a redirect to any
        # host, but not an unredirected header
        request.add_unredirected_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            tag = json.load(response)["tag_name"]
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"the newest release of Authentik could not be read from {RELEASES}: {error}")
    # the releases are tagged version/<year>.<month>.<patch>, which becomes the
    # tag of the images
    version = str(tag).rpartition("/")[2]
    if not re.fullmatch(r"\d{4}\.\d+\.\d+", version):
        sys.exit(f"the newest release of Authentik at {RELEASES} carries the tag {tag}, which names no version")
    print(version)


if __name__ == "__main__":
    main()
