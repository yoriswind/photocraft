$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$source = Join-Path $env:RUNNER_TEMP 'quick10540-source'
$patch = Join-Path $PSScriptRoot 'windows-single.patch'
$upstream = '7d66a0014c93ffa771c9a71223e619be86718758'
$tree = '01a7456c1e01b3a04dd6899bfd5019a8cddc15f5'
$testPrefix = 'dialogs::select_mask_ui::tests::'
$timing = "${testPrefix}quick_selection_low_preview_24mp_timing"

function CheckExit([string]$Message) {
    if ($LASTEXITCODE -ne 0) { throw "$Message, exit $LASTEXITCODE" }
}

function InvokeExactTest([string]$Binary, [string]$Selector, [switch]$Ignored) {
    $options = @('--exact', $Selector, '--test-threads=1', '--nocapture')
    if ($Ignored) { $options += '--ignored' }
    $result = @(& $Binary @options)
    $result | Write-Host
    CheckExit "Test $Selector"
    if (@($result | Where-Object { $_ -match '^running 1 test$' }).Count -ne 1) { throw "No exact test ran for $Selector" }
    return $result
}

if ((Get-FileHash -Algorithm SHA256 -LiteralPath $patch).Hash -ine '1645ca170433647c7c01af0027331ed178cce05e4e275ead16ec62af82eb49d3') {
    throw 'Unexpected diagnostic patch bytes'
}
git -C $root worktree add --detach $source $upstream
CheckExit 'Materialize the pinned candidate base'
git -C $source apply --index --unidiff-zero $patch
CheckExit 'Apply the exact diagnostic patch'
if ((git -C $source write-tree) -cne $tree) { throw 'Unexpected candidate probe tree' }
git -C $source diff --cached --check
CheckExit 'Check the candidate diagnostic patch'

Push-Location -LiteralPath $source
try {
    rustc -vV
    CheckExit 'Read toolchain'
    $rows = @(& cargo test --locked --release -p photocraft-ui-egui --lib --no-run --message-format=json-render-diagnostics)
    $status = $LASTEXITCODE
    $records = @($rows | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
    $records | Where-Object reason -eq 'compiler-message' | ForEach-Object { $_.message.rendered | Write-Host }
    if ($status -ne 0) { throw "Compile the Windows UI release test binary, exit $status" }
    $artifact = @($records | Where-Object {
        $_.reason -eq 'compiler-artifact' -and $_.target.name -eq 'photocraft_ui_egui' -and $_.profile.test -and $_.executable
    })
    if ($artifact.Count -ne 1) { throw 'Expected one exact UI test executable' }
    $binary = $artifact[0].executable
    Get-FileHash -Algorithm SHA256 -LiteralPath $binary
} finally {
    Pop-Location
}

$samples = @{ '4' = [Collections.Generic.List[double]]::new(); '1' = [Collections.Generic.List[double]]::new() }
$order = @('4', '1') + @('4', '1', '1', '4') + @('4', '1', '1', '4') + @('4', '1', '1', '4')
$maskHash = $null
$proxyPixels = $null
$failed = [Collections.Generic.List[string]]::new()
try {
    for ($i = 0; $i -lt $order.Count; $i++) {
        $batch = $order[$i]
        $env:PHOTOCRAFT_10540_WINDOW_BATCH = $batch
        $env:PHOTOCRAFT_10540_MASK_FILE = Join-Path $env:RUNNER_TEMP "quick10540-mask-$i.bin"
        $result = InvokeExactTest $binary $timing -Ignored
        $line = @($result | Where-Object { $_ -match '(?:^|\s)quick10540 elapsed_ns=\d+ pixels=\d+$' })
        if ($line.Count -ne 1) { throw "Expected one timing result for batch $batch" }
        $sample = [regex]::Match($line[0], 'elapsed_ns=(\d+) pixels=(\d+)')
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $env:PHOTOCRAFT_10540_MASK_FILE).Hash
        $pixels = [long]$sample.Groups[2].Value
        if ($i -eq 0) { $maskHash = $hash; $proxyPixels = $pixels }
        if ($maskHash -cne $hash -or $proxyPixels -ne $pixels) { throw "Selection coverage drifted at sample $i" }
        if ($i -ge 2) { $samples[$batch].Add([double]$sample.Groups[1].Value / 1000000) }
    }
    $medians = @{}
    foreach ($batch in '4', '1') {
        if ($samples[$batch].Count -ne 6) { throw "Expected six post-warmup samples for batch $batch" }
        $sorted = $samples[$batch] | Sort-Object
        $medians[$batch] = ($sorted[2] + $sorted[3]) / 2
    }
    $report = @"
24 MP Low Quality Preview to waitPreview in one Windows app binary
Four speculative windows: $($medians['4']) ms median. Samples: $($samples['4'] -join ', ').
One window at a time: $($medians['1']) ms median. Samples: $($samples['1'] -join ', ').
Exact selection coordinates and coverage SHA-256: $maskHash. Selected proxy pixels: $proxyPixels.
This compares window ordering on the full-resolution preview path. The original proxy-only app path is not tested here.
"@
    $report | Write-Host
    $report | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append

    $env:PHOTOCRAFT_10540_WINDOW_BATCH = '1'
    $env:PHOTOCRAFT_10540_TRACE = '1'
    $env:PHOTOCRAFT_10540_MASK_FILE = Join-Path $env:RUNNER_TEMP 'quick10540-traced-mask.bin'
    $trace = InvokeExactTest $binary $timing -Ignored
    if (@($trace | Where-Object { $_ -match 'quick10540 compute_ns\[' }).Count -ne 1 -or
        @($trace | Where-Object { $_ -match 'quick10540 worker compute_ns=' }).Count -ne 1) { throw 'Missing the exact preview phase trace' }
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $env:PHOTOCRAFT_10540_MASK_FILE).Hash -cne $maskHash) { throw 'Tracing changed the exact mask' }
} catch {
    $failed.Add("Windows timing or trace: $($_.Exception.Message)")
} finally {
    Remove-Item Env:PHOTOCRAFT_10540_WINDOW_BATCH, Env:PHOTOCRAFT_10540_TRACE, Env:PHOTOCRAFT_10540_MASK_FILE -ErrorAction SilentlyContinue
}

foreach ($selector in 'reduced_selection_keeps_thin_edits_and_sparse_default_coverage',
    'quick_selection_at_both_preview_scales_matches_the_committed_mask',
    'preview_cache_keeps_adjacent_inverts_together',
    'targeted_mask_edits_survive_quality_change_undo_and_redo',
    'changing_preview_quality_during_a_real_time_stroke_preserves_the_pending_edit',
    'brush_replay_commits_the_same_full_selection_at_each_quality',
    'the_preview_reuses_the_edits_it_applied',
    'real_time_refinement_previews_the_stroke_being_drawn') {
    try { InvokeExactTest $binary "$testPrefix$selector" | Out-Null }
    catch { $failed.Add("${selector}: $($_.Exception.Message)") }
}
if ($failed.Count) { throw ($failed -join "`n") }
