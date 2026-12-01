import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess


HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
EXAMPLE = 'crates/ui-egui/examples/snapshot.rs'
STAGES = ('created', 'sides-focused', 'sides-committed', 'radius-focused', 'rounded')
SOURCES = {
    'before': ('0ec46b1409f0459b6b935d4e656fc331ae5de143', 'cd74aaafcd7fcf19f66871f4a5125e3f81ae1405', '0a2510561c792582112ccd847d711a1d7e03013f',
               ['New Shape Layer', 'Edit Shape', 'Edit Shape']),
    'after': ('c393ceee78cb8fce5121bf6f1826fc71a0f44ebd', '53974cd37aef7f9f3cb88e57a84be5efd8d1d7f5', '5c5a10644a830922c98f7e600872efe2448332fa',
              ['Polygon Tool', 'Change Polygon Sides', 'Change Rounded Polygon']),
}


def git(path, *args, input_bytes=None):
    cmd = ['git', '-c', 'core.autocrlf=false', '-c', 'core.longpaths=true', '-C', str(path), *args]
    return subprocess.check_output(cmd, input=input_bytes).decode('utf-8').strip()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def prepare_source(worktree, arm):
    head, tree, blob, _ = SOURCES[arm]
    require(git(worktree, 'rev-parse', 'HEAD') == head, f'{arm}: source parent mismatch')
    patch_path = (HERE / f'{arm}.patch').relative_to(REPO).as_posix()
    patch = subprocess.check_output(['git', '-C', str(REPO), 'show', f'HEAD:{patch_path}'])
    git(worktree, 'apply', '--index', '--unidiff-zero', '-', input_bytes=patch)
    require(git(worktree, 'write-tree') == tree, f'{arm}: patched tree mismatch')
    require(git(worktree, 'rev-parse', f':{EXAMPLE}') == blob, f'{arm}: Snapshot blob mismatch')
    require(git(worktree, 'diff', '--cached', '--name-only') == EXAMPLE, f'{arm}: source scope mismatch')
    require(not git(worktree, 'diff', '--cached', '--check'), f'{arm}: source whitespace check failed')
    print(f'{arm}: source={head}, tree={tree}, snapshot={blob}', flush=True)
    return {'product_commit': head, 'compiled_tree': tree, 'snapshot_blob': blob, 'patch_sha256': hashlib.sha256(patch).hexdigest()}


def find_binary(worktree):
    cmd = ['cargo', 'build', '--locked', '-p', 'photocraft-ui-egui', '--example', 'snapshot', '--message-format=json-render-diagnostics']
    binaries = set()
    with subprocess.Popen(cmd, cwd=worktree, stdout=subprocess.PIPE, encoding='utf-8', errors='replace') as build:
        for line in build.stdout:
            try:
                record = json.loads(line)
            except ValueError:
                print(line, end='', flush=True)
                continue
            if record.get('reason') == 'compiler-message' and record['message'].get('rendered'):
                print(record['message']['rendered'], end='', flush=True)
            if record.get('reason') == 'compiler-artifact' and record.get('executable'):
                target = record['target']
                if target['name'] == 'snapshot' and target['kind'] == ['example']:
                    binaries.add(Path(record['executable']))
    require(build.returncode == 0 and len(binaries) == 1, 'Cargo did not produce exactly one Snapshot example executable')
    binary = binaries.pop()
    require(binary.is_absolute() and binary.is_file(), 'Snapshot executable absent')
    return binary


def fnv1a64(data):
    result = 0xcbf29ce484222325
    for value in data:
        result = ((result ^ value) * 0x100000001b3) & 0xffffffffffffffff
    return f'{result:016x}'


def visible_labels(tree):
    labels = {tree['name']} if tree.get('name') and tree.get('hidden') is False and isinstance(tree.get('bounds'), list) else set()
    for child in tree.get('children', []):
        labels.update(visible_labels(child))
    return labels


def capture(worktree, output, arm):
    binary = find_binary(worktree)
    png = output / f'{arm}.png'
    args = [binary, '--polygon-probe-13300', '--safe-gpu', '--size', '1440x900', '--scale', '1', '--system-theme', 'dark', '--out', png]
    subprocess.run(args, cwd=worktree, check=True, timeout=120)
    path = output / f'{arm}.polygon13300.witness.json'
    witness = json.loads(path.read_bytes())
    renderer = {'adapter': 'Microsoft Basic Render Driver', 'backend': 'Dx12', 'device_type': 'Cpu', 'vendor': 0x1414, 'device': 0x8c}
    require(witness['case'] == 'polygon13300' and witness['candidate'] is (arm == 'after'), f'{arm}: wrong capture case or arm')
    require(witness['renderer'] == renderer, f'{arm}: wrong software renderer')
    require(witness['status'] == 'PASS_AWAITING_VISUAL_INSPECTION', f'{arm}: source capture assertions did not pass')
    require(witness['expected_suffix'] == SOURCES[arm][3], f'{arm}: History label mismatch')
    require([frame['stage'] for frame in witness['frames']] == list(STAGES), f'{arm}: incomplete frame witnesses')
    for frame in witness['frames']:
        stage = frame['stage']
        actual = json.loads((output / f'{arm}.{stage}.frame.json').read_bytes())
        require(frame == actual and frame['frame_tag'] == f'polygon13300:{stage}', f'{arm}: unbound {stage} frame')
    final = witness['frames'][-1]
    require(final['history'][-3:] == SOURCES[arm][3], f'{arm}: History document entries mismatch')
    require(set(SOURCES[arm][3]) <= visible_labels(final['tree']), f'{arm}: incomplete visible AccessKit labels')
    require(tuple(final['geometry'][key] for key in ('sides', 'corner_radius', 'path_knots')) == (8, 15.0, 16), f'{arm}: unexpected final polygon')
    data = png.read_bytes()
    require(data[:16] == b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR' and struct.unpack_from('>II', data, 16) == (1440, 900), f'{arm}: wrong PNG dimensions')
    require(final['png']['bytes'] == len(data) and final['png']['fnv1a64_png_noncryptographic'] == fnv1a64(data), f'{arm}: screenshot does not belong to the final frame')
    with binary.open('rb') as executable:
        executable_sha256 = hashlib.file_digest(executable, 'sha256').hexdigest()
    return {'renderer': renderer, 'binary_sha256': executable_sha256, 'geometry': final['geometry']}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--worktree', type=Path, required=True)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--check-source', action='store_true')
    args = parser.parse_args()
    worktree = args.worktree.resolve()
    require(not worktree.exists(), 'Use a fresh isolated worktree')
    receipt = {}
    if not args.check_source:
        require(os.environ.get('GITHUB_REPOSITORY') == 'yoriswind/photocraft' and os.environ.get('RUNNER_OS') == 'Windows', 'The capture is bound to the owner fork Windows runner')
        require(args.out is not None and args.out.is_absolute(), 'The output directory must be absolute and fresh')
        args.out.mkdir()
        receipt = {'github_run': os.environ['GITHUB_RUN_ID'], 'proof_commit': git(REPO, 'rev-parse', 'HEAD'), 'arms': {}}
        require(receipt['proof_commit'] == os.environ['GITHUB_SHA'], 'The proof checkout does not match the running workflow')
        require(git(REPO, 'rev-parse', 'HEAD^') == SOURCES['after'][0], 'The proof checkout must be based on the exact PR head')
    git(REPO, 'worktree', 'add', '--quiet', '--detach', worktree, SOURCES['before'][0])
    for arm in SOURCES:
        binding = prepare_source(worktree, arm)
        if not args.check_source:
            receipt['arms'][arm] = {**binding, **capture(worktree, args.out, arm)}
        git(worktree, 'restore', '--staged', '--worktree', '--', EXAMPLE)
        require(not git(worktree, 'diff', 'HEAD', '--name-only'), f'{arm}: unexpected tracked changes after preparation')
        if arm == 'before':
            git(worktree, 'switch', '--quiet', '--detach', SOURCES['after'][0])
    if not args.check_source:
        require(receipt['arms']['before']['geometry'] == receipt['arms']['after']['geometry'], 'The UI captures must preserve exact polygon geometry')
        files = sorted(args.out.iterdir())
        require(len(files) == 14 and all(path.is_file() for path in files), 'Unexpected screenshot or witness directory contents')
        receipt['files'] = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in files}
        receipt['visual_inspection'] = 'pending'
        (args.out / 'RECEIPT.json').write_text(json.dumps(receipt, indent=2) + '\n', encoding='utf-8')


if __name__ == '__main__':
    main()
