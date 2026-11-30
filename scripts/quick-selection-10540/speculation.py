import hashlib
import json
import os
import re
import statistics
import subprocess
from pathlib import Path


root = Path(__file__).resolve().parents[2]
source = Path(os.environ["RUNNER_TEMP"]) / "quick10540-speculation"
candidate = "7d66a0014c93ffa771c9a71223e619be86718758"
tree = "11858d5f292e2c44e5d1e262deec08c66c007a87"
patch = Path(__file__).with_name("speculation.patch")
case_order = ("matched_flat_24mp", "contrast_click_24mp")
selector = "segment::quick::quick_ramp_tests::retained_quick_selection_with_and_without_speculative_windows"
pattern = re.compile(
    r"quick10540_speculation case=(\w+) sample=(\d+) warmup=(true|false) batch=(\d+)"
    r" elapsed_ns=(\d+) considered=(\d+) completed_windows=(\d+) document_pixels=(\d+)"
)


def git(*args, cwd=root):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


if hashlib.sha256(patch.read_bytes()).hexdigest() != "248aff8a418d8f992eadfafe7138b5497ad2173a8cb75aead5286d4e72f68864":
    raise RuntimeError("Unexpected measurement patch")
git("worktree", "add", "--detach", str(source), candidate)
if git("rev-parse", "HEAD^{tree}", cwd=source) != tree:
    raise RuntimeError("Unexpected measurement tree")
git("apply", "--unidiff-zero", "--check", str(patch), cwd=source)
git("apply", "--unidiff-zero", str(patch), cwd=source)
git("diff", "--check", cwd=source)
if git("diff", "--name-only", cwd=source) != "crates/algo/src/segment/quick_ramp_tests.rs":
    raise RuntimeError("Expected a test-only measurement")
if git("hash-object", "crates/algo/src/segment/quick_ramp_tests.rs", cwd=source) != "f82518cc0dfad82a879fc77bb26c4913a1d369af":
    raise RuntimeError("Unexpected patched test blob")
subprocess.run(["rustc", "-vV"], cwd=source, check=True)
build = subprocess.run(
    ["cargo", "test", "--locked", "--release", "-p", "photocraft-algo", "--lib",
     "--no-run", "--message-format=json-render-diagnostics"],
    cwd=source, check=True, text=True, stdout=subprocess.PIPE,
)
artifacts = []
for line in build.stdout.splitlines():
    record = json.loads(line)
    if record["reason"] == "compiler-message":
        print(record["message"]["rendered"] or "", end="")
    if (record["reason"] == "compiler-artifact" and record["target"]["name"] == "photocraft_algo"
            and record["profile"]["test"] and record.get("executable")):
        artifacts.append(Path(record["executable"]))
if len(artifacts) != 1:
    raise RuntimeError(f"Expected one exact test binary, got {artifacts}")
with artifacts[0].open("rb") as executable:
    print(f"Exact solver binary SHA-256 {hashlib.file_digest(executable, 'sha256').hexdigest()}")
test = subprocess.run(
    [str(artifacts[0]), "--exact", selector, "--ignored", "--test-threads=1", "--nocapture"],
    cwd=source, text=True, stdout=subprocess.PIPE,
)
print(test.stdout, end="")
test.check_returncode()

rows = pattern.findall(test.stdout)
expected_order = [4, 1] + [4, 1, 1, 4] * 3
if len(rows) != len(case_order) * len(expected_order):
    raise RuntimeError("Missing single-binary comparison samples")
summary = ["Each sample matched the exact selection bounds and mask bytes in its case."]
for case in case_order:
    series = {1: [], 4: []}
    for index, row in enumerate(row for row in rows if row[0] == case):
        _, sample, warmup, batch, elapsed, considered, completed, pixels = row
        batch = int(batch)
        if int(sample) != index or batch != expected_order[index] or (warmup == "true") != (index < 2):
            raise RuntimeError(f"Unexpected comparison order for {case}")
        if warmup == "false":
            series[batch].append((int(elapsed) / 1_000_000, int(considered), int(completed), int(pixels)))
    if any(len(samples) != 6 for samples in series.values()):
        raise RuntimeError(f"Expected six timed samples per arm for {case}")
    for batch in (4, 1):
        time, considered, completed, pixels = map(statistics.median, zip(*series[batch]))
        summary.append(f"{case}, batch {batch}: {time:.3f} ms, {considered:g} windows considered, "
                       f"{completed:g} sampled windows, {pixels:g} document pixels sampled (medians).")
summary.append("Solver-only timing. The Windows app preview and UI controls have separate evidence.")
report = "\n".join(summary) + "\n"
print(report, end="")
with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as output:
    output.write(report)
