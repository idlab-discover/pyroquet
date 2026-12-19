"""Small checks for historical evidence, partial runs and identity gates."""

import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from summarize import summarize


class TestEvidence(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.manifest = json.dumps(dict(cases=[dict(case="A", selected_compressed_bytes=9)]))
        (self.root / "manifest-at-launch.json").write_text(self.manifest)
        self.sha = hashlib.sha256(self.manifest.encode()).hexdigest()
        self.write("run-identity.json", dict(baseline_sha256="loader", manifest_sha256=self.sha))
        self.write("identity.json", dict(binary_sha256="loader", manifest_sha256=self.sha))
        self.reference = dict(
            case="A", dump_sha256={"x": "bits"}, status="validated", materialized_output_bytes=48
        )
        self.write("results.json", dict(results=[self.reference]))
        self.rows = [
            dict(
                case="A",
                engine=engine,
                round=r,
                samples_ns=[ns],
                accepted=keep,
                peak_rss_kib=1,
                io={},
            )
            for engine, r, ns, keep in [
                ("pyroquet", 3, 5, True),
                ("pyroquet", 5, 1, False),
                ("pyroquet", 6, 9, True),
                ("arrow", 3, 7, True),
                ("arrow", 5, 6, True),
                ("arrow", 6, 2, False),
                ("duckdb", 6, 3, False),
            ]
        ]
        self.write("samples.json", self.rows)

    def write(self, name, data):
        (self.root / name).write_text(json.dumps(data))

    def test_compare_only_matched_accepted_rounds(self):
        (case,) = summarize(self.root, self.root)
        self.assertEqual(case["engines"]["pyroquet"]["accepted"], 2)
        self.assertAlmostEqual(case["engines"]["pyroquet"]["median_ms"], 7e-6)
        self.assertEqual(
            case["paired_rounds"]["arrow"], {"accepted_pairs": 1, "pyroquet_faster": 1}
        )
        self.assertNotIn("median_ms", case["engines"]["duckdb"])

    def test_validation_must_identify_this_binary_manifest_and_worker_count(self):
        for changed in [
            dict(binary_sha256="other"),
            dict(manifest_sha256="other"),
            dict(workers=2),
        ]:
            identity = dict(binary_sha256="loader", manifest_sha256=self.sha)
            self.write("identity.json", identity | changed)
            with self.assertRaises(ValueError):
                summarize(self.root, self.root)

    def test_failed_oracle_is_not_a_pass(self):
        self.reference["status"] = "validated_with_known_oracle_failure"
        self.write("results.json", dict(results=[self.reference]))
        with self.assertRaises(ValueError):
            summarize(self.root, self.root)

    def test_duplicate_round_and_missing_candidate_identity(self):
        self.write("samples.json", self.rows + self.rows[:1])
        with self.assertRaises(ValueError):
            summarize(self.root, self.root)
        self.write(
            "run-identity.json",
            dict(baseline_sha256="loader", candidate_sha256="other", manifest_sha256=self.sha),
        )
        with self.assertRaises(ValueError):
            summarize(self.root, self.root)


if __name__ == "__main__":
    unittest.main()
