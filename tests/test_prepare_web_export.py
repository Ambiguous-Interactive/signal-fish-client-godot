"""Verify web export preparation rejects import errors that exit zero."""

import importlib.util
import io
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from typing import cast
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/prepare-web-export.py"
SPEC = importlib.util.spec_from_file_location("prepare_web_export", SCRIPT)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("could not load web export preparation script")
prepare_web_export = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(prepare_web_export)


class PrepareWebExportTests(unittest.TestCase):
    def setUp(self) -> None:
        self.stdout = io.StringIO()
        self.stderr = io.StringIO()
        self.calls: list[list[str]] = []
        self.import_output = ""
        self.import_stderr = ""
        self.import_returncode = 0

    def run_prepare(self) -> int:
        with (
            tempfile.TemporaryDirectory() as temporary,
            patch.object(prepare_web_export, "WEB_ROOT", Path(temporary) / "web"),
            patch.object(prepare_web_export, "CERT_ROOT", Path(temporary) / "certs"),
            patch.object(
                prepare_web_export.shutil,
                "which",
                side_effect=lambda name: f"/fake/{name}",
            ),
            patch.object(prepare_web_export.subprocess, "run", side_effect=self.fake_run),
            redirect_stdout(self.stdout),
            redirect_stderr(self.stderr),
        ):
            return cast(int, prepare_web_export.main())

    def fake_run(self, command: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
        self.calls.append(command)
        if "--import" in command:
            self.assertIs(_kwargs.get("capture_output"), True)
            self.assertIs(_kwargs.get("text"), True)
            return subprocess.CompletedProcess(
                command,
                self.import_returncode,
                stdout=self.import_output,
                stderr=self.import_stderr,
            )
        if "--export-release" in command:
            destination = Path(command[-1])
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_text("index", encoding="ascii")
            (destination.parent / "index.wasm").write_bytes(b"wasm")
        return subprocess.CompletedProcess(command, 0, stdout="", stderr="")

    def commands(self, marker: str) -> list[list[str]]:
        return [command for command in self.calls if marker in command]

    def test_import_error_that_exits_zero_stops_before_export(self) -> None:
        self.import_stderr = "ERROR: failed to import broken asset\n"

        self.assertEqual(self.run_prepare(), 1)
        self.assertEqual(len(self.commands("--import")), 1)
        self.assertEqual(self.commands("--export-release"), [])
        self.assertIn("failed to import broken asset", self.stderr.getvalue())

    def test_script_error_that_exits_zero_stops_before_export(self) -> None:
        self.import_output = "SCRIPT ERROR: Parse Error\n"

        self.assertEqual(self.run_prepare(), 1)
        self.assertEqual(self.commands("--export-release"), [])

    def test_nonzero_import_stops_before_export(self) -> None:
        self.import_returncode = 1
        self.import_stderr = "engine crashed\n"

        self.assertEqual(self.run_prepare(), 1)
        self.assertEqual(self.commands("--export-release"), [])
        self.assertIn("engine crashed", self.stderr.getvalue())

    def test_clean_import_reaches_export_and_certificate(self) -> None:
        self.import_output = "Godot Engine v4.3.0-stable\n"

        self.assertEqual(self.run_prepare(), 0)
        self.assertEqual(len(self.commands("--import")), 1)
        self.assertEqual(len(self.commands("--export-release")), 1)
        self.assertEqual(len(self.commands("/fake/openssl")), 1)
        self.assertIn("web export: index.html", self.stdout.getvalue())


if __name__ == "__main__":
    unittest.main()
