"""Reuse only passed protocol/CLI units for byte-identical product and unit sources."""
import json
import os
from pathlib import Path
import subprocess
import urllib.request

REPOSITORY = "qaz60499-bot/RemoteAI-Mobile"
RUN = 47324637214
COMMIT = "39a86145c08cff6571ef9c083946705ad8b0c4f2"
assert os.environ["GITHUB_REPOSITORY"] == REPOSITORY

def api(path):
    request = urllib.request.Request("https://api.github.com/repos/" + REPOSITORY + path, headers={
        "Authorization": "Bearer " + os.environ["GH_TOKEN"],
        "Accept": "application/vnd.github+json", "User-Agent": "RemoteAI-home-continuation"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)

run = api(f"/actions/runs/{RUN}")
assert run["head_sha"] == COMMIT and run["status"] == "completed"
jobs = api(f"/actions/runs/{RUN}/jobs")["jobs"]
assert len(jobs) == 1
steps = {step["name"]: step["conclusion"] for step in jobs[0]["steps"]}
reused = ["Security and protocol audit", "Protocol Security / Fuzz", "CLI unit regression tests"]
assert all(steps.get(name) == "success" for name in reused)
protected = ["RemoteAIMobile", "RemoteAIMobileTests", "contracts", "project.yml"]
subprocess.run(["git", "diff", "--exit-code", COMMIT, "HEAD", "--", *protected], check=True)
record = {"runId": RUN, "commit": COMMIT, "reusedSteps": reused,
          "protectedPaths": protected, "productAndUnitSourceIdentical": True,
          "uiReused": False, "fullCandidateGate": False}
Path("build/prior-home-evidence.json").write_text(json.dumps(record, indent=2) + "\n")
print(json.dumps(record))
