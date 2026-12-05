#!/usr/bin/env python3
"""Resolve a release to one commit on the trusted workflow's main branch."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys


TAG = re.compile(r"v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")
OID = re.compile(r"[0-9a-f]{40}")
ASSET_DIGEST = re.compile(r"sha256:([0-9a-f]{64})")
VERSION_LINE = re.compile(r'^__version__ = "([^"]+)"$', re.MULTILINE)


def api(repository, path):
    return json.loads(subprocess.check_output(["gh", "api", f"repos/{repository}{path}"]))


def resolve(repository, event_name, event, workflow_commit, ref, manual_tag, fetch=api, *, source_only=False):
    def get(path):
        return fetch(repository, path)

    if ref != "refs/heads/main" or not OID.fullmatch(workflow_commit) or get("")["default_branch"] != "main":
        raise ValueError("Run notarization from the default main branch.")

    signal_sha = None
    if event_name == "workflow_run":
        signal = event["workflow_run"]
        if (signal.get("event") != "release" or signal.get("conclusion") != "success"
                or signal.get("name") != "Mac release signal"
                or (signal.get("head_repository") or {}).get("full_name") != repository
                or (event.get("repository") or {}).get("full_name") != repository):
            raise ValueError("The signal was not a successful release run from this repository.")
        signal_sha = signal.get("head_sha", "")
        if not OID.fullmatch(signal_sha):
            raise ValueError("The release signal did not identify a commit.")
        require_ancestor(get, signal_sha, workflow_commit)
        tag = f"v{version_at(get, signal_sha)}"
    elif event_name == "workflow_dispatch":
        tag = manual_tag
    else:
        raise ValueError("Use a published release or run the workflow manually on main.")

    if not TAG.fullmatch(tag):
        raise ValueError("Enter a release tag in the form v1.2.3.")
    obj = get(f"/git/ref/tags/{tag}")["object"]
    if obj["type"] == "tag" and OID.fullmatch(obj["sha"]):
        obj = get(f"/git/tags/{obj['sha']}")["object"]
    if obj["type"] != "commit" or not OID.fullmatch(obj["sha"]):
        raise ValueError("The release tag must identify a commit.")
    commit = obj["sha"]
    if signal_sha is not None and signal_sha != commit:
        raise ValueError("The published tag changed since GitHub ran the release signal.")
    require_ancestor(get, commit, workflow_commit)
    version = version_at(get, commit)
    if f"v{version}" != tag:
        raise ValueError("The tagged source version does not match the release tag.")
    verified = {"tag": tag, "version": version, "commit": commit}
    if source_only:
        return verified
    release = release_at(get, tag, allow_draft=event_name == "workflow_dispatch")
    if (release.get("tag_name") != tag or release.get("prerelease") is not False
            or type(release.get("id")) is not int or release["id"] <= 0):
        raise ValueError("Choose a stable release with a verified tag.")
    if release.get("draft") is not True and not release.get("published_at"):
        raise ValueError("The release has not been published.")
    if event_name == "workflow_run" and release.get("draft") is not False:
        raise ValueError("The release signal requires a published release.")
    already_uploaded = matching_assets(release, f"Interleave-{version}-macOS.zip")
    if release.get("immutable") is True and not already_uploaded:
        raise ValueError("This release is locked. Sign the app before publishing a locked release.")
    return {
        **verified, "release_id": release["id"],
        "already_uploaded": "true" if already_uploaded else "false",
    }


def matching_assets(release, archive):
    assets = {
        asset["name"]: asset.get("digest") or ""
        for asset in release.get("assets", []) if asset.get("state") == "uploaded"
    }
    if archive not in assets or f"{archive}.sha256" not in assets:
        return False
    digest = ASSET_DIGEST.fullmatch(assets[archive])
    if digest is not None:
        checksum = f"{digest[1]}  {archive}\n".encode("ascii")
        if assets[f"{archive}.sha256"] == f"sha256:{hashlib.sha256(checksum).hexdigest()}":
            return True
    raise ValueError("The existing macOS archive and checksum do not match.")


def release_at(get, tag, *, allow_draft):
    if not allow_draft:
        return get(f"/releases/tags/{tag}")
    # The tag endpoint omits drafts. Look up the exact tag across the authenticated release list.
    matches = []
    page = 1
    while True:
        releases = get(f"/releases?per_page=100&page={page}")
        matches.extend(release for release in releases if release.get("tag_name") == tag)
        if len(releases) < 100:
            break
        page += 1
    if len(matches) != 1:
        raise ValueError("Prepare exactly one release with this tag.")
    return matches[0]


def require_ancestor(get, commit, workflow_commit):
    comparison = get(f"/compare/{commit}...{workflow_commit}")
    if (comparison["status"] not in ("ahead", "identical")
            or comparison["merge_base_commit"]["sha"] != commit):
        raise ValueError("The release commit must be on the main history used by this workflow.")


def version_at(get, commit):
    file = get(f"/contents/interleave/__init__.py?ref={commit}")
    if file.get("type") != "file" or file.get("encoding") != "base64" or file.get("size", 0) > 4096:
        raise ValueError("Could not read the version from the tagged commit.")
    match = VERSION_LINE.search(base64.b64decode(file["content"]).decode("utf-8"))
    if match is None:
        raise ValueError("Could not read the version from the tagged commit.")
    return match.group(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--expected-commit")
    parser.add_argument("--expected-release")
    parser.add_argument("--source-only", action="store_true")
    args = parser.parse_args()
    try:
        verified = resolve(
            os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_EVENT_NAME"],
            json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text()),
            os.environ["WORKFLOW_COMMIT"], os.environ["GITHUB_REF"], os.environ.get("MANUAL_TAG", ""),
            source_only=args.source_only,
        )
        if args.expected_commit is not None and verified["commit"] != args.expected_commit:
            raise ValueError("The release commit changed during the build.")
        if args.expected_release is not None and str(verified["release_id"]) != args.expected_release:
            raise ValueError("The release record changed during the build.")
    except (KeyError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"Cannot verify release: {exc}", file=sys.stderr)
        return 1
    with Path(os.environ["GITHUB_OUTPUT"]).open("a", encoding="utf-8") as output:
        for key, value in verified.items():
            print(f"{key}={value}", file=output)
    print(f"Verified {verified['tag']} at {verified['commit']}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
