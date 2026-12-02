"""Fail closed before reusing completed tests for the exact delivery continuation."""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import urllib.error
import urllib.request
import zipfile

RUN = "46887523663"
COMMIT = "b07c74d3a96de3f2644f6bb2a00f189209b9dd32"
REPO = "qaz60499-bot/RemoteAI-Mobile"
assert os.environ["PRIOR_RUN"] == RUN and os.environ["VALIDATION_GATE"] == "candidate"
assert os.environ["GITHUB_REPOSITORY"] == REPO
changed = subprocess.check_output(["git", "diff", "--name-only", COMMIT, "HEAD"], text=True, encoding="utf-8").splitlines()
assert set(changed) == {
    ".github/workflows/build-candidate-ipa.yml",
    "scripts/verify_delivery_continuation.py",
    "RemoteAIMobileTests/CLIMobileTests.swift",
}, changed
# All product sources, dependencies, Xcode configuration and other tests are identical.
old = subprocess.check_output(["git", "show", COMMIT + ":RemoteAIMobileTests/CLIMobileTests.swift"], text=True, encoding="utf-8")
new = Path("RemoteAIMobileTests/CLIMobileTests.swift").read_text(encoding="utf-8")
before = '        XCTAssertEqual(CLISessionDirectory.section(["controlMode": .string("read-only"), "pid": .number(42)], managed: true), .current)'
after = '''        let observed: [String: JSONValue] = ["controlMode": .string("read-only"), "pid": .number(42)]
        XCTAssertEqual(CLISessionDirectory.section(observed, managed: true), .history)
        XCTAssertEqual(CLISessionDirectory.section(observed.merging(["processAlive": .bool(true)]) { _, new in new }, managed: true), .current)'''
assert old.count(before) == 1 and old.replace(before, after) == new

def api(path):
    request = urllib.request.Request("https://api.github.com/repos/" + REPO + path,
        headers={"Authorization": "Bearer " + os.environ["GH_TOKEN"], "Accept": "application/vnd.github+json"})
    # urllib strips Authorization neither reliably nor by contract on redirects.
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args):
            return None
    try:
        with urllib.request.build_opener(NoRedirect).open(request, timeout=45) as response:
            return response.read(20000001)
    except urllib.error.HTTPError as error:
        if error.code != 302:
            raise RuntimeError("GitHub evidence unavailable") from None
        target = error.headers["Location"]
    from urllib.parse import urlsplit
    parsed = urlsplit(target)
    assert parsed.scheme == "https" and (parsed.hostname or "").endswith((".blob.core.windows.net", ".actions.githubusercontent.com"))
    with urllib.request.urlopen(target, timeout=45) as response:
        data = response.read(20000001)
    assert len(data) <= 20000000
    return data

run = json.loads(api("/actions/runs/" + RUN))
assert (run["head_sha"], run["status"], run["conclusion"]) == (COMMIT, "completed", "failure")
jobs = json.loads(api("/actions/runs/" + RUN + "/jobs"))["jobs"]
assert len(jobs) == 1
steps = {step["name"]: step["conclusion"] for step in jobs[0]["steps"]}
assert steps["Protocol Security / Fuzz"] == "success" and steps["Unit tests"] == "failure"
logs = api("/actions/runs/" + RUN + "/logs")
with zipfile.ZipFile(io.BytesIO(logs)) as archive:
    names = [name for name in archive.namelist() if name.endswith("_Unit tests.txt")]
    assert len(names) == 1
    unit = archive.read(names[0]).decode("utf-8-sig")
assert "Executed 312 tests, with 1 test skipped and 1 failure (0 unexpected)" in unit
failed = re.findall(r"Test Case '-\[([^\]]+)\]' failed", unit)
assert failed == ["RemoteAIMobileTests.CLIMobileTests testIdleManagedConversationIsVisibleAndNotCountedAsALiveProcess"], failed
assert 'XCTAssertEqual failed: ("history") is not equal to ("current")' in unit
evidence = dict(runId=int(RUN), commit=COMMIT, logsSHA256=hashlib.sha256(logs).hexdigest(),
    reusedPassedUnitTests=310, skippedUnitTests=1, productSourceIdentical=True,
    rerunTest=failed[0], protocolReused=True)
Path("build/prior-unit-evidence.json").write_text(json.dumps(evidence, indent=2) + "\n")
with Path("build/build-provenance.txt").open("a") as out:
    out.write("prior_unit_run=" + RUN + "\nprior_unit_commit=" + COMMIT + "\nprior_passed_unit_tests=310\n")
print(json.dumps(evidence))
