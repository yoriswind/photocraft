$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$main = 'f58d30c04719237d61e2cfd0c93938de957e1221'
$mainTree = '71c5a02d19db95e642ab35387987c19da8c30817'
$candidate = 'f361f748c8afb67187c77fe88185721a002ec6fc'
$candidateTree = '1129ae58cbca34344107d62e4f4dd3cae5a4518b'
$proofTrees = @{ baseline = '8c903b48e091ec9053b454274136f68ac676643b'; candidate = '8f11178540d85dca15216641fe69be6b2eec9914' }
$lockBlob = '6ddd87e7e3c4812556201bcd63255b15af3d5c25'
$fixturePath = 'crates/ui-egui/src/dialogs/select_mask_ui/tests.rs'
$productPaths = @(
    'crates/algo/src/segment.rs',
    'crates/algo/src/segment/quick.rs',
    'crates/algo/src/segment/quick_ramp_tests.rs',
    'crates/engine-core/src/select_mask_edits.rs',
    'crates/ui-egui/src/dialogs/select_mask_ui.rs',
    $fixturePath
)
$buildProfile = [ordered]@{
    CARGO_TARGET_X86_64_PC_WINDOWS_MSVC_LINKER = 'rust-lld'
    CARGO_TERM_COLOR = 'never'
    CARGO_PROFILE_RELEASE_OPT_LEVEL = '3'
    CARGO_PROFILE_RELEASE_LTO = 'off'
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS = '16'
    RAYON_NUM_THREADS = '4'
    RUST_TEST_THREADS = '1'
    PHOTOCRAFT_NO_PRINT = '1'
}
$patchHashes = [ordered]@{
    'current-product.patch' = '57bc706112229c8eda306e9d94198ecf48d1667e738d431eaf8433294f200d30'
    'timing-fixture.patch' = 'b5b8dd841de61d7c232d5f2eb5d057983613ace32009aebf3d2f46f9779174bc'
}
$testModule = 'dialogs::select_mask_ui::tests::'
$timingSelector = $testModule + 'quick_selection_low_preview_24mp_timing'

if ($env:GITHUB_REPOSITORY -cne 'yoriswind/photocraft' -or
    $env:GITHUB_REF -cne 'refs/heads/codex/validate-10540-20261130' -or
    $env:GITHUB_EVENT_NAME -cne 'push' -or $env:RUNNER_OS -cne 'Windows') {
    throw 'Wrong fork, validation ref, event or operating system'
}
$root = (Resolve-Path -LiteralPath $env:GITHUB_WORKSPACE).Path
$evidence = Join-Path $env:RUNNER_TEMP 'q10540-proof'
$scratch = Join-Path $env:RUNNER_TEMP 'q10540'
New-Item -ItemType Directory -Path $evidence, $scratch | Out-Null
$source = Join-Path $scratch 'src'
$target = Join-Path $scratch 'target'
$env:CARGO_TARGET_DIR = $target
$clock = [Diagnostics.Stopwatch]::StartNew()
$gitExe = (Get-Command git.exe -CommandType Application).Source
$cargoExe = (Get-Command cargo.exe -CommandType Application).Source
$rustcExe = (Get-Command rustc.exe -CommandType Application).Source

function Save-Json($Path, $Value) {
    ConvertTo-Json -InputObject $Value -Depth 20 | Set-Content -LiteralPath $Path -Encoding utf8NoBOM
}

function Require($Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Git-Lines([string]$Repo, [string[]]$Arguments) {
    $lines = @(& $gitExe -c core.autocrlf=false -C $Repo @Arguments)
    Require ($LASTEXITCODE -eq 0) "Git failed: $($Arguments -join ' ')"
    return $lines
}

function Hash-File([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Run-Logged {
    param(
        [string]$Program,
        [string[]]$Arguments,
        [string]$WorkingDirectory,
        [string]$ReceiptDirectory,
        [int]$MaxSeconds,
        [long]$RequiredAffinity = 0,
        [hashtable]$Environment = @{}
    )
    New-Item -ItemType Directory -Path $ReceiptDirectory | Out-Null
    $stdoutPath = Join-Path $ReceiptDirectory 'stdout.txt'
    $stderrPath = Join-Path $ReceiptDirectory 'stderr.txt'
    $receipt = [ordered]@{
        executable = $Program; argv = $Arguments; cwd = $WorkingDirectory
        environment_overrides = $Environment; affinity = $null; pid = $null
        started_utc = $null; elapsed_ms = $null; exit = $null; error = $null
    }
    $process = $null
    $stdout = $null
    $stderr = $null
    $stdoutCopy = $null
    $stderrCopy = $null
    $started = [Diagnostics.Stopwatch]::StartNew()
    try {
        $seconds = [Math]::Min($MaxSeconds, [Math]::Floor(68 * 60 - $clock.Elapsed.TotalSeconds))
        Require ($seconds -gt 0) 'Windows comparison deadline expired'
        $info = [Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $Program
        $info.WorkingDirectory = $WorkingDirectory
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
        foreach ($entry in $Environment.GetEnumerator()) { $info.Environment[$entry.Key] = $entry.Value }
        $stdout = [IO.File]::Open($stdoutPath, [IO.FileMode]::CreateNew)
        $stderr = [IO.File]::Open($stderrPath, [IO.FileMode]::CreateNew)
        $process = [Diagnostics.Process]::Start($info)
        $receipt.pid = $process.Id
        $receipt.started_utc = $process.StartTime.ToUniversalTime().ToString('o')
        $stdoutCopy = $process.StandardOutput.BaseStream.CopyToAsync($stdout)
        $stderrCopy = $process.StandardError.BaseStream.CopyToAsync($stderr)
        if ($RequiredAffinity -ne 0) {
            $receipt.affinity = $process.ProcessorAffinity.ToInt64()
            Require ($receipt.affinity -eq $RequiredAffinity) 'Timing child affinity differs from the common runner affinity'
        }
        Require ($process.WaitForExit([int]($seconds * 1000))) "Time limit reached: $Program"
        $receipt.exit = $process.ExitCode
    } catch {
        $receipt.error = $_.Exception.Message
        throw
    } finally {
        try {
            if ($null -ne $process -and -not $process.HasExited) {
                $process.Kill($true)
                $process.WaitForExit()
            }
            if ($null -ne $stdoutCopy) { $stdoutCopy.GetAwaiter().GetResult() }
            if ($null -ne $stderrCopy) { $stderrCopy.GetAwaiter().GetResult() }
        } finally {
            if ($null -ne $process) { $process.Dispose() }
            if ($null -ne $stdout) { $stdout.Dispose() }
            if ($null -ne $stderr) { $stderr.Dispose() }
            $receipt.elapsed_ms = $started.ElapsedMilliseconds
            Save-Json (Join-Path $ReceiptDirectory 'process.json') $receipt
        }
    }
    Require ($receipt.exit -eq 0) "Child exited $($receipt.exit): $Program. Raw output: $ReceiptDirectory"
    return [pscustomobject]@{ stdout = $stdoutPath; affinity = $receipt.affinity; pid = $receipt.pid }
}

function Test-Environment([string]$Directory) {
    $config = Join-Path $Directory 'config'
    $temp = Join-Path $Directory 'tmp'
    New-Item -ItemType Directory -Path $config, $temp -Force | Out-Null
    $settings = @{}
    foreach ($key in 'APPDATA', 'LOCALAPPDATA', 'HOME', 'USERPROFILE', 'XDG_CONFIG_HOME', 'PHOTOCRAFT_CONFIG_DIR') { $settings[$key] = $config }
    foreach ($key in 'TEMP', 'TMP', 'TMPDIR') { $settings[$key] = $temp }
    return $settings
}

$runnerProcess = [Diagnostics.Process]::GetCurrentProcess()
$availableAffinity = $runnerProcess.ProcessorAffinity.ToInt64()
$mask = [long]0
$selectedProcessors = 0
for ($bit = 0; $bit -lt 63 -and $selectedProcessors -lt 4; $bit++) {
    $processor = [long]1 -shl $bit
    if (($availableAffinity -band $processor) -ne 0) {
        $mask = $mask -bor $processor
        $selectedProcessors++
    }
}
Save-Json (Join-Path $evidence 'inputs.json') ([ordered]@{
    workflow_head = $env:GITHUB_SHA; ref = $env:GITHUB_REF; run_id = $env:GITHUB_RUN_ID
    run_attempt = $env:GITHUB_RUN_ATTEMPT; runner = $env:RUNNER_NAME; machine = [Environment]::MachineName
    main = $main; main_tree = $mainTree; candidate = $candidate; candidate_tree = $candidateTree
    proof_trees = $proofTrees; lock_blob = $lockBlob; patches = $patchHashes; profile = $buildProfile
    runner_initial_affinity = $availableAffinity; requested_affinity = $mask; eligible_processors = $selectedProcessors
    environment_processor_count = [Environment]::ProcessorCount
})
Require ($selectedProcessors -eq 4) 'The Windows runner cannot establish a common four-processor affinity'
$runnerProcess.ProcessorAffinity = [IntPtr]$mask
Require ($runnerProcess.ProcessorAffinity.ToInt64() -eq $mask) 'The Windows runner could not set the comparison affinity'
foreach ($entry in $buildProfile.GetEnumerator()) {
    Require ([Environment]::GetEnvironmentVariable($entry.Key) -ceq $entry.Value) "Pinned environment changed: $($entry.Key)"
}
Require ((Git-Lines $root @('rev-parse', 'HEAD')) -ceq $env:GITHUB_SHA) 'Workflow checkout changed'

$patchPaths = @{}
foreach ($fileName in $patchHashes.Keys) {
    # The raw Git blob retains the pinned line endings on Windows.
    $export = Run-Logged $gitExe @('show', "HEAD:scripts/quick-selection-10540/$fileName") $root (Join-Path $scratch "$fileName-blob") 60
    Require ((Hash-File $export.stdout) -ceq $patchHashes[$fileName]) "Patch hash changed: $fileName"
    $patchPaths[$fileName] = $export.stdout
}
$fetchArgs = @('fetch', '--no-tags', '--depth=1', 'https://github.com/storytold/photocraft.git', $main)
Run-Logged $gitExe $fetchArgs $root (Join-Path $evidence 'fetch') 180 | Out-Null
Require ((Git-Lines $root @('rev-parse', 'FETCH_HEAD')) -ceq $main) 'Fetched a different Main commit'
Require ((Git-Lines $root @('rev-parse', "$main^{tree}")) -ceq $mainTree) 'Fetched Main tree differs from the pin'
Git-Lines $root @('worktree', 'add', '--detach', $source, $main) | Write-Host

$arms = [ordered]@{}
foreach ($role in 'baseline', 'candidate') {
    $arm = Join-Path $evidence $role
    New-Item -ItemType Directory -Path $arm | Out-Null
    Require ((Git-Lines $source @('rev-parse', 'HEAD')) -ceq $main) 'Proof worktree left pinned Main'
    Require (@(Git-Lines $source @('status', '--porcelain=v1')).Count -eq 0) 'Proof worktree started dirty'
    if ($role -ceq 'candidate') {
        Git-Lines $source @('apply', '--index', $patchPaths['current-product.patch']) | Write-Host
        $changed = @(Git-Lines $source @('diff', '--cached', '--name-only'))
        Require (@(Compare-Object ($productPaths | Sort-Object) ($changed | Sort-Object)).Count -eq 0) 'Product overlay changed its six paths'
        Require ((Git-Lines $source @('write-tree')) -ceq $candidateTree) 'Product overlay differs from the private candidate tree'
    }
    Git-Lines $source @('apply', '--index', $patchPaths['timing-fixture.patch']) | Write-Host
    Git-Lines $source @('diff', '--cached', '--check') | Write-Host
    Require ((Git-Lines $source @('write-tree')) -ceq $proofTrees[$role]) "Wrong $role proof tree"
    Require ((Git-Lines $source @('rev-parse', ':Cargo.lock')) -ceq $lockBlob) 'Proof overlay changed Cargo.lock'
    Require (@(Git-Lines $source @('diff', '--name-only')).Count -eq 0) 'Proof index differs from the worktree'
    $productHead = if ($role -ceq 'baseline') { $main } else { $candidate }
    Save-Json (Join-Path $arm 'source.json') ([ordered]@{
        product = $productHead; main = $main; proof_tree = $proofTrees[$role]; lock_blob = $lockBlob
        timing_patch_sha256 = $patchHashes['timing-fixture.patch']
        changed_paths = @(Git-Lines $source @('diff', '--cached', '--name-only'))
    })

    $version = Run-Logged $rustcExe @('-vV') $source (Join-Path $arm 'rustc') 240
    $rustc = Get-Content -LiteralPath $version.stdout -Raw
    Require ($rustc -match '(?m)^release: 1\.100\.0\r?$' -and $rustc -match '(?m)^host: x86_64-pc-windows-msvc\r?$') 'Unexpected Rust release or host'
    $cargoVersion = Run-Logged $cargoExe @('--version') $source (Join-Path $arm 'cargo-version') 60
    $cargo = (Get-Content -LiteralPath $cargoVersion.stdout -Raw).Trim()
    Require ($cargo -match '^cargo 1\.100\.0(?: |$)') 'Unexpected Cargo release'
    $cargoArgs = @('test', '--locked', '--release', '--jobs', '4', '-p', 'photocraft-ui-egui', '--lib', '--no-run',
        '--message-format=json-render-diagnostics', '-vv')
    $build = Run-Logged $cargoExe $cargoArgs $source (Join-Path $arm 'cargo') 3800
    $records = @(Get-Content -LiteralPath $build.stdout | Where-Object { $_.StartsWith('{') } | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
    $complete = @($records | Where-Object { $_.reason -eq 'build-finished' })
    Require ($complete.Count -eq 1 -and $complete[0].success -is [bool] -and $complete[0].success) 'Cargo did not record a successful build'
    $manifest = Join-Path $source 'crates/ui-egui/Cargo.toml'
    $artifacts = @($records | Where-Object {
        $_.reason -eq 'compiler-artifact' -and $_.executable -and $_.profile.test -and
        $_.target.name -ceq 'photocraft_ui_egui' -and ($_.target.kind -join ',') -ceq 'lib' -and
        [IO.Path]::GetFullPath($_.manifest_path) -ieq [IO.Path]::GetFullPath($manifest)
    })
    Require ($artifacts.Count -eq 1) "Expected one $role PhotoCraft UI library test executable"
    $artifact = $artifacts[0]
    Require ($artifact.fresh -eq $false -and $artifact.profile.opt_level -ceq '3' -and $artifact.profile.debug_assertions -eq $false) 'Expected a freshly compiled optimized UI test harness'
    $original = (Resolve-Path -LiteralPath $artifact.executable).Path
    $relative = [IO.Path]::GetRelativePath($target, $original)
    Require (-not [IO.Path]::IsPathRooted($relative) -and $relative -notmatch '^\.\.(?:[\\/]|$)' -and
        [IO.Path]::GetExtension($original) -ieq '.exe') 'Executable escaped the Cargo target'
    Require ((Git-Lines $source @('write-tree')) -ceq $proofTrees[$role] -and
        @(Git-Lines $source @('diff', '--name-only')).Count -eq 0 -and
        @(Git-Lines $source @('ls-files', '--others', '--exclude-standard')).Count -eq 0) 'Build changed proof source'
    $binary = Join-Path $scratch "$role.exe"
    Copy-Item -LiteralPath $original -Destination $binary
    $digest = Hash-File $binary
    Require ($digest -ceq (Hash-File $original)) 'Copied executable differs from Cargo output'
    $arms[$role] = [ordered]@{
        product = $productHead
        proof_tree = $proofTrees[$role]; binary = $binary; sha256 = $digest
        compiler_artifact = $artifact; rustc = $rustc; cargo = $cargo
    }
    Save-Json (Join-Path $arm 'artifact.json') $arms[$role]
    if ($role -ceq 'baseline') {
        Git-Lines $source @('restore', '--source=HEAD', '--staged', '--worktree', '--', $fixturePath) | Write-Host
    }
}
Require ($arms.baseline.sha256 -cne $arms.candidate.sha256 -and $arms.baseline.rustc -ceq $arms.candidate.rustc -and
    $arms.baseline.cargo -ceq $arms.candidate.cargo -and
    (ConvertTo-Json -InputObject $arms.baseline.compiler_artifact.profile -Compress) -ceq
        (ConvertTo-Json -InputObject $arms.candidate.compiler_artifact.profile -Compress) -and
    ($arms.baseline.compiler_artifact.features -join ',') -ceq ($arms.candidate.compiler_artifact.features -join ',')) 'The Windows builds differ in toolchain, profile or features'

$order = 'baseline', 'candidate', 'baseline', 'candidate', 'candidate', 'baseline', 'baseline', 'candidate'
$samples = [Collections.Generic.List[object]]::new()
$proxyCounts = @{}
for ($i = 0; $i -lt $order.Count; $i++) {
    $role = $order[$i]
    $arm = $arms[$role]
    $directory = Join-Path $evidence ('sample-{0:d2}-{1}' -f $i, $role)
    $isolated = Test-Environment (Join-Path $scratch ('sample-{0:d2}' -f $i))
    Require ((Hash-File $arm.binary) -ceq $arm.sha256) 'Sealed executable changed before timing'
    Require ($runnerProcess.ProcessorAffinity.ToInt64() -eq $mask) 'Runner affinity changed before timing'
    $timingArgs = @($timingSelector, '--exact', '--ignored', '--nocapture', '--test-threads=1', '--color=never')
    $measurement = Run-Logged $arm.binary $timingArgs $source $directory 120 $mask $isolated
    $output = Get-Content -LiteralPath $measurement.stdout -Raw
    $metric = [regex]::Matches($output, '(?m)(?:^|\s)quick_selection_low_preview_24mp elapsed_ns=(\d+) proxy_scale=(\d+) selected_before=(\d+) selected_after=(\d+)\r?$')
    Require ($metric.Count -eq 1 -and [regex]::Matches($output, '(?m)^running 1 test\r?$').Count -eq 1 -and
        [regex]::Matches($output, '(?m)^test result: ok\. 1 passed; 0 failed; 0 ignored;').Count -eq 1) 'Expected one passing exact 24 MP timing sample'
    $groups = $metric[0].Groups
    $elapsed = [long]$groups[1].Value
    $scale = [int]$groups[2].Value
    $before = [long]$groups[3].Value
    $after = [long]$groups[4].Value
    Require ($elapsed -gt 0 -and $scale -eq 4 -and $before -eq 25 -and $after -gt $before) 'Timing sample changed its workload or failed to grow the selection'
    Require (-not $proxyCounts.ContainsKey($role) -or $proxyCounts[$role] -eq $after) "$role final selected proxy count drifted"
    $proxyCounts[$role] = $after
    $sample = [ordered]@{
        order = $i; role = $role; warmup = $i -lt 2; elapsed_ns = $elapsed
        scale = $scale; before = $before; after = $after; affinity = $measurement.affinity; pid = $measurement.pid
        executable_sha256 = $arm.sha256
    }
    Save-Json (Join-Path $directory 'sample.json') $sample
    $samples.Add($sample)
}
$median = [ordered]@{}
foreach ($role in 'baseline', 'candidate') {
    $values = @($samples | Where-Object { $_.role -eq $role -and -not $_.warmup } | ForEach-Object { $_.elapsed_ns } | Sort-Object)
    Require ($values.Count -eq 3) "Wrong measured $role sample count"
    $median[$role] = $values[1]
}
$ratio = [double]$median.candidate / $median.baseline
Save-Json (Join-Path $evidence 'comparison.json') ([ordered]@{
    measured = $true; host = 'GitHub Actions Windows'; local_exclusive_timing = $false
    matching_child_affinity = $mask; median_ns = $median; candidate_over_baseline = $ratio; samples = @($samples.ToArray())
})
@"
### #10540 matched Windows Low Quality Preview

Baseline median: $($median.baseline / 1000000.0) ms. Candidate median: $($median.candidate / 1000000.0) ms.
Candidate / baseline: $ratio. Final selected proxy pixels: $($proxyCounts.baseline) baseline, $($proxyCounts.candidate) candidate.
One hosted Windows runner, matching child affinity, four Rayon workers, opt-level 3, LTO off and 16 codegen units.
"@ | Out-File -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append

$controls = @(
    'quick_selection_at_both_preview_scales_matches_the_committed_mask',
    'targeted_mask_edits_survive_quality_change_undo_and_redo',
    'brush_replay_commits_the_same_full_selection_at_each_quality',
    'changing_preview_quality_during_a_real_time_stroke_preserves_the_pending_edit',
    'reduced_selection_keeps_thin_edits_and_sparse_default_coverage',
    'preview_cache_keeps_adjacent_inverts_together'
)
$controlFailures = [ordered]@{}
for ($i = 0; $i -lt $controls.Count; $i++) {
    $selector = $testModule + $controls[$i]
    $controlArgs = @($selector, '--exact', '--test-threads=1', '--color=never')
    $isolated = Test-Environment (Join-Path $scratch ('control-{0:d2}' -f $i))
    Require ((Hash-File $arms.candidate.binary) -ceq $arms.candidate.sha256) 'Sealed candidate changed before mounted check'
    try {
        $logged = Run-Logged -Program $arms.candidate.binary -Arguments $controlArgs -WorkingDirectory $source -ReceiptDirectory (Join-Path $evidence ('control-{0:d2}' -f $i)) -MaxSeconds 120 -Environment $isolated
        $lines = @(Get-Content -LiteralPath $logged.stdout)
        Require (@($lines | Where-Object { $_ -ceq "test $selector ... ok" }).Count -eq 1 -and
            @($lines | Where-Object { $_ -match '^test result: ok\. 1 passed; 0 failed; 0 ignored;' }).Count -eq 1) "Missing exact mounted check: $selector"
    } catch {
        $controlFailures[$selector] = $_.Exception.Message
    }
}
Save-Json (Join-Path $evidence 'controls.json') ([ordered]@{
    all_passed = $controlFailures.Count -eq 0; executable_sha256 = $arms.candidate.sha256
    selectors = @($controls | ForEach-Object { $testModule + $_ }); failures = $controlFailures
})
Require ($controlFailures.Count -eq 0) 'One or more mounted checks failed. See controls.json.'
