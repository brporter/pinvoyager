from pathlib import Path
import tempfile
import unittest

from rust_coverage import executable_sources, read_coverage, uncovered_lines


class RustCoverageTests(unittest.TestCase):
    def test_counts_each_source_line_once_even_across_binaries(self):
        report = """SF:src/lib.rs
DA:1,0
DA:2,2
LF:3
LH:2
end_of_record
SF:src/lib.rs
DA:1,3
DA:2,0
end_of_record"""
        lines = read_coverage(report.splitlines(), {Path("src/lib.rs")})
        self.assertEqual(len(lines), 2)
        self.assertEqual(uncovered_lines(lines), [])

    def test_identical_line_numbers_in_different_files_are_independent(self):
        report = """SF:a.rs
DA:9,100
end_of_record
SF:b.rs
DA:9,0
end_of_record"""
        # All records count, including a newly generated module.
        lines = read_coverage(report.splitlines(), {Path("a.rs")})
        self.assertEqual(uncovered_lines(lines), [(Path("b.rs"), 9)])

    def test_rejects_empty_truncated_or_invalid_data(self):
        for report in (
            "",
            "SF:a.rs\nend_of_record",
            "SF:a.rs\nDA:1,1",
            "DA:1,1\nend_of_record",
            "SF:a.rs\nDA:1,-1\nend_of_record",
            "SF:a.rs\nDA:0,1\nend_of_record",
            "SF:a.rs\nDA:1,1\nSF:b.rs\nDA:2,1\nend_of_record",
        ):
            with self.subTest(report=report), self.assertRaises(ValueError):
                read_coverage(report.splitlines(), {Path("a.rs")})

    def test_missing_module_with_executable_code_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            src = root / "crates/api/src"
            src.mkdir(parents=True)
            (src / "lib.rs").write_text("mod upload;\n")
            (src / "upload.rs").write_text("pub(crate) async fn enqueue() {}\n")
            (src / "upload_tests.rs").write_text("#[test] fn works() {}\n")
            required = executable_sources(root)
            self.assertEqual(required, {src / "upload.rs"})
            with self.assertRaisesRegex(ValueError, "upload.rs"):
                read_coverage(["SF:other.rs", "DA:1,1", "end_of_record"], required)
