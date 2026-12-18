#!/usr/bin/env python3
"""Bundle and archive the optional zstd_stream GDExtension (issue #610).

`bundle` puts the built libraries, the `.gdextension` file, the license and
the third-party notices in `addons/signal_fish_native/`, and fails when a
library that the `.gdextension` names is missing. `archive` zips that folder
for a release, writes its sha256, and checks the zip the same way.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import TypedDict

ROOT = Path(__file__).resolve().parents[1]
GDEXTENSION = Path("native/signal_fish_native.gdextension")
MANIFEST = Path("native/Cargo.toml")
LICENSE_TEXTS = Path("native/licenses")
ADDON = "addons/signal_fish_native"
NOTICES = "THIRD_PARTY_NOTICES.txt"
LICENSE_PREFIXES = ("LICENSE", "LICENCE", "COPYING", "NOTICE")
LIBRARY_LINE = re.compile(r'[\w.]+\s*=\s*"res://addons/signal_fish_native/(bin/[^"/]+)"')
VERSION = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")
# Fixed zip entry times keep an archive byte-identical for the same input.
ZIP_TIME = (1980, 1, 1, 0, 0, 0)


class PackageError(Exception):
    pass


# The parts of `cargo metadata --format-version 1` that this script reads.
class Target(TypedDict):
    kind: list[str]


class DependencyKind(TypedDict):
    kind: str | None
    target: str | None


class Dependency(TypedDict):
    pkg: str
    dep_kinds: list[DependencyKind]


class Node(TypedDict):
    id: str
    deps: list[Dependency]


class Resolve(TypedDict):
    root: str
    nodes: list[Node]


class _PackageKeys(TypedDict):
    id: str
    name: str
    version: str
    targets: list[Target]
    manifest_path: str


class Package(_PackageKeys, total=False):
    license: str | None
    repository: str | None
    source: str | None


class Metadata(TypedDict):
    packages: list[Package]
    resolve: Resolve


def library_paths(gdextension: str) -> list[str]:
    """The `bin/...` paths that the `[libraries]` section names."""
    paths: set[str] = set()
    section = ""
    for line in gdextension.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith(";"):
            continue
        if stripped.startswith("["):
            section = stripped
            continue
        if section != "[libraries]":
            continue
        match = LIBRARY_LINE.fullmatch(stripped)
        if match is None:
            raise PackageError(f"unexpected [libraries] line: {stripped}")
        paths.add(match.group(1))
    if not paths:
        raise PackageError("the .gdextension names no libraries")
    return sorted(paths)


def linked_packages(metadata: Metadata) -> list[Package]:
    """The packages that the library links: the root's normal dependencies on
    any platform, without proc-macro crates (and what only they use)."""
    packages = {package["id"]: package for package in metadata["packages"]}
    nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
    root = metadata["resolve"]["root"]
    seen = {root}
    stack = [root]
    while stack:
        for dependency in nodes[stack.pop()]["deps"]:
            package_id = dependency["pkg"]
            if package_id in seen:
                continue
            if not any(kind["kind"] is None for kind in dependency["dep_kinds"]):
                continue
            if any("proc-macro" in target["kind"] for target in packages[package_id]["targets"]):
                continue
            seen.add(package_id)
            stack.append(package_id)
    seen.discard(root)
    return sorted(
        (packages[item] for item in seen), key=lambda item: (item["name"], item["version"])
    )


def license_files(package_dir: Path) -> list[Path]:
    """LICENSE, COPYING and NOTICE files at the package root and one folder down."""
    candidates = [*package_dir.glob("*"), *package_dir.glob("*/*")]
    return sorted(
        path
        for path in candidates
        if path.is_file() and path.name.upper().startswith(LICENSE_PREFIXES)
    )


def license_texts(package: Package, texts_dir: Path) -> list[tuple[str, str]]:
    """The package's own license files, or else the committed text for each
    license that its expression names (some crates ship no license file)."""
    package_dir = Path(package["manifest_path"]).parent
    files = license_files(package_dir)
    if files:
        return [
            (path.relative_to(package_dir).as_posix(), path.read_text(encoding="utf-8"))
            for path in files
        ]
    names = re.findall(r"[A-Za-z0-9.+-]+", package.get("license") or "")
    texts = [
        (f"{name}.txt", (texts_dir / f"{name}.txt").read_text(encoding="utf-8"))
        for name in names
        if name not in ("AND", "OR", "WITH") and (texts_dir / f"{name}.txt").is_file()
    ]
    if not texts:
        raise PackageError(
            f"{package['name']} {package['version']} ships no license file and "
            f"{texts_dir.as_posix()} has no text for {package.get('license')!r}"
        )
    return texts


def source(package: Package) -> str:
    """Where the package's source is: a git dependency names its commit."""
    origin = package.get("source") or ""
    if origin.startswith("git+"):
        url, _, commit = origin.removeprefix("git+").partition("#")
        return f"{url.partition('?')[0]} at commit {commit}"
    return str(package.get("repository") or f"https://crates.io/crates/{package['name']}")


def notices(packages: list[Package], texts_dir: Path) -> str:
    lines = [
        "Third-party software in the signal_fish_native libraries",
        "",
        "Each library in bin/ contains the Rust crates below and the Rust",
        "standard library (MIT OR Apache-2.0, https://github.com/rust-lang/rust).",
        "No crate is modified. The source of each crate is at its source URL,",
        "at the version given, and on crates.io for registry crates.",
    ]
    first_seen: dict[str, str] = {}
    for package in packages:
        lines += [
            "",
            "=" * 72,
            f"{package['name']} {package['version']}",
            f"License: {package.get('license') or 'see the text below'}",
            f"Source: {source(package)}",
        ]
        for name, text in license_texts(package, texts_dir):
            digest = hashlib.sha256(text.encode("utf-8")).hexdigest()
            if digest in first_seen:
                lines.append(f"{name}: the same text as {first_seen[digest]} above.")
                continue
            first_seen[digest] = f"{package['name']} {name}"
            lines += ["", f"--- {name} ---", "", text.rstrip()]
    return "\n".join(lines) + "\n"


def cargo_metadata(root: Path) -> Metadata:
    result = subprocess.run(  # noqa: S603
        [  # noqa: S607
            "cargo",
            "metadata",
            "--format-version",
            "1",
            "--locked",
            "--manifest-path",
            str(root / MANIFEST),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    metadata: Metadata = json.loads(result.stdout)
    return metadata


def required_members(root: Path) -> set[str]:
    names = library_paths((root / GDEXTENSION).read_text(encoding="utf-8"))
    fixed = (GDEXTENSION.name, "LICENSE", NOTICES)
    return {f"{ADDON}/{name}" for name in (*names, *fixed)}


def bundle(libraries: Path, output: Path, root: Path, notice_text: str) -> Path:
    """Build `output/addons/signal_fish_native` from a flat folder of libraries."""
    wanted = library_paths((root / GDEXTENSION).read_text(encoding="utf-8"))
    present = sorted(path.name for path in libraries.iterdir() if path.is_file())
    missing = sorted(path for path in wanted if Path(path).name not in present)
    if missing:
        raise PackageError(f"missing libraries: {', '.join(missing)}")
    unknown = sorted(set(present) - {Path(path).name for path in wanted})
    if unknown:
        raise PackageError(f"libraries that the .gdextension does not name: {', '.join(unknown)}")
    addon = output / ADDON
    if addon.exists():
        raise PackageError(f"{addon} already exists")
    (addon / "bin").mkdir(parents=True)
    for path in wanted:
        shutil.copyfile(libraries / Path(path).name, addon / path)
    shutil.copyfile(root / GDEXTENSION, addon / GDEXTENSION.name)
    shutil.copyfile(root / "LICENSE", addon / "LICENSE")
    (addon / NOTICES).write_text(notice_text, encoding="utf-8")
    return addon


def check_archive(archive: Path, root: Path) -> None:
    """Fail when the zip is damaged, lacks a file that the release needs, or
    holds a file outside the addon folder."""
    with zipfile.ZipFile(archive) as package:
        damaged = package.testzip()
        if damaged is not None:
            raise PackageError(f"{archive.name}: damaged entry {damaged}")
        members = {name for name in package.namelist() if not name.endswith("/")}
    missing = sorted(required_members(root) - members)
    if missing:
        raise PackageError(f"{archive.name} lacks: {', '.join(missing)}")
    stray = sorted(name for name in members if not name.startswith(f"{ADDON}/"))
    if stray:
        raise PackageError(f"{archive.name} has files outside {ADDON}: {', '.join(stray)}")


def archive(bundle_root: Path, version: str, output: Path, root: Path) -> tuple[Path, Path]:
    """Zip `bundle_root/addons/signal_fish_native` and write its sha256."""
    if VERSION.fullmatch(version) is None:
        raise PackageError("version must be a single vMAJOR.MINOR.PATCH token (e.g. v0.1.0)")
    addon = bundle_root / ADDON
    files = sorted(path for path in addon.rglob("*") if path.is_file())
    if not files:
        raise PackageError(f"{addon} has no files")
    name = f"signal-fish-godot-native-{version}.zip"
    target = output / name
    with zipfile.ZipFile(target, "w") as package:
        for path in files:
            entry = zipfile.ZipInfo(path.relative_to(bundle_root).as_posix(), ZIP_TIME)
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = 0o644 << 16
            package.writestr(entry, path.read_bytes())
    check_archive(target, root)
    checksum = output / f"{name}.sha256"
    digest = hashlib.sha256(target.read_bytes()).hexdigest()
    checksum.write_text(f"{digest}  {name}\n", encoding="utf-8")
    return target, checksum


class PackageNativeTests(unittest.TestCase):
    GDEXTENSION_TEXT = "\n".join(
        [
            "; comment",
            "[configuration]",
            'entry_symbol = "gdext_rust_init"',
            "",
            "[libraries]",
            'linux.x86_64 = "res://addons/signal_fish_native/bin/a.so"',
            'macos = "res://addons/signal_fish_native/bin/b.dylib"',
            'macos.debug = "res://addons/signal_fish_native/bin/b.dylib"',
            "",
            "[icons]",
            'Thing = "res://icon.svg"',
        ]
    )

    def make_root(self, folder: Path) -> Path:
        root = folder / "repo"
        (root / "native").mkdir(parents=True)
        (root / GDEXTENSION).write_text(self.GDEXTENSION_TEXT, encoding="utf-8")
        (root / "LICENSE").write_text("MIT License\n", encoding="utf-8")
        return root

    def make_libraries(self, folder: Path, *names: str) -> Path:
        libraries = folder / "libraries"
        libraries.mkdir()
        for name in names:
            (libraries / name).write_bytes(name.encode("utf-8"))
        return libraries

    def test_library_paths(self) -> None:
        self.assertEqual(library_paths(self.GDEXTENSION_TEXT), ["bin/a.so", "bin/b.dylib"])
        with self.assertRaisesRegex(PackageError, "unexpected"):
            library_paths('[libraries]\nlinux = "res://other/bin/a.so"')
        with self.assertRaisesRegex(PackageError, "no libraries"):
            library_paths("[configuration]\n")

    def test_repository_gdextension_names_every_platform(self) -> None:
        paths = library_paths((ROOT / GDEXTENSION).read_text(encoding="utf-8"))
        self.assertEqual(len(paths), 7)
        self.assertTrue((ROOT / LICENSE_TEXTS / "MPL-2.0.txt").is_file())

    def test_workflows_pin_the_crate_toolchain(self) -> None:
        manifest = (ROOT / MANIFEST).read_text(encoding="utf-8")
        match = re.search(r'^rust-version = "([0-9.]+)"$', manifest, re.MULTILINE)
        if match is None:
            self.fail("native/Cargo.toml has no rust-version")
        for workflow in ("native-build.yml", "native-extension.yml"):
            text = (ROOT / ".github/workflows" / workflow).read_text(encoding="utf-8")
            self.assertIn(f'RUSTUP_TOOLCHAIN: "{match.group(1)}"', text, workflow)

    def test_linked_packages(self) -> None:
        def package(name: str, kind: str = "lib") -> Package:
            return {
                "id": name,
                "name": name,
                "version": "1.0.0",
                "targets": [{"kind": [kind]}],
                "manifest_path": f"{name}/Cargo.toml",
            }

        def edge(name: str, kind: str | None = None) -> Dependency:
            return {"pkg": name, "dep_kinds": [{"kind": kind, "target": None}]}

        metadata: Metadata = {
            "packages": [
                package("root", "cdylib"),
                package("normal"),
                package("deep"),
                package("build"),
                package("dev"),
                package("macro", "proc-macro"),
                package("macro-only"),
            ],
            "resolve": {
                "root": "root",
                "nodes": [
                    {
                        "id": "root",
                        "deps": [
                            edge("normal"),
                            edge("build", "build"),
                            edge("dev", "dev"),
                            edge("macro"),
                        ],
                    },
                    {"id": "normal", "deps": [edge("deep")]},
                    {"id": "deep", "deps": [edge("root")]},
                    {"id": "build", "deps": []},
                    {"id": "dev", "deps": []},
                    {"id": "macro", "deps": [edge("macro-only")]},
                    {"id": "macro-only", "deps": []},
                ],
            },
        }
        names = [item["name"] for item in linked_packages(metadata)]
        self.assertEqual(names, ["deep", "normal"])

    def test_notices(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            texts = base / "texts"
            texts.mkdir()
            (texts / "MPL-2.0.txt").write_text("Mozilla Public License\n", encoding="utf-8")
            crates: list[Package] = []
            for name, files in (
                ("zstd", {"LICENSE": "BSD text", "vendor/COPYING": "GPL text"}),
                ("glam", {"LICENSE-MIT": "MIT text"}),
                ("libc", {"LICENSE-MIT": "MIT text", "src/lib.rs": "code"}),
                ("godot", {}),
            ):
                crate = base / name
                crate.mkdir()
                (crate / "Cargo.toml").write_text("", encoding="utf-8")
                for relative, text in files.items():
                    (crate / relative).parent.mkdir(parents=True, exist_ok=True)
                    (crate / relative).write_text(text, encoding="utf-8")
                license_name = "MPL-2.0" if name == "godot" else "MIT"
                crates.append(
                    {
                        "id": name,
                        "name": name,
                        "version": "1.0.0",
                        "targets": [{"kind": ["lib"]}],
                        "license": license_name,
                        "repository": f"https://example.com/{name}",
                        "manifest_path": str(crate / "Cargo.toml"),
                    }
                )
            text = notices(crates, texts)
            self.assertIn("zstd 1.0.0\nLicense: MIT\nSource: https://example.com/zstd", text)
            self.assertIn("--- LICENSE ---\n\nBSD text", text)
            self.assertIn("--- vendor/COPYING ---\n\nGPL text", text)
            self.assertIn("--- LICENSE-MIT ---\n\nMIT text", text)
            self.assertIn("LICENSE-MIT: the same text as glam LICENSE-MIT above.", text)
            self.assertIn("--- MPL-2.0.txt ---\n\nMozilla Public License", text)
            self.assertNotIn("code", text)
            crates[1]["source"] = "git+https://example.com/glam?rev=abc#abcdef"
            self.assertIn(
                "Source: https://example.com/glam at commit abcdef", notices(crates, texts)
            )
            crates[3]["license"] = "Unknown-1.0"
            with self.assertRaisesRegex(PackageError, "godot 1.0.0 ships no license file"):
                notices(crates, texts)

    def test_bundle_and_archive(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            root = self.make_root(base)
            libraries = self.make_libraries(base, "a.so", "b.dylib")
            output = base / "bundle"
            addon = bundle(libraries, output, root, "notices\n")
            self.assertEqual(
                sorted(path.relative_to(addon).as_posix() for path in addon.rglob("*")),
                [
                    "LICENSE",
                    NOTICES,
                    "bin",
                    "bin/a.so",
                    "bin/b.dylib",
                    "signal_fish_native.gdextension",
                ],
            )
            with self.assertRaisesRegex(PackageError, "already exists"):
                bundle(libraries, output, root, "notices\n")
            first = base / "first"
            second = base / "second"
            first.mkdir()
            second.mkdir()
            target, checksum = archive(output, "v1.2.3", first, root)
            again, _ = archive(output, "v1.2.3", second, root)
            self.assertEqual(target.name, "signal-fish-godot-native-v1.2.3.zip")
            self.assertEqual(target.read_bytes(), again.read_bytes())
            digest = hashlib.sha256(target.read_bytes()).hexdigest()
            self.assertEqual(checksum.read_text(encoding="utf-8"), f"{digest}  {target.name}\n")
            with zipfile.ZipFile(target) as package:
                self.assertEqual(sorted(package.namelist()), sorted(required_members(root)))
            with self.assertRaisesRegex(PackageError, "vMAJOR"):
                archive(output, "v1.2.3\nX=1", first, root)

    def test_bundle_refuses_missing_and_unknown_libraries(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            root = self.make_root(base)
            libraries = self.make_libraries(base, "a.so")
            with self.assertRaisesRegex(PackageError, "missing libraries: bin/b.dylib"):
                bundle(libraries, base / "out", root, "")
            (libraries / "b.dylib").write_bytes(b"b")
            (libraries / "c.dll").write_bytes(b"c")
            with self.assertRaisesRegex(PackageError, "does not name: c.dll"):
                bundle(libraries, base / "out", root, "")

    def test_check_archive_refuses_missing_and_stray_files(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            base = Path(folder)
            root = self.make_root(base)
            full = sorted(required_members(root))
            short = base / "short.zip"
            with zipfile.ZipFile(short, "w") as package:
                for name in full:
                    if not name.endswith("bin/b.dylib"):
                        package.writestr(name, "x")
            with self.assertRaisesRegex(PackageError, "lacks: addons/signal_fish_native/bin/b"):
                check_archive(short, root)
            stray = base / "stray.zip"
            with zipfile.ZipFile(stray, "w") as package:
                for name in [*full, "addons/signal_fish/plugin.cfg"]:
                    package.writestr(name, "x")
            with self.assertRaisesRegex(PackageError, "outside"):
                check_archive(stray, root)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    bundle_command = commands.add_parser("bundle", help="build addons/signal_fish_native")
    bundle_command.add_argument("--libraries", type=Path, required=True)
    bundle_command.add_argument("--output", type=Path, required=True)
    archive_command = commands.add_parser("archive", help="zip a bundle for a release")
    archive_command.add_argument("--bundle", type=Path, required=True)
    archive_command.add_argument("--version", required=True)
    archive_command.add_argument("--output", type=Path, default=Path())
    notices_command = commands.add_parser("notices", help="write the third-party notices")
    notices_command.add_argument("--output", type=Path, required=True)
    commands.add_parser("self-test")
    arguments = parser.parse_args()
    if arguments.command == "self-test":
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(PackageNativeTests)
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1
    try:
        if arguments.command == "bundle":
            text = notices(linked_packages(cargo_metadata(ROOT)), ROOT / LICENSE_TEXTS)
            addon = bundle(arguments.libraries, arguments.output, ROOT, text)
            print(f"bundled {addon}")
        elif arguments.command == "archive":
            target, checksum = archive(arguments.bundle, arguments.version, arguments.output, ROOT)
            print(f"wrote {target} and {checksum}")
        else:
            text = notices(linked_packages(cargo_metadata(ROOT)), ROOT / LICENSE_TEXTS)
            arguments.output.write_text(text, encoding="utf-8")
            print(f"wrote {arguments.output}")
    except (OSError, subprocess.CalledProcessError, ValueError, PackageError) as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
