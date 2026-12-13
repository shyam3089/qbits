<#
.SYNOPSIS
Prepares or publishes exact Qbits release archives.

.DESCRIPTION
This is the sole release entry point. Prepare creates an isolated detached worktree,
versions and validates both packages there, packs exact candidate archives, runs the
Firefox install gate and optional external security lab, and records hashes/identity.
Release accepts previous regression/browser testing, builds and verifies both packages,
signs the release commit/tag, publishes exact archives under a staging dist-tag, then
promotes both to latest and pushes Git atomically. Login and publication remain interactive.
Retained archives and a candidate manifest allow the same Release command to resume.
A resume checks public package metadata and requests npm access only before a registry write.

Examples:
  .\scripts\release.ps1 -Mode Prepare -Version 1.2.0
  .\scripts\release.ps1 -Mode Prepare -Version 1.2.0 -AllowDirtyPreparation
  .\scripts\release.ps1 -Mode Release -Version 1.2.0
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
$registry = 'https://registry.npmjs.org/'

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
        return [ordered]@{ passed = ($LASTEXITCODE -eq 0); output = ($output -join "`n") }
    } finally {
        $ErrorActionPreference = $previousPreference
        Pop-Location
    }
}

function Get-NpmAuthentication {
    param([bool]$Interactive)
    $auth = Test-Native node.exe @($npmCli, 'whoami', "--registry=$registry", '--fetch-retries=0') $repo
    if (-not $auth.passed -and $Interactive) {
        if ($auth.output -notmatch '\b(E401|ENEEDAUTH)\b') {
            throw 'Cannot check npm authentication (registry/network error). No login or publication attempted.'
        }
        Write-Host 'Authentication required. Complete npm web login/2FA in your browser.'
        # Inherit this console and wait: npm prints its own URL and handles browser/2FA.
        # Never capture login/publish output or credentials in the candidate manifest.
        Invoke-Native 'Interactive npm login (cancel to stop)' $npm @('login', '--auth-type=web', "--registry=$registry") $repo
        $auth = Test-Native node.exe @($npmCli, 'whoami', "--registry=$registry", '--fetch-retries=0') $repo
        if (-not $auth.passed) { throw 'npm login did not establish authentication. Release stopped.' }
    }
    $script:npmAuth = $auth
}

function Get-NpmPublishAccess {
    $access = Test-Native node.exe @($npmCli, 'access', 'list', 'packages', '--json', "--registry=$registry", '--fetch-retries=0') $repo
    if ($access.passed) {
        try {
            $permissions = $access.output | ConvertFrom-Json
            $access.passed = ($permissions.qbits -eq 'read-write' -and $permissions.'create-qb' -eq 'read-write')
        } catch { $access.passed = $false }
    }
    return $access
}

function Initialize-NpmAccess([bool]$Interactive) {
    if ($script:npmAccess.passed) { return }
    Get-NpmAuthentication -Interactive $Interactive
    $script:npmAccess = Get-NpmPublishAccess
    if ($Interactive -and -not $script:npmAccess.passed) {
        throw 'The authenticated npm account must have read-write publishing permission for both qbits and create-qb. Release stopped.'
    }
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-Integrity([string]$Path) {
    $sha = [Security.Cryptography.SHA512]::Create()
    $stream = [IO.File]::OpenRead($Path)
    try { return 'sha512-' + [Convert]::ToBase64String($sha.ComputeHash($stream)) }
    finally { $stream.Dispose(); $sha.Dispose() }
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

function Save-Candidate($Result, [string]$Path) {
    [IO.File]::WriteAllText("$Path.tmp", ($Result | ConvertTo-Json -Depth 30), $utf8NoBom)
    Move-Item -LiteralPath "$Path.tmp" -Destination $Path -Force
}

function Get-PublishedPackage([string]$Name) {
    $lookup = Test-Native node.exe @($npmCli, 'view', "$Name@$Version", '--json', "--registry=$registry", '--fetch-retries=0') $repo
    if ($lookup.passed) { return ($lookup.output | ConvertFrom-Json) }
    if ($lookup.output -match '\bE404\b') { return $null }
    throw "Cannot verify $Name@$Version in npm. Retained release can be resumed; no success assumed."
}

function Assert-PublishedPackage($Expected, $Actual) {
    if ($null -eq $Actual -or $Actual.name -ne $Expected.name -or $Actual.version -ne $Version -or $Actual.dist.integrity -ne $Expected.integrity) {
        throw "Registry identity/integrity mismatch for $($Expected.name)@$Version. Do not overwrite or unpublish."
    }
    foreach ($property in $Expected.installation.bin.PSObject.Properties) {
        $actualBin = $Actual.bin.($property.Name)
        if (-not $actualBin -or ($actualBin -replace '^\./', '') -ne ($property.Value -replace '^\./', '')) {
            throw "Registry installation bin mismatch for $($Expected.name)."
        }
    }
    if ($Actual.engines.node -ne $Expected.installation.engines.node) { throw "Registry Node engine mismatch for $($Expected.name)." }
}

function Complete-Release($Result, [string]$ManifestPath) {
    # State and archives survive failures. Rerunning this same command verifies remote
    # integrity before skipping any already-published version; it never unpublishes.
    $step = 'Verify retained candidate'
    try {
        if (@($Result.packages).Count -ne 2 -or ($Result.packages.name -join ',') -ne 'qbits,create-qb') { throw 'Unexpected release package set.' }
        foreach ($package in $Result.packages) {
            if ($package.version -ne $Version -or [IO.Path]::GetFileName($package.file) -ne $package.file) { throw 'Invalid retained package identity/path.' }
            if ((Get-Sha256 (Join-Path $ArtifactsDirectory $package.file)) -ne $package.sha256) { throw "Retained archive hash mismatch: $($package.name)." }
        }
        $diffPath = Join-Path $ArtifactsDirectory 'candidate-source.diff'
        if ((Get-Sha256 $diffPath) -ne $Result.source.candidateDiffSha256) { throw 'Retained source diff hash mismatch.' }
        $head = (& git.exe -C $repo rev-parse HEAD).Trim()
        if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve release HEAD.' }
        $expectedHead = if ($Result.publication.commit) { $Result.publication.commit } else { $Result.source.revision }
        if ($head -ne $expectedHead -or @(& git.exe -C $repo status --porcelain=v1 --untracked-files=all).Count) {
            throw 'Git differs from the retained release state. Inspect retained changes/signing failure before resuming; no automatic rollback.'
        }
        # Fetch only; no merge/rebase/force push. Refuse a divergent remote branch.
        Invoke-Native 'Fetch release branch' git.exe @('-C', $repo, 'fetch', 'origin', "refs/heads/$sourceBranch") $repo
        Invoke-Native 'Check remote ancestry' git.exe @('-C', $repo, 'merge-base', '--is-ancestor', 'FETCH_HEAD', $head) $repo
        $remoteTag = Test-Native git.exe @('-C', $repo, 'ls-remote', '--tags', 'origin', "refs/tags/$tag", "refs/tags/$tag^{}") $repo
        if (-not $remoteTag.passed) { throw 'Cannot check remote tag.' }
        if ($remoteTag.output -and (-not $Result.publication.commit -or $remoteTag.output -notmatch "(?m)^$($Result.publication.commit)\s+refs/tags/$([regex]::Escape($tag))\^\{\}\r?$")) {
            throw "Remote tag $tag already exists at a different/unverified release."
        }
        if (-not $Result.publication.commit) {
            $step = 'Create signed release commit'
            Invoke-Native 'Check release metadata patch' git.exe @('-C', $repo, 'apply', '--check', $diffPath) $repo
            Invoke-Native 'Apply verified release metadata' git.exe @('-C', $repo, 'apply', '--binary', $diffPath) $repo
            Invoke-Native 'Stage release metadata' git.exe @('-C', $repo, 'add', '-u') $repo
            Invoke-Native 'Sign release commit' git.exe @('-C', $repo, 'commit', '-S', '-m', "Release $tag [skip ci]") $repo
            $Result.publication.commit = (& git.exe -C $repo rev-parse HEAD).Trim()
            if ($LASTEXITCODE -ne 0) { throw 'Cannot record signed release commit.' }
            Save-Candidate $Result $ManifestPath
        }
        $step = 'Create signed release tag'
        $localTag = Test-Native git.exe @('-C', $repo, 'rev-parse', '--verify', "refs/tags/$tag^{}") $repo
        if ($localTag.passed) {
            if ($localTag.output.Trim() -ne $Result.publication.commit) { throw 'Local release tag points to another commit.' }
        } else {
            Invoke-Native 'Sign release tag' git.exe @('-C', $repo, 'tag', '-s', $tag, $Result.publication.commit, '-m', "Qbits $tag [skip ci]") $repo
        }
        # Successful signing commands plus SSH signature markers prevent accepting an
        # unsigned pre-existing tag/commit during recovery. Never disable signing.
        foreach ($object in @($Result.publication.commit, "refs/tags/$tag")) {
            $signed = Test-Native git.exe @('-C', $repo, 'cat-file', '-p', $object) $repo
            if (-not $signed.passed -or $signed.output -notmatch 'BEGIN SSH SIGNATURE') { throw "Missing SSH signature on $object." }
        }
        $stagingTag = "release-$($Version -replace '[^0-9A-Za-z-]', '-')"
        foreach ($package in $Result.packages) {
            $step = "Publish/verify $($package.name)"
            $published = Get-PublishedPackage $package.name
            if ($null -eq $published) {
                Initialize-NpmAccess -Interactive $true
                $archive = Join-Path $ArtifactsDirectory $package.file
                # Direct, synchronous invocation preserves npm's OTP/security-key UI.
                Invoke-Native "Publish $($package.name)@$Version" $npm @('publish', $archive, '--ignore-scripts', '--access=public', "--tag=$stagingTag", "--registry=$registry") $repo
                $published = Get-PublishedPackage $package.name
            }
            Assert-PublishedPackage $package $published
            $package.publicationStatus = 'VERIFIED'
            Save-Candidate $Result $ManifestPath
        }
        # Promote only after both immutable versions have been verified. A failed
        # promotion is recorded and can be resumed without republishing either tarball.
        foreach ($package in $Result.packages) {
            $step = "Promote/verify $($package.name) latest"
            $published = Get-PublishedPackage $package.name
            Assert-PublishedPackage $package $published
            if ($published.'dist-tags'.latest -ne $Version) {
                Initialize-NpmAccess -Interactive $true
                Invoke-Native "Set $($package.name) latest" $npm @('dist-tag', 'add', "$($package.name)@$Version", 'latest', "--registry=$registry") $repo
                $published = Get-PublishedPackage $package.name
            }
            if ($published.'dist-tags'.latest -ne $Version) { throw "latest verification failed for $($package.name)." }
            $package.publicationStatus = 'LATEST_VERIFIED'
            Save-Candidate $Result $ManifestPath
        }
        $step = 'Push signed release commit and tag'
        # The tip commit includes GitHub's skip directive; existing CI is not changed.
        Invoke-Native 'Push release atomically (no force)' git.exe @('-C', $repo, 'push', '--atomic', 'origin', "$($Result.publication.commit):refs/heads/$sourceBranch", "refs/tags/$tag`:refs/tags/$tag") $repo
        $remote = Test-Native git.exe @('-C', $repo, 'ls-remote', 'origin', "refs/heads/$sourceBranch", "refs/tags/$tag^{}") $repo
        foreach ($ref in @("refs/heads/$sourceBranch", "refs/tags/$tag^{}")) {
            if (-not $remote.passed -or $remote.output -notmatch "(?m)^$($Result.publication.commit)\s+$([regex]::Escape($ref))\r?$") { throw "Remote verification failed for $ref." }
        }
        $Result.publication.status = 'COMPLETE'
        $Result.publication.lastStep = 'All registry and Git checks verified'
        Save-Candidate $Result $ManifestPath
        Write-Host "Release completed: https://www.npmjs.com/package/qbits/v/$Version"
        Write-Host "https://www.npmjs.com/package/create-qb/v/$Version"
        Write-Host "Git release tag: $tag ($($Result.publication.commit))"
    } catch {
        $Result.publication.status = 'INCOMPLETE'
        $Result.publication.lastStep = $step
        Save-Candidate $Result $ManifestPath
        Write-Warning "Release incomplete at '$step'. Archives/state retained at $ArtifactsDirectory. Resolve authentication/signing/network issues, then rerun the same Release command. No rollback or success assumed."
        throw
    }
}

$tagCheck = Test-Native git.exe @('-C', $repo, 'show-ref', '--verify', '--quiet', "refs/tags/$tag") $repo
$tagAvailable = -not $tagCheck.passed
$signingFormat = (& git.exe -C $repo config --get gpg.format 2>$null)
$signingKey = (& git.exe -C $repo config --get user.signingkey 2>$null)
$sshSigningReady = $signingFormat -eq 'ssh' -and -not [string]::IsNullOrWhiteSpace($signingKey)
if ($Mode -eq 'Release') {
    if ($AllowDirtyPreparation -or -not $sourceClean) { throw 'Release requires a clean Git worktree. Commit approved source/script changes first.' }
    if (-not $sshSigningReady) { throw 'Release requires SSH signing (gpg.format=ssh and user.signingkey).' }
    if ([string]::IsNullOrWhiteSpace($sourceBranch)) { throw 'Release requires an attached Git branch.' }
    if ([string]::IsNullOrWhiteSpace($ArtifactsDirectory)) {
        $ArtifactsDirectory = Join-Path (Split-Path -Parent $repo) "qbits-release-candidates\$tag-release"
    }
    $ArtifactsDirectory = [IO.Path]::GetFullPath($ArtifactsDirectory)
    if ($ArtifactsDirectory -eq $repo -or $ArtifactsDirectory.StartsWith($repo + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'ArtifactsDirectory must be outside the source repository.'
    }
    $resumePath = Join-Path $ArtifactsDirectory 'candidate-manifest.json'
    if (Test-Path -LiteralPath $resumePath) {
        $retained = Get-Content -LiteralPath $resumePath -Raw | ConvertFrom-Json
        if (-not $retained.publication.enabled -or $retained.version -ne $Version -or $retained.source.branch -ne $sourceBranch) {
            throw 'Retained candidate does not match this Release invocation.'
        }
        Complete-Release $retained $resumePath
        return
    }
}
Initialize-NpmAccess -Interactive ($Mode -eq 'Release')
$registryConflicts = @()
foreach ($name in @('qbits', 'create-qb')) {
    $lookup = Test-Native node.exe @($npmCli, 'view', "$name@$Version", 'version', '--json', "--registry=$registry", '--fetch-retries=0') $repo
    if ($lookup.passed -and -not [string]::IsNullOrWhiteSpace($lookup.output)) { $registryConflicts += "$name@$Version" }
    elseif (-not $lookup.passed -and $lookup.output -notmatch '\bE404\b') { throw "Cannot verify registry version availability for $name. Release stopped." }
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

if (-not $tagAvailable) { throw "Tag $tag already exists." }
if ($registryConflicts.Count) { throw "Registry version conflict: $($registryConflicts -join ', ')." }
$securityLabResult = [ordered]@{ status = 'SKIPPED'; reason = 'No external security lab supplied.' }
$runSecurityLab = $false
if ($Mode -eq 'Release') { $securityLabResult.reason = 'Previous testing accepted; external tests are excluded from publication.' }
if ($Mode -ne 'Release' -and -not [string]::IsNullOrWhiteSpace($SecurityLab)) {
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
    if ($Mode -eq 'Prepare') {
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
    } else {
        Write-Host 'Regression and direct-install Firefox tests SKIPPED: previous testing accepted for publication.'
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
    if ($mainManifest.name -ne 'qbits' -or $createManifest.name -ne 'create-qb' -or $mainManifest.version -ne $Version -or $createManifest.version -ne $Version) { throw 'Package names/versions are not aligned.' }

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
            [ordered]@{ name = 'qbits'; version = $mainManifest.version; file = $mainPack.filename; sha256 = Get-Sha256 $mainTar; integrity = Get-Integrity $mainTar; installation = [ordered]@{ bin = $mainManifest.bin; engines = $mainManifest.engines }; publicationStatus = 'NOT_PUBLISHED'; size = $mainPack.size; unpackedSize = $mainPack.unpackedSize; files = $mainPack.entryCount },
            [ordered]@{ name = 'create-qb'; version = $createManifest.version; file = $createPack.filename; sha256 = Get-Sha256 $createTar; integrity = Get-Integrity $createTar; installation = [ordered]@{ bin = $createManifest.bin; engines = $createManifest.engines }; publicationStatus = 'NOT_PUBLISHED'; size = $createPack.size; unpackedSize = $createPack.unpackedSize; files = $createPack.entryCount }
        )
        securityLab = $securityLabResult
        regression = if ($Mode -eq 'Prepare') { 'PASSED' } else { 'SKIPPED: previous testing accepted' }
        directInstallFirefox = if ($Mode -eq 'Prepare') { 'PASSED' } else { 'SKIPPED: previous testing accepted' }
        publication = [ordered]@{ enabled = ($Mode -eq 'Release'); status = 'PREPARED'; commit = $null; lastStep = 'Candidate prepared' }
    }
    $manifestPath = Join-Path $ArtifactsDirectory 'candidate-manifest.json'
    Save-Candidate $result $manifestPath
    Write-Host "Prepared candidate: $manifestPath"
    Write-Host "qbits SHA-256: $((Get-Sha256 $mainTar))"
    Write-Host "create-qb SHA-256: $((Get-Sha256 $createTar))"
    Write-Host "Security lab: $($securityLabResult.status)"
    if (-not $result.publishEligible) { Write-Host 'Candidate is provisional/non-publishable because one or more release preflights are not satisfied.' }
    if ($Mode -eq 'Release') {
        if (-not $result.publishEligible) { throw 'Required release preflights failed. Nothing published.' }
        Complete-Release (Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json) $manifestPath
    }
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
