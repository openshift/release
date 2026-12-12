#!/usr/bin/env python3

"""Distribute periodic job cron schedules deterministically.

For every test in the YAML job files found under a given
directory whose job name matches a supplied pattern, a deterministic cron
schedule is derived by hashing ``<filename>:<job-name>`` and updated in place.

The hashing/redistribution behaviour:
    - minute, hour and day-of-week are derived from slices of an md5 hash
    - hours clustering around midday (10-14) are pushed to off-peak slots
    - heavily loaded weekdays are redistributed toward the weekend

Usage:
    job_cron_scheduler.py --dir <directory> --pattern <regex> [--dry-run]

--pattern is a regex matched case-insensitively against each job's "as:" name.

IMPORTANT: if the pattern starts with a dash (e.g. "-aws-"), you MUST use the
"--pattern=<value>" form. Without the "=", argparse treats the leading dash as
the start of another option flag and fails with:
    error: argument --pattern: expected one argument
This is a standard argparse limitation for any option value beginning with "-".

Examples:
    # Preview changes for all AWS jobs under the release config directory
    job_cron_scheduler.py \\
        --dir ci-operator/config/openshift/release \\
        --pattern aws --dry-run

    # Pattern starting with a dash: use the "--pattern=..." form (note the "=")
    job_cron_scheduler.py \\
        --dir ci-operator/config/openshift/release \\
        --pattern="-aws-" --dry-run

    # Print the cron for a single filename/job-name pair
    job_cron_scheduler.py --job-name e2e-aws-ovn --filename openshift-release-main__ci-4.18.yaml
"""

import argparse
import hashlib
import re
import sys
from pathlib import Path

import yaml


def job_to_cron(job_name, filename=None):
    """Convert a job name (and optional filename) to a distributed cron schedule.

    Returns a cron string in the form ``"minute hour * * day-of-week"``.

    The filename is included in the hash so that the same job name in different
    files (e.g. across releases/branches) gets a distinct start time.
    """
    if not job_name:
        raise ValueError("Job name required")

    hash_input = f"{filename}:{job_name}" if filename else job_name
    digest = hashlib.md5(hash_input.encode()).hexdigest()

    # Minute (0-59) - first 8 hex chars
    minute = int(digest[0:8], 16) % 60

    # Hour (0-23) - next 8 hex chars
    base_hour = int(digest[8:16], 16) % 24

    # Load balancing: redistribute hours that cluster around midday (10-14).
    hash_adjust = int(digest[16:20], 16)
    hour = base_hour
    if 10 <= base_hour <= 14:
        off_peak_hours = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9,
                          15, 16, 17, 18, 19, 20, 21, 22, 23]
        hour = off_peak_hours[hash_adjust % len(off_peak_hours)]

    # Day of week (0=Sunday .. 6=Saturday) - chars 20:28
    base_day = int(digest[20:28], 16) % 7

    # Weekend favouring: redistribute overloaded weekdays toward the weekend.
    hash_weekend = int(digest[24:28], 16)
    day = base_day

    if base_day == 2:
        # Tuesday is heavily overloaded - redistribute 80% to the weekend.
        if (hash_weekend % 10) < 8:
            # Prefer Saturday (6) over Sunday (0).
            day = 0 if (hash_weekend % 3) == 0 else 6
    elif base_day == 1:
        # Monday is moderately loaded - redistribute 50% to the weekend.
        if (hash_weekend % 10) < 5:
            day = 0 if (hash_weekend % 2) == 0 else 6
    elif base_day == 4:
        # Thursday is moderately loaded - redistribute 40% to the weekend.
        if (hash_weekend % 10) < 4:
            day = 0 if (hash_weekend % 2) == 0 else 6
    # Wednesday (3), Friday (5) and weekends (0, 6) are kept as-is.

    return f"{minute} {hour} * * {day}"


def job_name_matches(job_name, pattern):
    """Return True if the job name matches the (case-insensitive) regex pattern."""
    return re.search(pattern, job_name, re.IGNORECASE) is not None


def process_yaml_file(file_path, pattern, dry_run=False):
    """Process a single YAML file and update matching job cron schedules."""
    print(f"\nProcessing: {file_path}")

    with open(file_path, 'r', encoding='utf-8') as f:
        original_content = f.read()

    data = yaml.safe_load(original_content)

    if not data or 'tests' not in data:
        print(f"  No tests found in {file_path}")
        return 0

    updates_made = 0
    updates_map = {}  # (job_name, old_cron) -> new_cron

    # Use the bare filename for hashing to differentiate releases/branches.
    filename = Path(file_path).name

    for test in data['tests']:
        job_name = test.get('as', '')

        if not job_name_matches(job_name, pattern):
            continue

        if 'cron' not in test:
            continue

        old_cron = test['cron']

        # Preserve @yearly schedules.
        if old_cron == '@yearly':
            print(f"  Skipped {job_name}: {old_cron} (@yearly syntax preserved)")
            continue

        # Certificate/rotation jobs have specific cadence requirements.
        cert_keywords = ['cert', 'certificate', 'rotation']
        if any(keyword in job_name.lower() for keyword in cert_keywords):
            print(f"  Skipped {job_name}: {old_cron} (certificate job preserved)")
            continue

        new_cron = job_to_cron(job_name, filename)

        if new_cron != old_cron:
            updates_map[(job_name, old_cron)] = new_cron
            print(f"  Updated {job_name}:")
            print(f"    Old: {old_cron}")
            print(f"    New: {new_cron}")
            updates_made += 1
        else:
            print(f"  Unchanged {job_name}: {old_cron}")

    if updates_made > 0 and not dry_run:
        modified_content = original_content

        for (job_name, old_cron), new_cron in updates_map.items():
            # Find the job's "as:" line and the cron line shortly after it.
            pattern_re = (
                rf'(- as: {re.escape(job_name)}\n(?:.*\n){{0,30}}?)'
                rf'(  cron: ["\']?{re.escape(old_cron)}["\']?)'
            )

            def replace_cron(match, old_cron=old_cron, new_cron=new_cron):
                prefix = match.group(1)
                cron_line = match.group(2)
                # Preserve the original quote style.
                if f'cron: "{old_cron}"' in cron_line:
                    new_line = f'  cron: "{new_cron}"'
                elif f"cron: '{old_cron}'" in cron_line:
                    new_line = f"  cron: '{new_cron}'"
                else:
                    new_line = f'  cron: {new_cron}'
                return prefix + new_line

            modified_content, subs = re.subn(pattern_re, replace_cron, modified_content, count=1)
            if subs == 0:
                raise RuntimeError(
                    f"Failed to update cron for {job_name!r} in {file_path}: "
                    f"no match for old schedule {old_cron!r}"
                )

        with open(file_path, 'w', encoding='utf-8') as f:
            f.write(modified_content)
        print(f"  Wrote {updates_made} updates to {file_path}")
    elif updates_made > 0 and dry_run:
        print(f"  [dry-run] {updates_made} updates not written to {file_path}")

    return updates_made


def process_directory(directory, pattern, glob='*.yaml', dry_run=False):
    """Process all matching YAML files in a directory."""
    config_dir = Path(directory)
    if not config_dir.is_dir():
        print(f"Error: {directory} is not a directory", file=sys.stderr)
        return 1

    all_files = sorted(config_dir.glob(glob))
    print(f"Found {len(all_files)} job files to process in {directory}")

    total_updates = 0
    for file_path in all_files:
        total_updates += process_yaml_file(file_path, pattern, dry_run=dry_run)

    print(f"\n{'=' * 60}")
    print(f"Total updates made: {total_updates}" + (" (dry-run)" if dry_run else ""))
    print(f"{'=' * 60}")
    return 0


def main():
    parser = argparse.ArgumentParser(
        description="Deterministically distribute periodic job cron schedules.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument(
        '--dir',
        help="Directory containing job YAML files to process.",
    )
    parser.add_argument(
        '--pattern',
        default='aws',
        help="Regex matched (case-insensitively) against job names. Default: 'aws'. "
             "If the pattern starts with a dash, use the '--pattern=<value>' form "
             "(e.g. --pattern=\"-aws-\"), otherwise argparse rejects it as a flag.",
    )
    parser.add_argument(
        '--glob',
        default='*.yaml',
        help="Glob used to select files within --dir. Default: '*.yaml'.",
    )
    parser.add_argument(
        '--dry-run',
        action='store_true',
        help="Report changes without writing files.",
    )
    # Single-pair mode
    parser.add_argument(
        '--job-name',
        help="Print the cron for this single job name and exit.",
    )
    parser.add_argument(
        '--filename',
        help="Filename to combine with --job-name when hashing.",
    )

    args = parser.parse_args()

    if args.job_name:
        print(job_to_cron(args.job_name, args.filename))
        return 0

    if not args.dir:
        parser.error("either --dir or --job-name is required")

    return process_directory(args.dir, args.pattern, glob=args.glob, dry_run=args.dry_run)


if __name__ == '__main__':
    sys.exit(main())
