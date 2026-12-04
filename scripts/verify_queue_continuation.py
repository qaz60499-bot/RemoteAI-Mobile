"""Reuse the successful queue regressions only for identical product/test source."""
import json
import os
import pathlib
import subprocess
import urllib.request

REPOSITORY = "qaz60499-bot/RemoteAI-Mobile"
RUN = 47269806081
ATTEMPT = 2
COMMIT = "2aaf9ae86d85ffdb2ffa19e6b4ed033b8e9b8094"


def api(path):
    request = urllib.request.Request("https://api.github.com/repos/" + REPOSITORY + path, headers={
        "Authorization": "Bearer " + os.environ["GH_TOKEN"],
        "Accept": "application/vnd.github+json", "User-Agent": "RemoteAI-queue-continuation"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


run = api(f"/actions/runs/{RUN}/attempts/{ATTEMPT}")
assert run["head_sha"] == COMMIT and run["status"] == "completed"
jobs = api(f"/actions/runs/{RUN}/attempts/{ATTEMPT}/jobs")["jobs"]
assert len(jobs) == 1
steps = {step["name"]: step["conclusion"] for step in jobs[0]["steps"]}
assert steps["Queue acceptance event regression tests"] == "success"
assert steps["Security and protocol audit"] == "success"
# UI test timing and workflow-only continuation changes are permitted. Product,
# protocol, unit regressions, resources, and build configuration must be identical.
protected = ["RemoteAIMobile", "RemoteAIMobileTests", "contracts", "project.yml"]
subprocess.run(["git", "diff", "--exit-code", COMMIT, "HEAD", "--", *protected], check=True)
record = {"runId": RUN, "attempt": ATTEMPT, "commit": COMMIT,
          "reusedStep": "Queue acceptance event regression tests", "protectedPaths": protected,
          "productAndUnitSourceIdentical": True, "fullCandidateGate": False}
pathlib.Path("build/prior-queue-evidence.json").write_text(json.dumps(record, indent=2) + "\n")
print(json.dumps(record))
