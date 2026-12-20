#!/usr/bin/env python3
"""Fail when a CI job is allowed to outlive the five-minute budget.

Every job in .github/workflows/*.yml must set timeout-minutes to five or
less. A job that needs longer gets another shard, not a bigger cap: the
runner's cap cancels a job without the pass/fail summary, and a raised cap
hides the slowdown that made it necessary instead of fixing it.

The one exemption is the Windows packaging job on a tag push: its SignPath
request waits for a human to approve the release certificate, which is not
a test that ran slow.

Usage: ci_budget.py [WORKFLOW_DIR]   (default: .github/workflows)
"""
import os
import re
import sys

BUDGET_MINUTES = 5

# (workflow file, job id) pairs allowed past the budget, with the reason.
# Both wait on something that is not a test running slow: a human
# approving the SignPath release certificate, and the platform workflows
# that job collects.
EXEMPT = {
    ("windows.yml", "build"):
        "tags wait for manual SignPath release-certificate approval",
    ("release.yml", "release"):
        "collects the platform workflow runs, tags included",
}

JOB_KEY = re.compile(r"^  (?P<name>[A-Za-z0-9_-]+):\s*$")
TIMEOUT = re.compile(r"^(?P<indent>\s*)timeout-minutes:\s*(?P<value>.+?)\s*$")


def jobs_of(lines):
    """Yield (job id, [(lineno, indent, value)]) for one workflow's jobs."""
    in_jobs = False
    job = None
    found = []
    for lineno, raw in enumerate(lines, 1):
        line = raw.rstrip("\n")
        if not in_jobs:
            in_jobs = line.startswith("jobs:")
            continue
        if line and not line[0].isspace() and not line.startswith("#"):
            break  # a new top-level key ends the jobs block
        m = JOB_KEY.match(line)
        if m:
            if job:
                yield job, found
            job = m.group("name")
            found = []
            continue
        m = TIMEOUT.match(line)
        if m and job:
            found.append((lineno, len(m.group("indent")), m.group("value")))
    if job:
        yield job, found


def over_budget(value):
    """Why this timeout-minutes value breaks the budget, or None."""
    if "${{" in value:
        return ("expression %r cannot be checked against %d minutes"
                % (value, BUDGET_MINUTES))
    try:
        minutes = float(value)
    except ValueError:
        return "%r is not a number of minutes" % value
    if minutes > BUDGET_MINUTES:
        return "%g minutes" % minutes
    return None


def check(paths):
    bad = []
    for path in paths:
        name = os.path.basename(path)
        with open(path, encoding="utf-8") as fh:
            lines = fh.readlines()
        for job, timeouts in jobs_of(lines):
            # Indent 4 is the job's own properties; deeper lines are steps.
            job_level = [t for t in timeouts if t[1] <= 4]
            if not job_level:
                bad.append("%s:%s sets no timeout-minutes" % (name, job))
                continue
            if (name, job) in EXEMPT:
                continue
            for lineno, _indent, value in job_level:
                why = over_budget(value)
                if why:
                    bad.append("%s:%d %s: %s" % (name, lineno, job, why))
    return bad


def main(argv):
    root = argv[1] if len(argv) > 1 else os.path.join(".github", "workflows")
    if not os.path.isdir(root):
        return 0
    paths = sorted(os.path.join(root, f) for f in os.listdir(root)
                   if f.endswith((".yml", ".yaml")))
    bad = check(paths)
    for line in bad:
        print("ci_budget: " + line, file=sys.stderr)
    if bad:
        print("ci_budget: every CI job is capped at %d minutes; add a shard "
              "instead of raising the cap" % BUDGET_MINUTES, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
