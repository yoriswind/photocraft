$ErrorActionPreference = 'Stop'
$root = Split-Path (Split-Path $PSScriptRoot)
$paths = @{
    baseline = '0ec46b1409f0459b6b935d4e656fc331ae5de143'
    candidate = 'a8b240cc260733c005cb4b51afe3741194b1fdf0'
}
$uiTestFile = 'crates/ui-egui/src/dialogs/select_mask_ui/tests.rs'
$testPrefix = 'dialogs::select_mask_ui::tests::'
$timing = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'timing.rs')
$binaries = @{}

function CheckExit([string]$Message) {
    if ($LASTEXITCODE -ne 0) { throw "$Message, exit $LASTEXITCODE" }
}

function ExactTest([string]$Binary, [string]$Selector, [switch]$Ignored) {
    $options = @('--exact', $Selector, '--test-threads=1', '--nocapture')
    if ($Ignored) { $options += '--ignored' }
    $result = @(& $Binary @options)
    CheckExit "Test $Selector"
    $result | Write-Host
    if (@($result | Where-Object { $_ -match '^running 1 test$' }).Count -ne 1) {
        throw "No exact single test ran for $Selector"
    }
    return $result
}

foreach ($variant in 'baseline', 'candidate') {
    $source = Join-Path $env:RUNNER_TEMP "quick10540-$variant"
    git -C $root worktree add --detach $source $paths[$variant]
    CheckExit "Prepare $variant source"
    if ((git -C $source rev-parse HEAD) -cne $paths[$variant]) { throw "$variant SHA changed" }
    [IO.File]::AppendAllText((Join-Path $source $uiTestFile), $timing)
    Push-Location -LiteralPath $source
    try {
        rustc -vV
        CheckExit 'Read toolchain'
        if ($variant -eq 'candidate') {
            cargo test --locked --release -p photocraft-algo --lib quadrant_certificate_matches_uniform_full_cuts_and_falls_back_on_a_mixed_cut -- --nocapture
            CheckExit 'Quadrant parity and fallback'
        }
        $rows = @(& cargo test --locked --release -p photocraft-ui-egui --lib --no-run --message-format=json-render-diagnostics)
        $status = $LASTEXITCODE
        $records = @($rows | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable })
        $records | Where-Object reason -eq 'compiler-message' | ForEach-Object { $_.message.rendered | Write-Host }
        if ($status -ne 0) { throw "Compile $variant UI release harness, exit $status" }
        $artifact = @($records |
            Where-Object { $_.reason -eq 'compiler-artifact' -and $_.target.name -eq 'photocraft_ui_egui' -and $_.profile.test -and $_.executable })
        if ($artifact.Count -ne 1) { throw "Expected one exact UI test executable for $variant" }
        $binary = Join-Path $env:RUNNER_TEMP "quick10540-$variant.exe"
        Copy-Item -LiteralPath $artifact[0].executable -Destination $binary
        $binaries[$variant] = $binary
        Get-FileHash -Algorithm SHA256 -LiteralPath $binary
        if ($variant -eq 'candidate') {
            foreach ($selector in 'reduced_selection_keeps_thin_edits_and_sparse_default_coverage',
                'quick_selection_at_both_preview_scales_matches_the_committed_mask',
                'preview_cache_keeps_adjacent_inverts_together',
                'targeted_mask_edits_survive_quality_change_undo_and_redo',
                'changing_preview_quality_during_a_real_time_stroke_preserves_the_pending_edit',
                'the_preview_reuses_the_edits_it_applied',
                'real_time_refinement_previews_the_stroke_being_drawn') {
                ExactTest $binary "$testPrefix$selector" | Out-Null
            }
        }
    } finally {
        Pop-Location
    }
}

$samples = @{baseline = [Collections.Generic.List[double]]::new(); candidate = [Collections.Generic.List[double]]::new()}
$pixelCounts = @{}
$order = 'baseline', 'candidate', 'baseline', 'candidate', 'candidate', 'baseline', 'baseline', 'candidate'
for ($i = 0; $i -lt $order.Count; $i++) {
    $variant = $order[$i]
    $out = ExactTest $binaries[$variant] "${testPrefix}quick_selection_low_preview_24mp_timing" -Ignored
    $line = @($out | Where-Object { $_ -match '(?:^|\s)quick10540 elapsed_ns=\d+ pixels=\d+$' })
    if ($line.Count -ne 1) { throw "Expected one timing line for $variant" }
    $match = [regex]::Match($line[0], 'elapsed_ns=(\d+) pixels=(\d+)')
    $pixels = [long]$match.Groups[2].Value
    if ($pixelCounts.ContainsKey($variant) -and $pixels -ne $pixelCounts[$variant]) { throw 'The selected pixel count drifted across runs' }
    $pixelCounts[$variant] = $pixels
    if ($i -ge 2) { $samples[$variant].Add([double]$match.Groups[1].Value / 1000000) }
}
$baseline = ($samples.baseline | Sort-Object)[1]
$candidate = ($samples.candidate | Sort-Object)[1]
$ratio = $candidate / $baseline
$summary = @"
24 MP Low Quality Preview to waitPreview on this Windows runner

Baseline median: $baseline ms, samples $($samples.baseline -join ', '), $($pixelCounts.baseline) proxy pixels
Candidate median: $candidate ms, samples $($samples.candidate -join ', '), $($pixelCounts.candidate) proxy pixels
Candidate / baseline: $ratio
"@
$summary | Write-Host
$summary | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Append
