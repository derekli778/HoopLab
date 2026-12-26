#!/usr/bin/env python3
"""HoopLab development timeline.

docs/timeline.csv is the source of truth. The Google Sheet mirrors it:
https://docs.google.com/spreadsheets/d/1Z5PBdasw7p_a1mfepl6HTvTPSzBjau8YQRkn3ER64r4/edit

Usage:
    scripts/timeline.py add --area Live --what "Added the make detector."
    scripts/timeline.py add --area Live --what "..." --status "In progress" --notes "..."
    scripts/timeline.py pending      # rows not yet copied into the Google Sheet
    scripts/timeline.py mark-synced  # call after pasting pending rows into the sheet
"""

import argparse
import csv
import datetime
import io
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
CSV_PATH = ROOT / "docs" / "timeline.csv"
SYNC_PATH = ROOT / "docs" / ".timeline_synced"
SHEET_URL = (
    "https://docs.google.com/spreadsheets/d/"
    "1Z5PBdasw7p_a1mfepl6HTvTPSzBjau8YQRkn3ER64r4/edit"
)

HEADER = [
    "Date", "Status", "Area", "What We Did", "Commit Message", "Author",
    "Commit", "Files Changed", "Lines Added", "Lines Removed", "Notes",
]


def git(*args, default=""):
    try:
        return subprocess.check_output(
            ["git", "-C", str(ROOT), *args], text=True, stderr=subprocess.DEVNULL
        ).strip()
    except (subprocess.CalledProcessError, OSError):
        return default


def default_author():
    """git config is not set in this repo, so fall back to the last commit's author."""
    return (
        git("config", "user.name")
        or git("log", "-1", "--format=%an")
        or "unknown"
    )


def read_rows():
    if not CSV_PATH.exists():
        return []
    with CSV_PATH.open(newline="") as fh:
        return list(csv.reader(fh))[1:]


def synced_count():
    if SYNC_PATH.exists():
        try:
            return int(SYNC_PATH.read_text().strip())
        except ValueError:
            pass
    return 0


def cmd_add(args):
    rows = read_rows()
    row = [
        args.date or datetime.date.today().isoformat(),
        args.status,
        args.area,
        args.what,
        args.message or "",
        args.author or default_author(),
        args.commit or "",
        args.files or "",
        args.added or "",
        args.removed or "",
        args.notes or "",
    ]
    write_header = not CSV_PATH.exists()
    CSV_PATH.parent.mkdir(parents=True, exist_ok=True)
    with CSV_PATH.open("a", newline="") as fh:
        writer = csv.writer(fh)
        if write_header:
            writer.writerow(HEADER)
        writer.writerow(row)
    print(f"Logged row {len(rows) + 1}: {row[0]} | {row[2]} | {row[3]}")
    print(f"{len(read_rows()) - synced_count()} row(s) pending sync to the sheet.")


def cmd_pending(args):
    rows = read_rows()
    pending = rows[synced_count():]
    if not pending:
        print("Nothing pending - the sheet is up to date.")
        return
    print(f"{len(pending)} row(s) to paste into {SHEET_URL}\n")
    buf = io.StringIO()
    csv.writer(buf, delimiter="\t").writerows(pending)
    sys.stdout.write(buf.getvalue())


def cmd_mark_synced(args):
    total = len(read_rows())
    SYNC_PATH.write_text(f"{total}\n")
    print(f"Marked {total} row(s) as synced to the sheet.")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)

    add = sub.add_parser("add", help="append a timeline entry")
    add.add_argument("--area", required=True,
                     help="Live, Analysis, Detection, UI, Video, ML Model, Release, ...")
    add.add_argument("--what", required=True,
                     help="plain-English description of what was done and why")
    add.add_argument("--status", default="Committed",
                     help="Committed, In progress, Experiment (default: Committed)")
    add.add_argument("--date")
    add.add_argument("--message", help="commit message, if there is one")
    add.add_argument("--author")
    add.add_argument("--commit", help="short commit hash")
    add.add_argument("--files")
    add.add_argument("--added")
    add.add_argument("--removed")
    add.add_argument("--notes")
    add.set_defaults(func=cmd_add)

    sub.add_parser("pending", help="show rows not yet in the sheet").set_defaults(func=cmd_pending)
    sub.add_parser("mark-synced", help="record that the sheet is caught up").set_defaults(func=cmd_mark_synced)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
