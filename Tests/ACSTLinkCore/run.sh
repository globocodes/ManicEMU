#!/bin/sh
# Runs the package's tests in the swift:6.0 Docker image (the Pi has no Swift).
# The repo is mounted whole because the sources are links into the app's tree.
set -e
repo="$(cd "$(dirname "$0")/../.." && pwd)"
exec docker run --rm -v "$repo":/repo -w /repo/Tests/ACSTLinkCore swift:6.0 \
    swift test --build-path /tmp/acst-link-core-build "$@"
