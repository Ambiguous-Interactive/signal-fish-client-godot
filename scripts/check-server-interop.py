#!/usr/bin/env python3
"""Run the compact frame and codec drill against a pinned server release.

Issues #600 and #601: signal-fish-server 0.16.3 is the first release with
compact game-data frames (server #2049) and game-data codecs (server #2057).
Both switches are off by default, so the server runs with both on. The drill
runs in a fresh project copy; --native installs the zstd_stream GDExtension
first, and the drill then fails when the library does not load.
"""

from __future__ import annotations

import argparse
import contextlib
import hashlib
import importlib.util
import os
import platform
import secrets
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
from collections.abc import Iterator
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location(
    "runtime_godot", ROOT / "scripts/run-runtime-godot.py"
)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("Could not load the Godot project helpers")
runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime)

SERVER_VERSION = "0.16.3"
RELEASE_BASE = (
    "https://github.com/Ambiguous-Interactive/signal-fish-server/releases/download/"
    f"v{SERVER_VERSION}"
)
# Release assets and the sha256 values that the release publishes beside them.
SERVER_ARCHIVES = {
    "x86_64": (
        f"signal-fish-server-v{SERVER_VERSION}-x86_64-unknown-linux-gnu",
        "4c1b3c530188a75618e9f98ebbaa7a328fb4a7fc835e014c57e72ebb9fec088f",
    ),
    "aarch64": (
        f"signal-fish-server-v{SERVER_VERSION}-aarch64-unknown-linux-gnu",
        "ce67c2c6b1c4be7c9dd63a4cd3299a21407dbca549348da9f5066a00bebc7576",
    ),
}
MACHINES = {"x86_64": "x86_64", "AMD64": "x86_64", "aarch64": "aarch64", "arm64": "aarch64"}
SERVER_ENV = {
    "SIGNAL_FISH__PROTOCOL__ENABLE_COMPACT_GAME_DATA": "true",
    "SIGNAL_FISH__PROTOCOL__ENABLE_GAME_DATA_CODECS": "true",
    "RUST_LOG": "warn",
}
DRILL = "tests/smoke/run_compact_codec_interop.gd"
SUCCESS_LINE = "INTEROP_PASS"
DRILL_TIMEOUT_SECONDS = 300
HEALTH_TIMEOUT_SECONDS = 30.0


def cache_dir() -> Path:
    base = os.environ.get("RUNNER_TEMP") or tempfile.gettempdir()
    return Path(base) / "signal-fish-server-interop"


def file_sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch_server(cache: Path) -> Path:
    """Download, check and unpack the pinned release for this machine."""
    machine = MACHINES.get(platform.machine())
    if not sys.platform.startswith("linux") or machine is None:
        raise RuntimeError(f"no pinned server release for {sys.platform} {platform.machine()}")
    stem, checksum = SERVER_ARCHIVES[machine]
    archive = cache / f"{stem}.tar.gz"
    if not archive.is_file() or file_sha256(archive) != checksum:
        cache.mkdir(parents=True, exist_ok=True)
        url = f"{RELEASE_BASE}/{stem}.tar.gz"
        print(f"server-interop: downloading {url}", flush=True)
        partial = archive.with_name(f"{archive.name}.{os.getpid()}.part")
        with (
            urllib.request.urlopen(url, timeout=60) as response,  # noqa: S310 - pinned constant
            partial.open("wb") as sink,
        ):
            shutil.copyfileobj(response, sink)
        if file_sha256(partial) != checksum:
            partial.unlink()
            raise RuntimeError(f"{archive.name} does not match the pinned sha256")
        os.replace(partial, archive)
    # The extract path carries the checksum, so a new pin never runs old bytes.
    binary = cache / f"{stem}-{checksum[:12]}" / "signal-fish-server"
    if not binary.is_file():
        binary.parent.mkdir(parents=True, exist_ok=True)
        with tarfile.open(archive) as bundle:
            member = bundle.getmember(f"{stem}/signal-fish-server")
            source = bundle.extractfile(member) if member.isfile() else None
            if source is None:
                raise RuntimeError("the release archive has no server binary")
            partial = binary.with_name(f"{binary.name}.{os.getpid()}.part")
            with source, partial.open("wb") as sink:
                shutil.copyfileobj(source, sink)
            partial.chmod(0o755)
            os.replace(partial, binary)
    return binary


def server_version(binary: Path) -> str:
    result = subprocess.run(  # noqa: S603
        [str(binary), "--version"], check=False, capture_output=True, text=True, timeout=30
    )
    return result.stdout.strip()


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port: int = probe.getsockname()[1]
        return port


@contextlib.contextmanager
def running_server(
    binary: Path, port: int, log: Path, app_id: str
) -> Iterator[subprocess.Popen[bytes]]:
    # The server listens on every interface and has no bind setting, so it keeps
    # the release's secure defaults (app-ID allowlist and metrics auth on). Only
    # this run's random app ID can join.
    allowed = f'[{{"app_id":"{app_id}","app_name":"godot-interop"}}]'
    env = {
        **os.environ,
        **SERVER_ENV,
        "SIGNAL_FISH__PORT": str(port),
        "SIGNAL_FISH__SECURITY__ALLOWED_APPS": allowed,
        # Metrics auth needs a token; the drill never reads metrics.
        "SIGNAL_FISH__SECURITY__METRICS_AUTH_TOKEN": secrets.token_hex(32),
    }
    # An empty working directory: the server reads config.json from it.
    with (
        tempfile.TemporaryDirectory(prefix="signal-fish-server.") as workdir,
        log.open("wb") as sink,
    ):
        process = subprocess.Popen(  # noqa: S603
            [str(binary)], cwd=workdir, env=env, stdout=sink, stderr=subprocess.STDOUT
        )
        try:
            wait_healthy(process, port)
            yield process
        finally:
            process.terminate()
            try:
                process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def wait_healthy(process: subprocess.Popen[bytes], port: int) -> None:
    url = f"http://127.0.0.1:{port}/v2/health"
    deadline = time.monotonic() + HEALTH_TIMEOUT_SECONDS
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"the server exited with code {process.returncode}")
        with contextlib.suppress(OSError), urllib.request.urlopen(url, timeout=2) as response:
            if response.status == 200:
                return
        time.sleep(0.2)
    raise RuntimeError(f"the server did not answer {url}")


def run_drill(godot: str, port: int, library: Path | None, app_id: str) -> tuple[int, str]:
    env = dict(os.environ)
    env.pop("SF_EXPECT_NATIVE", None)
    if library is not None:
        env["SF_EXPECT_NATIVE"] = "1"
    with tempfile.TemporaryDirectory(
        prefix="signal-fish-server-interop.",
        dir=os.environ.get("RUNNER_TEMP") or tempfile.gettempdir(),
    ) as parent_name:
        parent = Path(parent_name)
        archive = parent / "proj.tar"
        status, output = runtime.make_archive(archive)
        if status != 0:
            return status, output
        project = runtime.copy_project(parent, archive, None)
        if library is not None:
            runtime.install_native(project, library)
        command = [godot, "--headless", "--path", str(project), "--script", DRILL]
        command += ["--", f"ws://127.0.0.1:{port}", app_id]
        try:
            result = subprocess.run(  # noqa: S603
                command,
                check=False,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                env=env,
                timeout=DRILL_TIMEOUT_SECONDS,
            )
        except subprocess.TimeoutExpired as exc:
            partial = exc.stdout.decode(errors="replace") if exc.stdout else ""
            return 1, partial + f"\nthe drill did not finish in {DRILL_TIMEOUT_SECONDS} s\n"
        return result.returncode, result.stdout.decode(errors="replace")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--native", type=Path, help="zstd_stream GDExtension library to install")
    parser.add_argument(
        "--server-binary", type=Path, help="use this server, not the pinned release"
    )
    parser.add_argument("--godot", default=shutil.which("godot") or "godot", help="Godot binary")
    parser.add_argument("--cache", type=Path, default=cache_dir(), help="release download cache")
    args = parser.parse_args()
    library: Path | None = args.native.resolve() if args.native else None
    if library is not None and not library.is_file():
        print(f"server-interop: no library at {library}", file=sys.stderr)
        return 2
    try:
        # Absolute: the server starts in its own temporary working directory.
        binary = (args.server_binary or fetch_server(args.cache)).resolve()
    except (OSError, RuntimeError, KeyError, tarfile.TarError, urllib.error.URLError) as exc:
        print(f"server-interop: server setup failed: {exc}", file=sys.stderr)
        return 1
    version = server_version(binary)
    print(f"server-interop: {version} ({binary})", flush=True)
    if args.server_binary is None and version != f"signal-fish-server {SERVER_VERSION}":
        print(f"server-interop: expected server {SERVER_VERSION}", file=sys.stderr)
        return 1
    print(f"server-interop: native extension {library or 'off'}", flush=True)
    port = free_port()
    app_id = f"godot-interop-{secrets.token_hex(8)}"
    with tempfile.TemporaryDirectory(prefix="signal-fish-server-log.") as log_dir:
        log = Path(log_dir) / "server.log"
        try:
            with running_server(binary, port, log, app_id):
                status, output = run_drill(args.godot, port, library, app_id)
        except (OSError, RuntimeError) as exc:
            status, output = 1, f"server-interop: {exc}\n"
        print(output, end="")
        failed = status != 0 or SUCCESS_LINE not in output or "SCRIPT ERROR" in output
        if failed:
            print("server-interop: FAILED; server log tail:", file=sys.stderr)
            lines = log.read_text(errors="replace").splitlines() if log.is_file() else []
            for line in lines[-40:]:
                print(line, file=sys.stderr)
            return 1
    print("server-interop: passed", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
