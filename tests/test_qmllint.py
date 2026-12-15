import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHELL = Path("/usr/share/omarchy/shell")
QMLLINT = Path("/usr/lib/qt6/bin/qmllint")


def shell_owned_missing_property(source, column):
    before_member = source[:column - 1]
    return re.search(r"\b(?:bar|Style)(?:\.[A-Za-z_]\w*)*\.$", before_member) is not None


@unittest.skipUnless(SHELL.is_dir(), "Omarchy shell is not installed")
class QmlLintTest(unittest.TestCase):
    def test_strict_lint_has_only_shell_missing_property_warnings(self):
        if not QMLLINT.exists():
            self.skipTest("qmllint is not installed")

        with tempfile.TemporaryDirectory() as tmp:
            os.symlink(SHELL, Path(tmp) / "qs")
            files = sorted(path.name for path in ROOT.glob("*.qml")) + ["tests/tst_model.qml"]
            result = subprocess.run(
                [str(QMLLINT), "--json", "-", "-I", tmp, "-I", str(SHELL)] + files,
                cwd=ROOT,
                capture_output=True,
                text=True,
            )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        report = json.loads(result.stdout)
        problems = []
        for linted in report["files"]:
            filename = linted["filename"]
            path = Path(filename)
            if not path.is_absolute():
                path = ROOT / path
            source_lines = path.read_text().splitlines()
            for warning in linted["warnings"]:
                line = warning["line"]
                source = source_lines[line - 1] if 0 < line <= len(source_lines) else ""
                if warning["id"] == "missing-property" and shell_owned_missing_property(source, warning["column"]):
                    continue
                problems.append(
                    f"{filename}:{line}:{warning['column']}: [{warning['id']}] {warning['message']}\n{source}"
                )

        self.assertEqual(problems, [], "\n\n".join(problems))


if __name__ == "__main__":
    unittest.main()
