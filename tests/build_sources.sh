#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

source "$root/versions.env"
source "$root/scripts/build_sources.sh"

# Exercise real Wget. A completed response from the fallback must replace
# the private partial from the first URL without creating an alternate file.
python3 - "$root/scripts/build_sources.sh" <<'PY'
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread


archive = b"verified archive bytes\n"
digest = sha256(archive).hexdigest()


class Mirror(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", str(len(archive)))
        self.end_headers()
        if self.path == "/truncated":
            self.wfile.write(archive[:4])
        elif self.path == "/wrong":
            self.wfile.write(b"x" * len(archive))
        else:
            self.wfile.write(archive)

    def log_message(self, *_args):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Mirror) as server, TemporaryDirectory() as temp:
    worker = Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
        base = f"http://127.0.0.1:{server.server_port}"
        path = Path(temp) / "source.tar.gz"

        def download(*urls, expected=digest):
            full = [url if url.startswith("http://") else base + url for url in urls]
            return subprocess.run(
                ["bash", "-euc", 'source "$1"; shift; download_verified "$@"', "test",
                 sys.argv[1], str(path), expected, *full],
                cwd=temp, capture_output=True, text=True, timeout=15,
            )

        response = download("/truncated", "/complete")
        assert response.returncode == 0, response.stderr
        assert path.read_bytes() == archive

        # A transfer failure on the first mirror (nothing listens on
        # port 1) falls through to the next mirror instead of failing
        # the build outright. This guards the pre-existing
        # `download_verified` fall-through mechanism the musl fallback
        # relies on; the musl URL assertion below is the regression
        # test for the Dec 1 incident. Start from a stale artifact so
        # the bytes assertion proves publication, not inheritance.
        path.write_bytes(b"stale artifact")
        response = download("http://127.0.0.1:1/closed", "/complete")
        assert response.returncode == 0, response.stderr
        assert path.read_bytes() == archive
        assert list(Path(temp).iterdir()) == [path]

        # A checksum mismatch on the first mirror falls through to the next
        # mirror instead of failing the build outright. Start from a stale
        # artifact so the bytes assertion proves publication, not inheritance.
        path.write_bytes(b"stale artifact")
        response = download("/wrong", "/complete")
        assert response.returncode == 0, response.stderr
        assert path.read_bytes() == archive
        assert list(Path(temp).iterdir()) == [path]

        # When every mirror serves bytes that fail verification, the
        # download still fails closed and the previous artifact survives.
        path.write_bytes(b"previous verified artifact")
        response = download("/wrong", "/wrong")
        assert response.returncode != 0, response.stderr
        assert path.read_bytes() == b"previous verified artifact"
        assert list(Path(temp).iterdir()) == [path]

        # A mismatch on the first mirror followed by a transfer failure on
        # the second (nothing listens on port 1) also fails closed.
        path.write_bytes(b"previous verified artifact")
        response = download("/wrong", "http://127.0.0.1:1/closed")
        assert response.returncode != 0, response.stderr
        assert path.read_bytes() == b"previous verified artifact"
        assert list(Path(temp).iterdir()) == [path]

        for expected, mirror in ((digest, "/wrong"), ("invalid", "/complete"), (digest, "/truncated")):
            path.write_bytes(b"previous verified artifact")
            response = download(mirror, expected=expected)
            assert response.returncode != 0, response.stderr
            assert path.read_bytes() == b"previous verified artifact"
            assert list(Path(temp).iterdir()) == [path]
    finally:
        server.shutdown()
        worker.join()
PY

# `musl` must list a fallback mirror: the Dec 1 scheduled run failed the
# linux-arm64 build when musl.libc.org was transiently unreachable and
# there was no second URL to try. Stub `download_verified` to capture the
# URLs `source_build_archive` would try, without touching the network.
# The version comes from versions.env so a musl bump exercises the new
# version instead of false-failing on a stale hardcoded one.
musl_urls=$(bash -euc '
  source "$1/scripts/build_sources.sh"
  source "$1/versions.env"
  # Print the candidate URLs on stderr: stdout is discarded with the
  # archive name `source_build_archive` prints on success.
  download_verified() { shift 2; printf "%s\n" "$@" >&2; }
  source_build_archive musl "$MUSL_VERSION" >/dev/null
' _ "$root" 2>&1 >/dev/null)
[[ $(printf '%s\n' "$musl_urls" | wc -l) -eq 2 ]] || {
  printf 'musl must list two mirrors, got:\n%s\n' "$musl_urls" >&2
  exit 1
}
musl_fallback_url=$(printf '%s\n' "$musl_urls" | sed -n '2p')
[[ "$musl_fallback_url" == "https://deb.debian.org/debian/pool/main/m/musl/musl_${MUSL_VERSION}.orig.tar.gz" ]] || {
  printf 'musl fallback mirror is not the Debian .orig tarball:\n%s\n' "$musl_urls" >&2
  exit 1
}

# `tmux` must list a fallback mirror too: the PR's own arm64 leg failed
# downloading tmux 3.8 from GitHub (wget exit 8) while x86_64 fetched
# the same tarball. 3.8 is the current stable pin; a tmux bump updates
# the version here.
tmux_urls=$(bash -euc '
  source "$1/scripts/build_sources.sh"
  # Print the candidate URLs on stderr: stdout is discarded with the
  # archive name `source_build_archive` prints on success.
  download_verified() { shift 2; printf "%s\n" "$@" >&2; }
  source_build_archive tmux 3.8 >/dev/null
' _ "$root" 2>&1 >/dev/null)
[[ $(printf '%s\n' "$tmux_urls" | wc -l) -eq 2 ]] || {
  printf 'tmux must list two mirrors, got:\n%s\n' "$tmux_urls" >&2
  exit 1
}
tmux_fallback_url=$(printf '%s\n' "$tmux_urls" | sed -n '2p')
[[ "$tmux_fallback_url" == 'https://cdn.netbsd.org/pub/pkgsrc/distfiles/tmux-3.8.tar.gz' ]] || {
  printf 'tmux fallback mirror is not the NetBSD pkgsrc distfile:\n%s\n' "$tmux_urls" >&2
  exit 1
}

# Live mirror check (opt-in): fetch each fallback mirror's bytes and
# compare them against the pinned SHA-256. The string assertions above
# cannot catch a mistyped mirror URL — only a live fetch can. Run on
# mirror changes and musl/tmux bumps: LIVE_MIRROR_CHECK=1 bash
# tests/build_sources.sh. CI runs it as a non-blocking step, so a
# fallback-only outage never blocks a build.
if [[ -n "${LIVE_MIRROR_CHECK:-}" ]]; then
  (
    live_tmp=$(mktemp) || exit 1
    trap 'rm -f -- "$live_tmp"' EXIT
    wget --quiet --tries=2 --timeout=30 -O "$live_tmp" "$musl_fallback_url" || {
      printf 'live mirror check: could not fetch %s\n' "$musl_fallback_url" >&2
      exit 1
    }
    if command -v sha256sum >/dev/null 2>&1; then
      live_actual=$(sha256sum <"$live_tmp") || exit 1
    else
      live_actual=$(shasum -a 256 <"$live_tmp") || exit 1
    fi
    live_pin=$(source_pin musl "$MUSL_VERSION") || {
      printf 'live mirror check: no SHA-256 pin for musl %s\n' "$MUSL_VERSION" >&2
      exit 1
    }
    [[ ${live_actual%% *} == "$live_pin" ]] || {
      printf 'live mirror check: SHA-256 mismatch for %s\n' "$musl_fallback_url" >&2
      exit 1
    }
  )
  (
    live_tmp=$(mktemp) || exit 1
    trap 'rm -f -- "$live_tmp"' EXIT
    wget --quiet --tries=2 --timeout=30 -O "$live_tmp" "$tmux_fallback_url" || {
      printf 'live mirror check: could not fetch %s\n' "$tmux_fallback_url" >&2
      exit 1
    }
    if command -v sha256sum >/dev/null 2>&1; then
      live_actual=$(sha256sum <"$live_tmp") || exit 1
    else
      live_actual=$(shasum -a 256 <"$live_tmp") || exit 1
    fi
    live_pin=$(source_pin tmux 3.8) || {
      printf 'live mirror check: no SHA-256 pin for tmux 3.8\n' >&2
      exit 1
    }
    [[ ${live_actual%% *} == "$live_pin" ]] || {
      printf 'live mirror check: SHA-256 mismatch for %s\n' "$tmux_fallback_url" >&2
      exit 1
    }
  )
fi

printf '%s\n' 'Source download tests passed.'
