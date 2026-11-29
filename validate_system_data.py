"""Validate timestamp ordering, cadence and numeric PSI counters in a collected CSV."""
import argparse
import csv
from pathlib import Path


def validate(path):
    previous = None
    rows = 0
    counters = {}
    gaps = 0
    with path.open(newline="", encoding="utf-8-sig") as handle:
        reader = csv.DictReader(handle)
        if "monotonic_timestamp_ns" not in (reader.fieldnames or []):
            raise ValueError("Missing monotonic timestamp")
        for row in reader:
            stamp = int(row["monotonic_timestamp_ns"])
            if previous is not None:
                if stamp <= previous:
                    raise ValueError("Timestamps must strictly increase")
                gaps += stamp - previous > 1_500_000_000
            for key, value in row.items():
                if key and key.endswith("_total_us") and value:
                    count = int(value)
                    if count < counters.get(key, 0):
                        raise ValueError(f"Counter reset: {key}")
                    counters[key] = count
            previous = stamp
            rows += 1
    if rows < 2:
        raise ValueError("Need at least two samples")
    return {"rows": rows, "gaps_over_1_5_seconds": gaps, "psi_counters": list(counters)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    args = parser.parse_args()
    try:
        print(validate(args.csv))
    except (OSError, ValueError) as error:
        parser.exit(1, f"Validation failed: {error}\n")
