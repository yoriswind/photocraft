import hashlib
import json
import os
import re
import shutil
import statistics
import subprocess
from pathlib import Path


repo = Path(__file__).resolve().parents[2]
fixture = Path(__file__).with_name("solver-probe.rs").read_bytes()
scratch = Path(os.environ["RUNNER_TEMP"]) / "quick10540-solver"
scratch.mkdir()
source = scratch / "source"
test_file = source / "crates/algo/src/segment/quick_ramp_tests.rs"
revisions = {
    "main": "95b410669450b72a642e2f3e6f5df1bae357a8ce",
    "candidate": "7d66a0014c93ffa771c9a71223e619be86718758",
}
cases = ("matched_flat_24mp", "contrast_click_24mp")
env = os.environ | {"CARGO_TARGET_DIR": str(scratch / "target")}


def git(*args, cwd=repo):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


git("worktree", "add", "--detach", str(source), revisions["main"])
subprocess.run(["rustc", "-vV"], cwd=source, check=True)
for arm, head in revisions.items():
    if arm == "candidate":
        git("restore", "--worktree", str(test_file), cwd=source)
        git("checkout", "--detach", head, cwd=source)
    assert git("rev-parse", "HEAD", cwd=source) == head
    with test_file.open("ab") as file:
        file.write(fixture)
    print(f"Build {arm} {head}", flush=True)
    build = subprocess.run(
        ["cargo", "test", "--locked", "--release", "-p", "photocraft-algo", "--lib",
         "--no-run", "--message-format=json-render-diagnostics"],
        cwd=source, env=env, stdout=subprocess.PIPE, text=True,
    )
    artifacts = []
    for line in build.stdout.splitlines():
        record = json.loads(line)
        if record["reason"] == "compiler-message":
            print(record["message"]["rendered"] or "", end="")
        if (record["reason"] == "compiler-artifact" and record["target"]["name"] == "photocraft_algo"
                and record["profile"]["test"] and record.get("executable")):
            artifacts.append(record["executable"])
    build.check_returncode()
    assert len(artifacts) == 1, artifacts
    binary = scratch / arm
    shutil.copy2(artifacts[0], binary)
    print(f"{arm} binary SHA-256 {hashlib.file_digest(binary.open('rb'), 'sha256').hexdigest()}")

samples = {arm: {case: [] for case in cases} for arm in revisions}
masks = {}
order = ["main", "candidate"] + ["main", "candidate", "candidate", "main"] * 3
for index, arm in enumerate(order):
    output = scratch / f"sample-{index}"
    output.mkdir()
    result = subprocess.run(
        [str(scratch / arm), "matched_quick_selection_solver_probe", "--test-threads=1", "--nocapture"],
        cwd=source, env=env | {"QUICK_SELECTION_PROBE_OUTPUT": str(output)},
        stdout=subprocess.PIPE, text=True,
    )
    print(f"sample {index} {arm}\n{result.stdout}", end="", flush=True)
    result.check_returncode()
    assert "running 1 test" in result.stdout
    timings = re.findall(r"quick10540_solver (\w+) elapsed_ns=(\d+)", result.stdout)
    assert tuple(case for case, _ in timings) == cases, timings
    for case, elapsed in timings:
        mask = (output / f"{case}.mask").read_bytes()
        if case not in masks:
            masks[case] = mask
        assert masks[case] == mask, f"Selection bounds or coverage changed for {case} in {arm}"
        if index >= 2:
            samples[arm][case].append(int(elapsed) / 1_000_000)

for case in cases:
    before = statistics.median(samples["main"][case])
    after = statistics.median(samples["candidate"][case])
    print(f"{case}: {before:.3f}ms -> {after:.3f}ms ({after / before:.3f}x), "
          f"{len(masks[case]) - 16} exactly matching coverage bytes and matching bounds, "
          f"SHA-256 {hashlib.sha256(masks[case]).hexdigest()}")
    for arm in revisions:
        print(f"  {arm} samples ms: {samples[arm][case]}")
