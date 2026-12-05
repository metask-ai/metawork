"""Exercise the release CLI with four synthetic archives and a controlled GET."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().with_name("manifest.py")
RECORDS = SCRIPT.parents[2] / "build_support/office-python-packages.json"


class ReleaseManifestTest(unittest.TestCase):
    def test_replace_only_after_the_final_archive_matches(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            records = json.loads(RECORDS.read_text())
            for record in records:
                data = record["target"].encode()
                record.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest(), notarized=True)
                (root / record["url"].rsplit("/", 1)[1]).write_bytes(data)
                (root / (record["target"] + ".json")).write_text(json.dumps(record))

            # Only this subprocess gets a test transport. The verifier still
            # computes the hash and length from every actual response body.
            fixture = root / "fetch.mjs"
            fixture.write_text("""
const responses = JSON.parse(process.env.FIXTURE_RESPONSES);
globalThis.fetch = async (url) => new Response(responses[url]);
""")
            responses = {r["url"]: r["target"] for r in records}
            env = {**os.environ, "NODE_OPTIONS": "--import=" + fixture.as_uri()}
            output = root / "manifest.json"
            command = [sys.executable, str(SCRIPT), str(root), str(output), "--release"]
            subprocess.run(command, env={**env, "FIXTURE_RESPONSES": json.dumps(responses)}, check=True)
            self.assertEqual(json.loads(output.read_text()), records)

            responses[records[-1]["url"]] = "x" * records[-1]["bytes"]
            env["FIXTURE_RESPONSES"] = json.dumps(responses)
            previous = output.read_bytes()
            for exists in (True, False):
                if not exists:
                    output.unlink()
                result = subprocess.run(command, env=env, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(records[-1]["target"] + ": expected", result.stderr)
                if exists:
                    self.assertEqual(output.read_bytes(), previous)
                else:
                    self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
