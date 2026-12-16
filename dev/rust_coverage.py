"""Run workspace tests and require a positive hit count for every Rust source line."""

from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]


def executable_sources(root: Path) -> set[Path]:
    # Detect absent modules independently of the coverage report. A module
    # containing only declarations and re-exports may have no counters.
    return {
        path for path in root.glob("crates/*/src/**/*.rs")
        if not path.name.endswith("_tests.rs")
        and re.search(r"\bfn\s+\w+", path.read_text(encoding="utf-8"))
    }


def read_coverage(records, required_sources: set[Path]) -> dict[tuple[Path, int], int]:
    """Combine every LCOV DA record by source location across test executables."""
    lines = {}
    measured = set()
    source = None
    for record in records:
        row = record.strip()
        if row.startswith("SF:"):
            if source is not None or not row[3:]:
                raise ValueError(f"Invalid source record: {row}")
            source = Path(row[3:])
            has_data = False
        elif row.startswith("DA:"):
            if source is None:
                raise ValueError("Line data outside a source record")
            number, hits = map(int, row[3:].split(","))
            if number < 1 or hits < 0:
                raise ValueError(f"Invalid line data: {row}")
            key = (source, number)
            lines[key] = lines.get(key, 0) + hits
            has_data = True
        elif row == "end_of_record":
            if source is None or not has_data:
                raise ValueError(f"Missing line data for {source}")
            measured.add(source)
            source = None
    if source is not None or not lines:
        raise ValueError("Truncated or empty coverage report")
    missing = required_sources - measured
    if missing:
        raise ValueError("Missing Rust instrumentation: " + ", ".join(map(str, sorted(missing))))
    return lines


def uncovered_lines(lines):
    return sorted(location for location, hits in lines.items() if hits == 0)


def main() -> int:
    # Keep LLVM's original summary and its function and region gates.
    subprocess.run(["cargo", "coverage", "--", "--test-threads=1"], cwd=ROOT, check=True)
    report = ROOT / "backend-coverage.lcov"
    subprocess.run(
        ["cargo", "llvm-cov", "report", "--lcov", "--output-path", str(report)],
        cwd=ROOT, check=True,
    )
    with report.open(encoding="utf-8") as records:
        lines = read_coverage(records, executable_sources(ROOT))
    missing = uncovered_lines(lines)
    print(f"Rust source lines covered: {len(lines) - len(missing)}/{len(lines)} (required 100%)")
    for path, number in missing:
        print(f"Uncovered: {path}:{number}", file=sys.stderr)
    return int(bool(missing))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
