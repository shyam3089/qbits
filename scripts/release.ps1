<#
.SYNOPSIS
Prepares a Qbits release candidate without publishing.

.DESCRIPTION
This is the sole release entry point. Prepare creates an isolated detached worktree,
versions and validates both packages there, packs exact candidate archives, runs the
Firefox install gate and optional external security lab, and records hashes/identity. Release is
intentionally disabled until the owner approves publishing those exact verified archives
and the associated push/publication sequence. No mode commits, tags, pushes, or publishes.

Examples:
  .\scripts\release.ps1 -Mode Prepare -Version 1.2.0
  .\scripts\release.ps1 -Mode Prepare -Version 1.2.0 -AllowDirtyPreparation
#>
param(
    [ValidateSet('Prepare', 'Release')][string]$Mode = 'Prepare',
    [ValidatePattern('^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?$')][string]$Version = '1.2.0',
    [string]$ArtifactsDirectory,
    # Optional external verification; omission never disables framework gates.
    [string]$SecurityLab,
    [switch]$AllowDirtyPreparation
)

$ErrorActionPreference = 'Stop'
$repo = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$tag = "v$Version"
$npm = (Get-Command npm.cmd -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$npmCli = Join-Path (Split-Path -Parent $npm) 'node_modules\npm\bin\npm-cli.js'
$sourceHead = (& git.exe -C $repo rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve the source revision.' }
$sourceBranch = (& git.exe -C $repo branch --show-current).Trim()
$sourceStatus = @(& git.exe -C $repo status --porcelain=v1 --untracked-files=all)
if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect the source worktree.' }
$sourceClean = $sourceStatus.Count -eq 0
$utf8NoBom = New-Object Text.UTF8Encoding($false)

function Invoke-Native {
    param([string]$Name, [string]$File, [string[]]$Arguments, [string]$WorkingDirectory)
    Write-Host "Starting: $Name"
    Push-Location -LiteralPath $WorkingDirectory
    try {
        & $File @Arguments
        if ($LASTEXITCODE -ne 0) { throw "$Name failed (exit $LASTEXITCODE)." }
    } finally { Pop-Location }
    Write-Host "Completed: $Name"
}

function Test-Native {
    param([string]$File, [string[]]$Arguments, [string]$WorkingDirectory)
    Push-Location -LiteralPath $WorkingDirectory
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $File @Arguments 2>&1)
        return [ordered]@{ passed = ($LASTEXITCODE -eq 0); output = (($output | Select-Object -First 10) -join "`n") }
    } finally {
        $ErrorActionPreference = $previousPreference
        Pop-Location
    }
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-PackageContents([object]$Pack, [string]$Name) {
    $paths = @($Pack.files | ForEach-Object { $_.path })
    foreach ($required in @('package.json', 'LICENSE', 'NOTICE', 'TRADEMARKS.md', 'THIRD_PARTY_NOTICES.md')) {
        if ($required -notin $paths) { throw "$Name archive is missing $required." }
    }
    if ($Name -eq 'qbits') {
        foreach ($required in @('dist/lib/runtime/index.js', 'dist/lib/language/index.js', 'dist/lib/tooling/vite.js', 'tooling/install.mjs')) {
            if ($required -notin $paths) { throw "qbits archive is missing $required." }
        }
        if ($paths | Where-Object { $_ -match '(^|/)(tests|scripts|node_modules)(/|$)' }) {
            throw 'qbits archive contains tests, scripts, or node_modules.'
        }
    } elseif ('tooling/scaffold.mjs' -notin $paths) {
        throw 'create-qb archive is missing tooling/scaffold.mjs.'
    }
}

$tagCheck = Test-Native git.exe @('-C', $repo, 'show-ref', '--verify', '--quiet', "refs/tags/$tag") $repo
$tagAvailable = -not $tagCheck.passed
$npmAuth = Test-Native node.exe @($npmCli, 'whoami', '--fetch-retries=0') $repo
$npmAccess = Test-Native node.exe @($npmCli, 'access', 'list', 'packages', '--json', '--fetch-retries=0') $repo
$signingFormat = (& git.exe -C $repo config --get gpg.format 2>$null)
$signingKey = (& git.exe -C $repo config --get user.signingkey 2>$null)
$sshSigningReady = $signingFormat -eq 'ssh' -and -not [string]::IsNullOrWhiteSpace($signingKey)
$registryConflicts = @()
foreach ($name in @('qbits', 'create-qb')) {
    $lookup = Test-Native node.exe @($npmCli, 'view', "$name@$Version", 'version', '--json', '--fetch-retries=0') $repo
    if ($lookup.passed -and -not [string]::IsNullOrWhiteSpace($lookup.output)) { $registryConflicts += "$name@$Version" }
}

$preflight = [ordered]@{
    sourceHead = $sourceHead
    sourceBranch = $sourceBranch
    sourceClean = $sourceClean
    tagAvailable = $tagAvailable
    registryVersionAvailable = ($registryConflicts.Count -eq 0)
    registryConflicts = $registryConflicts
    npmAuthenticated = $npmAuth.passed
    npmIdentity = if ($npmAuth.passed) { $npmAuth.output.Trim() } else { $null }
    npmPublishAccessChecked = $npmAccess.passed
    sshSigningConfigured = $sshSigningReady
    signingFormat = if ($signingFormat) { $signingFormat.Trim() } else { $null }
    signingKey = if ($signingKey) { $signingKey.Trim() } else { $null }
    requestedVersion = $Version
}

Write-Host "Preflight: source=$sourceHead branch=$sourceBranch clean=$sourceClean tagAvailable=$tagAvailable npmAuthenticated=$($npmAuth.passed) npmAccess=$($npmAccess.passed) sshSigning=$sshSigningReady"

if ($Mode -eq 'Release') {
    throw 'Live release is disabled pending owner approval of exact-tarball publication and push/publication sequencing. Run -Mode Prepare only.'
}
if (-not $tagAvailable) { throw "Tag $tag already exists." }
if ($registryConflicts.Count) { throw "Registry version conflict: $($registryConflicts -join ', ')." }
$securityLabResult = [ordered]@{ status = 'SKIPPED'; reason = 'No external security lab supplied.' }
$runSecurityLab = $false
if (-not [string]::IsNullOrWhiteSpace($SecurityLab)) {
    try {
        if (-not (Test-Path -LiteralPath $SecurityLab -PathType Container)) { throw 'Directory does not exist.' }
        $labConfig = Get-Content -LiteralPath (Join-Path $SecurityLab 'package.json') -Raw | ConvertFrom-Json
        if ($labConfig.scripts.'test:security' -isnot [string] -or [string]::IsNullOrWhiteSpace($labConfig.scripts.'test:security') -or $labConfig.dependencies -isnot [pscustomobject]) {
            throw 'package.json must define scripts.test:security and dependencies.'
        }
        $labPath = Resolve-Path -LiteralPath $SecurityLab
        if ($labPath.Provider.Name -ne 'FileSystem') { throw 'Path must be a filesystem directory.' }
        $SecurityLab = $labPath.ProviderPath
        $runSecurityLab = $true
    } catch {
        $securityLabResult.reason = "Invalid external security lab '$SecurityLab': $($_.Exception.Message)"
        Write-Warning "Security lab SKIPPED: $($securityLabResult.reason)"
    }
}
if (-not $runSecurityLab) { Write-Host "Security lab SKIPPED: $($securityLabResult.reason)" }
if (-not $sourceClean -and -not $AllowDirtyPreparation) {
    throw 'The source worktree is not clean. Commit approved changes first, or use -AllowDirtyPreparation only for a non-publishable provisional candidate.'
}
if ($sourceStatus | Where-Object { $_.StartsWith('?? ', [StringComparison]::Ordinal) }) {
    throw 'Dirty preparation does not accept untracked files; add them to the index or prepare from a clean approved revision.'
}

if ([string]::IsNullOrWhiteSpace($ArtifactsDirectory)) {
    $ArtifactsDirectory = Join-Path (Split-Path -Parent $repo) "qbits-release-candidates\$tag-$($sourceHead.Substring(0,12))"
}
$ArtifactsDirectory = [IO.Path]::GetFullPath($ArtifactsDirectory)
if ($ArtifactsDirectory.StartsWith($repo + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'ArtifactsDirectory must be outside the source repository.'
}
if (Test-Path -LiteralPath $ArtifactsDirectory) { throw "Artifacts directory already exists: $ArtifactsDirectory" }
New-Item -ItemType Directory -Path $ArtifactsDirectory | Out-Null

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) "qbits-release-$([guid]::NewGuid().ToString('N'))"
$candidate = Join-Path $tempRoot 'source'
$patchPath = Join-Path $tempRoot 'source.patch'
$worktreeAdded = $false
$sourcePatchSha256 = $null

try {
    New-Item -ItemType Directory -Path $tempRoot | Out-Null
    Invoke-Native 'Create detached candidate worktree' git.exe @('-C', $repo, 'worktree', 'add', '--detach', $candidate, $sourceHead) $repo
    $worktreeAdded = $true
    if (-not $sourceClean) {
        & git.exe -C $repo diff --binary HEAD --output=$patchPath
        if ($LASTEXITCODE -ne 0) { throw 'Failed to capture the working-tree patch.' }
        $sourcePatchSha256 = Get-Sha256 $patchPath
        Invoke-Native 'Apply provisional source patch' git.exe @('-C', $candidate, 'apply', '--binary', $patchPath) $repo
    }

    Invoke-Native 'Install candidate dependencies' $npm @('ci', '--ignore-scripts', '--no-audit', '--no-fund') $candidate
    Invoke-Native 'Set isolated qbits version' $npm @('version', $Version, '--no-git-tag-version', '--ignore-scripts', '--allow-same-version') $candidate
    Invoke-Native 'Set isolated create-qb version' $npm @('version', $Version, '--no-git-tag-version', '--ignore-scripts', '--allow-same-version') (Join-Path $candidate 'packages\create')
    Write-Host 'Starting: Update isolated release metadata'
    $apiPath = Join-Path $candidate 'docs\api.md'
    $apiText = [IO.File]::ReadAllText($apiPath)
    $apiText = [Text.RegularExpressions.Regex]::Replace($apiText, '^# Qbits v\S+ public API', "# Qbits v$Version public API", [Text.RegularExpressions.RegexOptions]::Multiline)
    $apiText = [Text.RegularExpressions.Regex]::Replace($apiText, '(freezes the supported public surface for `v)[^`]+(`)', "`${1}$Version`${2}")
    [IO.File]::WriteAllText($apiPath, $apiText)
    $readmePath = Join-Path $candidate 'README.md'
    $readmeText = [IO.File]::ReadAllText($readmePath)
    $readmeText = [Text.RegularExpressions.Regex]::Replace($readmeText, '(The supported )\S+( public surface)', "`${1}$Version`${2}")
    $readmeText = [Text.RegularExpressions.Regex]::Replace($readmeText, '(qbits@|create-qb@)[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?', "`${1}$Version")
    [IO.File]::WriteAllText($readmePath, $readmeText)
    Write-Host 'Completed: Update isolated release metadata'
    Invoke-Native 'Synchronize generated metadata' $npm @('run', 'sync', '--ignore-scripts') $candidate
    Invoke-Native 'Build release candidate' $npm @('run', 'build', '--ignore-scripts') $candidate
    Invoke-Native 'Check generated metadata' $npm @('run', 'sync:check', '--ignore-scripts') $candidate
    Invoke-Native 'Check documentation' $npm @('run', 'test:docs', '--ignore-scripts') $candidate
    Invoke-Native 'Run serialized framework regression' $npm @('exec', '--', 'tsx', '--test', '--test-concurrency=1', 'tests/*.test.ts') $candidate

    $installTemp = Join-Path $tempRoot 'direct-install'
    New-Item -ItemType Directory -Path $installTemp | Out-Null
    $oldCli = $env:QBITS_INSTALL_NPM_CLI
    $oldTemp = $env:QBITS_INSTALL_TMP
    try {
        $env:QBITS_INSTALL_NPM_CLI = $npmCli
        $env:QBITS_INSTALL_TMP = $installTemp
        Invoke-Native 'Run packed direct-install Firefox gate' node.exe @('--test', 'tests/install.test.mjs') $candidate
    } finally {
        if ($null -eq $oldCli) { Remove-Item Env:QBITS_INSTALL_NPM_CLI -ErrorAction SilentlyContinue } else { $env:QBITS_INSTALL_NPM_CLI = $oldCli }
        if ($null -eq $oldTemp) { Remove-Item Env:QBITS_INSTALL_TMP -ErrorAction SilentlyContinue } else { $env:QBITS_INSTALL_TMP = $oldTemp }
    }

    Push-Location -LiteralPath $candidate
    try {
        $mainJson = @(& node.exe $npmCli pack --ignore-scripts --json --pack-destination $ArtifactsDirectory 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw 'Packing qbits failed.' }
        $mainPack = ($mainJson | ConvertFrom-Json)[0]
        $createJson = @(& node.exe $npmCli pack '.\packages\create' --ignore-scripts --json --pack-destination $ArtifactsDirectory 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw 'Packing create-qb failed.' }
        $createPack = ($createJson | ConvertFrom-Json)[0]
    } finally { Pop-Location }
    Assert-PackageContents $mainPack 'qbits'
    Assert-PackageContents $createPack 'create-qb'
    $mainTar = Join-Path $ArtifactsDirectory $mainPack.filename
    $createTar = Join-Path $ArtifactsDirectory $createPack.filename

    $mainManifest = Get-Content -LiteralPath (Join-Path $candidate 'package.json') -Raw | ConvertFrom-Json
    $createManifest = Get-Content -LiteralPath (Join-Path $candidate 'packages\create\package.json') -Raw | ConvertFrom-Json
    if ($mainManifest.version -ne $Version -or $createManifest.version -ne $Version) { throw 'Package versions are not aligned.' }

    if ($runSecurityLab) {
        $labCopy = Join-Path $tempRoot 'security-lab'
        New-Item -ItemType Directory -Path $labCopy | Out-Null
        Get-ChildItem -LiteralPath $SecurityLab -Force | Where-Object { $_.Name -notin @('node_modules', 'dist', 'reports', 'vendor') } |
            Copy-Item -Destination $labCopy -Recurse -Force
        $labPackagePath = Join-Path $labCopy 'package.json'
        $labPackage = Get-Content -LiteralPath $labPackagePath -Raw | ConvertFrom-Json
        $labPackage.dependencies | Add-Member -MemberType NoteProperty -Name qbits -Value ('file:' + ($mainTar -replace '\\', '/')) -Force
        [IO.File]::WriteAllText($labPackagePath, ($labPackage | ConvertTo-Json -Depth 20), $utf8NoBom)
        Invoke-Native 'Install isolated security lab' $npm @('install', '--ignore-scripts', '--no-audit', '--no-fund', '--package-lock=false') $labCopy
        $installedRuntime = Join-Path $labCopy 'node_modules\qbits\dist\lib\runtime\index.js'
        $frameworkBuild = [ordered]@{
            sourceRoot = ($candidate -replace '\\', '/')
            sourceHead = $sourceHead
            sourceState = if ($sourceClean) { 'clean committed source' } else { "provisional working-tree patch sha256:$sourcePatchSha256" }
            packageVersion = $Version
            tarball = ($mainTar -replace '\\', '/')
            tarballSha256 = Get-Sha256 $mainTar
            runtimeSha256 = Get-Sha256 $installedRuntime
        }
        [IO.File]::WriteAllText((Join-Path $labCopy 'framework-build.json'), ($frameworkBuild | ConvertTo-Json), $utf8NoBom)
        Invoke-Native 'Run external Firefox security lab' $npm @('run', 'test:security', '--ignore-scripts') $labCopy
        $labReport = Get-Content -LiteralPath (Join-Path $labCopy 'reports\latest.json') -Raw | ConvertFrom-Json
        $labArtifacts = Join-Path $ArtifactsDirectory 'security-lab'
        New-Item -ItemType Directory -Path $labArtifacts | Out-Null
        Copy-Item -LiteralPath (Join-Path $labCopy 'reports\latest.json') -Destination $labArtifacts
        Copy-Item -LiteralPath (Join-Path $labCopy 'reports\latest.md') -Destination $labArtifacts
        if ($labReport.summary.failed -gt 0) { throw 'External security lab reported failed checks.' }
        $securityLabResult = [ordered]@{ status = 'PASSED'; summary = $labReport.summary; framework = $labReport.framework; browser = $labReport.browser }
    }

    $candidateDiffPath = Join-Path $ArtifactsDirectory 'candidate-source.diff'
    & git.exe -C $candidate diff --binary HEAD --output=$candidateDiffPath
    if ($LASTEXITCODE -ne 0) { throw 'Failed to record the isolated candidate diff.' }
    $result = [ordered]@{
        schemaVersion = 1
        preparedAt = (Get-Date).ToUniversalTime().ToString('o')
        version = $Version
        tag = $tag
        source = [ordered]@{
            revision = $sourceHead
            branch = $sourceBranch
            clean = $sourceClean
            provisionalPatchSha256 = $sourcePatchSha256
            candidateDiffSha256 = Get-Sha256 $candidateDiffPath
        }
        preflight = $preflight
        publishEligible = ($sourceClean -and $preflight.npmAuthenticated -and $preflight.npmPublishAccessChecked -and $preflight.sshSigningConfigured -and $preflight.tagAvailable -and $preflight.registryVersionAvailable)
        packages = @(
            [ordered]@{ name = 'qbits'; version = $mainManifest.version; file = $mainPack.filename; sha256 = Get-Sha256 $mainTar; size = $mainPack.size; unpackedSize = $mainPack.unpackedSize; files = $mainPack.entryCount },
            [ordered]@{ name = 'create-qb'; version = $createManifest.version; file = $createPack.filename; sha256 = Get-Sha256 $createTar; size = $createPack.size; unpackedSize = $createPack.unpackedSize; files = $createPack.entryCount }
        )
        securityLab = $securityLabResult
        publication = [ordered]@{ enabled = $false; reason = 'Exact-tarball publication and sequencing require owner approval.' }
    }
    $manifestPath = Join-Path $ArtifactsDirectory 'candidate-manifest.json'
    [IO.File]::WriteAllText($manifestPath, ($result | ConvertTo-Json -Depth 20), $utf8NoBom)
    Write-Host "Prepared candidate: $manifestPath"
    Write-Host "qbits SHA-256: $((Get-Sha256 $mainTar))"
    Write-Host "create-qb SHA-256: $((Get-Sha256 $createTar))"
    Write-Host "Security lab: $($securityLabResult.status)"
    if (-not $result.publishEligible) { Write-Host 'Candidate is provisional/non-publishable because one or more release preflights are not satisfied.' }
} finally {
    if ($worktreeAdded) {
        & git.exe -C $repo worktree remove --force $candidate 2>$null
        & git.exe -C $repo worktree prune 2>$null
    }
    $resolvedTemp = [IO.Path]::GetFullPath($tempRoot)
    $systemTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ((Test-Path -LiteralPath $resolvedTemp) -and $resolvedTemp.StartsWith($systemTemp, [StringComparison]::OrdinalIgnoreCase) -and (Split-Path -Leaf $resolvedTemp) -like 'qbits-release-*') {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
    }
}
