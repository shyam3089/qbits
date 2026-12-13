import nodeTest from 'node:test';
const test = process.platform === 'win32' ? nodeTest : nodeTest.skip;
import assert from 'node:assert/strict';
import {readFileSync, mkdtempSync, writeFileSync, rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {spawnSync} from 'node:child_process';

const source = readFileSync(new URL('../scripts/release.ps1', import.meta.url), 'utf8');
const optional = source.slice(source.indexOf('$securityLabResult ='), source.indexOf('if (-not $sourceClean'));
const external = source.slice(source.indexOf('    if ($runSecurityLab)'), source.indexOf('    $candidateDiffPath'));
const eligibility = source.match(/publishEligible = (.*)/)![1];

// Real PowerShell/native invocations, with a fixture npm CLI instead of the registry.
// No credentials, real login, Git mutation, or publication are used by these tests.
function authentication(scenario: string, mode = 'Release') {
  const root = mkdtempSync(join(tmpdir(), 'qbits-release-auth-'));
  try {
    const cli = join(root, 'npm.cjs');
    const calls = join(root, 'calls.jsonl');
    writeFileSync(cli, `
const fs = require('node:fs');
const path = require('node:path');
const args = process.argv.slice(2), command = args[0];
const marker = path.join(__dirname, 'authenticated');
fs.appendFileSync(${JSON.stringify(calls)}, JSON.stringify(args) + '\\n');
if (command === 'whoami') {
  if (${JSON.stringify(scenario)} === 'network') { console.error('npm error ECONNRESET'); process.exit(1); }
  if (${JSON.stringify(scenario)} === 'authenticated' || fs.existsSync(marker)) { console.log('fixture-owner'); process.exit(0); }
  console.error('npm error ' + (${JSON.stringify(scenario)} === 'needauth' ? 'ENEEDAUTH' : 'E401')); process.exit(1);
}
if (command === 'login') {
  console.log('npm login URL: https://www.npmjs.com/login/fixture');
  if (${JSON.stringify(scenario)} === 'cancel') { console.error('Login cancelled'); process.exit(1); }
  if (${JSON.stringify(scenario)} !== 'still-unauthenticated') fs.writeFileSync(marker, 'fixture');
  process.exit(0);
}
if (command === 'access') {
  console.log(JSON.stringify({qbits:'read-write','create-qb':${JSON.stringify(scenario)} === 'no-access' ? 'read-only' : 'read-write'}));
  process.exit(0);
}
throw Error('Unexpected npm command; publication is forbidden in this fixture');
`);
    const npm = join(root, 'npm.cmd');
    writeFileSync(npm, `@echo off\r\n"${process.execPath}" "${cli}" %*\r\n`);
    const functions = source.slice(source.indexOf('function Invoke-Native'), source.indexOf('function Get-Sha256'));
    const quote = (value: string) => "'" + value.replaceAll("'", "''") + "'";
    const script = join(root, 'auth.ps1');
    writeFileSync(script, `
$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
$npm = ${quote(npm)}
$npmCli = ${quote(cli)}
$registry = 'https://registry.npmjs.org/'
$Mode = ${quote(mode)}
${functions}
Write-Host "START_PID=$PID"
Initialize-NpmAccess -Interactive ($Mode -eq 'Release')
Write-Host "RESUMED_PID=$PID"
Write-Host "AUTHENTICATED=$($npmAuth.passed)"
`);
    const result = spawnSync('powershell.exe', ['-NoProfile', '-File', script], {encoding: 'utf8', windowsHide: true, timeout: 30000});
    const recorded = readFileSync(calls, 'utf8').trim().split(/\r?\n/).map(line => JSON.parse(line) as string[]);
    return {status: result.status, output: result.stdout + result.stderr, calls: recorded};
  } finally { rmSync(root, {recursive: true, force: true}); }
}

for (const scenario of ['expired', 'needauth']) test(`web login resumes the same PowerShell process: ${scenario}`, () => {
  const r = authentication(scenario);
  assert.equal(r.status, 0, r.output);
  assert.deepEqual(r.calls.map(args => args[0]), ['whoami', 'login', 'whoami', 'access']);
  assert.deepEqual(r.calls[1], ['login', '--auth-type=web', '--registry=https://registry.npmjs.org/']);
  assert.match(r.output, /https:\/\/www.npmjs.com\/login\/fixture/);
  assert.equal(r.output.match(/START_PID=(\d+)/)![1], r.output.match(/RESUMED_PID=(\d+)/)![1]);
  assert.match(r.output, /AUTHENTICATED=True/);
});

test('authenticated release skips login and checks both package permissions', () => {
  const r = authentication('authenticated');
  assert.equal(r.status, 0, r.output);
  assert.deepEqual(r.calls.map(args => args[0]), ['whoami', 'access']);
});

for (const [scenario, commands, message] of [
  ['network', ['whoami'], /registry\/network error/],
  ['cancel', ['whoami', 'login'], /Interactive npm login.*failed/],
  ['still-unauthenticated', ['whoami', 'login', 'whoami'], /did not establish authentication/],
  ['no-access', ['whoami', 'login', 'whoami', 'access'], /read-write publishing permission for both/],
] as const) test(`authentication failure stops before release: ${scenario}`, () => {
  const r = authentication(scenario);
  assert.notEqual(r.status, 0, r.output);
  assert.deepEqual(r.calls.map(args => args[0]), commands);
  assert.match(r.output, message);
  assert.ok(!r.output.includes('RESUMED_PID='));
});

test('Prepare remains noninteractive when npm authentication is unavailable', () => {
  const r = authentication('expired', 'Prepare');
  assert.equal(r.status, 0, r.output);
  assert.deepEqual(r.calls.map(args => args[0]), ['whoami', 'access']);
  assert.match(r.output, /AUTHENTICATED=False/);
});

function publication(scenario: string) {
  const root = mkdtempSync(join(tmpdir(), 'qbits-release-publication-'));
  try {
    const functions = source.slice(source.indexOf('function Invoke-Native'), source.indexOf('$tagCheck ='));
    const script = join(root, 'publication.ps1');
    writeFileSync(script, `
$ErrorActionPreference = 'Stop'
$repo = $PSScriptRoot
$ArtifactsDirectory = $PSScriptRoot
$Version = '1.2.0'
$tag = 'v1.2.0'
$sourceBranch = 'main'
$npm = 'fixture-npm'
$npmCli = 'fixture-cli'
$registry = 'https://registry.npmjs.org/'
$utf8NoBom = New-Object Text.UTF8Encoding($false)
${functions}
$script:head = 'source-revision'
$script:tagged = $false
$script:pushed = $false
$script:failedOnce = $false
$script:events = @()
$script:published = @{}
$scenario = '${scenario}'
function git.exe {
    if ($args -contains 'rev-parse') { $script:head }
    elseif ($args -notcontains 'status') { throw 'Unexpected direct Git call' }
    $global:LASTEXITCODE = 0
}
function Invoke-Native($Name, $File, $Arguments, $WorkingDirectory) {
    $script:events += $Name
    if ($Name -eq 'Sign release commit') { $script:head = 'signed-release-revision' }
    if ($Name -eq 'Sign release tag') { $script:tagged = $true }
    if ($Name -like 'Publish *@*') {
        $name = if ($Name -like 'Publish qbits@*') { 'qbits' } else { 'create-qb' }
        if ($scenario -eq 'partial' -and $name -eq 'create-qb' -and -not $script:failedOnce) { $script:failedOnce = $true; throw 'Fixture second publish failure' }
        $package = $result.packages | Where-Object { $_.name -eq $name }
        $script:published[$name] = [pscustomobject]@{ name=$name; version=$Version; dist=@{integrity=$package.integrity}; bin=$package.installation.bin; engines=$package.installation.engines; 'dist-tags'=@{latest='1.1.0'} }
    }
    if ($Name -like 'Set * latest') {
        $name = $Name.Split(' ')[1]
        if ($scenario -eq 'promotion-failure' -and $name -eq 'create-qb' -and -not $script:failedOnce) { $script:failedOnce = $true; throw 'Fixture promotion failure' }
        $script:published[$name].'dist-tags'.latest = $Version
    }
    if ($Name -eq 'Push release atomically (no force)') {
        if ($scenario -eq 'push-failure' -and -not $script:failedOnce) { $script:failedOnce = $true; throw 'Fixture push failure' }
        $script:pushed = $true
    }
}
function Test-Native($File, $Arguments, $WorkingDirectory) {
    $output = ''; $passed = $true
    if ($Arguments -contains 'view') {
        $name = $Arguments[2].Split('@')[0]
        if ($script:published.ContainsKey($name)) { $output = $script:published[$name] | ConvertTo-Json -Depth 20 -Compress }
        else { $passed=$false; $output='E404' }
    } elseif ($Arguments -contains 'whoami' -or $Arguments -contains 'access') {
        $script:events += $Arguments[1]
        $output = if ($Arguments -contains 'whoami') { 'fixture-owner' } else { '{"qbits":"read-write","create-qb":"read-write"}' }
    } elseif ($Arguments -contains 'ls-remote') {
        if ($script:pushed) { $output = "signed-release-revision refs/heads/main" + [Environment]::NewLine + "signed-release-revision refs/tags/v1.2.0^{}" }
    } elseif ($Arguments -contains 'rev-parse') {
        $passed=$script:tagged; $output='signed-release-revision'
    } elseif ($Arguments -contains 'cat-file') {
        $output = '-----BEGIN SSH SIGNATURE-----'
    } else { throw 'Unexpected native probe' }
    return @{passed=$passed; output=$output}
}
Set-Content (Join-Path $PSScriptRoot 'candidate-source.diff') 'fixture diff'
$packages = foreach ($name in @('qbits','create-qb')) {
    $file = "$name-1.2.0.tgz"
    Set-Content (Join-Path $PSScriptRoot $file) "fixture $name archive"
    [ordered]@{name=$name;version=$Version;file=$file;sha256=(Get-Sha256 (Join-Path $PSScriptRoot $file));integrity=(Get-Integrity (Join-Path $PSScriptRoot $file));installation=@{bin=@{qb='dist/cli.js'};engines=@{node='>=22'}};publicationStatus='NOT_PUBLISHED'}
}
$manifestPath = Join-Path $PSScriptRoot 'candidate-manifest.json'
$result = @{version=$Version;source=@{revision='source-revision';branch='main';candidateDiffSha256=(Get-Sha256 (Join-Path $PSScriptRoot 'candidate-source.diff'))};packages=@($packages);publication=@{enabled=$true;commit=$null;status='PREPARED';lastStep='Prepared'}}
Save-Candidate $result $manifestPath
$result = Get-Content $manifestPath -Raw | ConvertFrom-Json
if ($scenario -eq 'tamper') { Set-Content (Join-Path $PSScriptRoot 'qbits-1.2.0.tgz') 'changed' }
$firstFailed = $false
try { Complete-Release $result $manifestPath } catch { $firstFailed = $true }
$intermediate = Get-Content $manifestPath -Raw | ConvertFrom-Json
if ($scenario -in @('partial','push-failure','promotion-failure')) {
    $result = Get-Content $manifestPath -Raw | ConvertFrom-Json
    $script:npmAccess = $null
    $script:events += 'Resume'
    Complete-Release $result $manifestPath
}
$final = Get-Content $manifestPath -Raw | ConvertFrom-Json
@{firstFailed=$firstFailed;intermediate=$intermediate.publication.status;final=$final.publication.status;events=@($script:events);packages=$final.packages} | ConvertTo-Json -Depth 20 -Compress | Write-Output
`);
    const r = spawnSync('powershell.exe', ['-NoProfile', '-File', script], {encoding: 'utf8', windowsHide: true, timeout: 30000});
    assert.equal(r.status, 0, r.stdout + r.stderr);
    return JSON.parse(r.stdout.trim().split(/\r?\n/).at(-1)!);
  } finally { rmSync(root, {recursive: true, force: true}); }
}

test('publication signs first, verifies both archives before latest promotion, then pushes', () => {
  const r = publication('success');
  assert.equal(r.firstFailed, false);
  assert.equal(r.final, 'COMPLETE');
  const events: string[] = r.events;
  assert.ok(events.indexOf('Sign release tag') < events.indexOf('Publish qbits@1.2.0'));
  assert.ok(events.indexOf('Publish create-qb@1.2.0') < events.indexOf('Set qbits latest'));
  assert.ok(events.indexOf('Set create-qb latest') < events.indexOf('Push release atomically (no force)'));
  assert.ok(r.packages.every((p: {publicationStatus: string}) => p.publicationStatus === 'LATEST_VERIFIED'));
});

for (const scenario of ['partial', 'push-failure', 'promotion-failure']) test(`publication resumes without republishing verified archives: ${scenario}`, () => {
  const r = publication(scenario);
  assert.equal(r.firstFailed, true);
  assert.equal(r.intermediate, 'INCOMPLETE');
  const resumed = r.events.slice(r.events.indexOf('Resume') + 1);
  assert.equal(resumed.includes('whoami'), scenario !== 'push-failure');
  assert.equal(r.final, 'COMPLETE');
  assert.equal(r.events.filter((event: string) => event === 'Publish qbits@1.2.0').length, 1);
  assert.equal(r.events.filter((event: string) => event === 'Publish create-qb@1.2.0').length, scenario === 'partial' ? 2 : 1);
});

test('tampered retained archive stops before signing or publishing', () => {
  const r = publication('tamper');
  assert.equal(r.firstFailed, true);
  assert.equal(r.final, 'INCOMPLETE');
  assert.deepEqual(r.events, []);
});

// Execute the actual preparation branches with fixture files. Only external npm
// calls are stubbed; no release mode, registry writes, tags, or commits are used.
function prepare(setup: string, failLab = false, reportedFailures = 0) {
  const root = mkdtempSync(join(tmpdir(), 'qbits-release-test-'));
  try {
    const script = join(root, 'test.ps1');
    writeFileSync(script, `
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
$SecurityLab = $null
$sourceClean = $true
$preflight = @{ npmAuthenticated=$true; npmPublishAccessChecked=$true; sshSigningConfigured=$true; tagAvailable=$true; registryVersionAvailable=$true }
$utf8NoBom = New-Object Text.UTF8Encoding($false)
$tempRoot = Join-Path $PSScriptRoot 'temp'
$ArtifactsDirectory = Join-Path $PSScriptRoot 'artifacts'
New-Item -ItemType Directory $tempRoot,$ArtifactsDirectory | Out-Null
$candidate = $PSScriptRoot
$sourceHead = 'fixture-revision'
$Version = '1.2.0'
$mainTar = Join-Path $ArtifactsDirectory 'qbits.tgz'
Set-Content $mainTar 'fixture archive'
$npm = 'fixture-npm'
$script:calls = @()
function Get-Sha256($Path) { (Get-FileHash -LiteralPath $Path).Hash }
function Invoke-Native($Name, $File, $Arguments, $WorkingDirectory) {
    $script:calls += $Name
    if ($Name -eq 'Install isolated security lab') {
        $runtime = Join-Path $WorkingDirectory 'node_modules/qbits/dist/lib/runtime'
        New-Item -ItemType Directory -Force $runtime | Out-Null
        Set-Content (Join-Path $runtime 'index.js') 'fixture runtime'
    }
    if ($Name -eq 'Run external Firefox security lab') {
        ${failLab ? "throw 'fixture lab failure'" : ''}
        $reports = Join-Path $WorkingDirectory 'reports'
        New-Item -ItemType Directory $reports | Out-Null
        Set-Content (Join-Path $reports 'latest.json') '{"summary":{"passed":1,"failed":${reportedFailures},"skipped":0},"browser":"firefox","framework":"qbits"}'
        Set-Content (Join-Path $reports 'latest.md') 'fixture report'
    }
}
${setup}
${optional}
${external}
$result = @{ securityLab=$securityLabResult; publishEligible=${eligibility}; calls=$script:calls }
$result | ConvertTo-Json -Depth 20 -Compress | Write-Output
`);
    const result = spawnSync('powershell.exe', ['-NoProfile', '-File', script], {encoding: 'utf8', windowsHide: true, timeout: 30000});
    return {status: result.status, output: result.stdout + result.stderr, manifest: result.status === 0 ? JSON.parse(result.stdout.trim().split(/\r?\n/).at(-1)!) : null};
  } finally { rmSync(root, {recursive: true, force: true}); }
}

const validLab = `
$SecurityLab = Join-Path $PSScriptRoot 'lab'
New-Item -ItemType Directory $SecurityLab | Out-Null
Set-Content (Join-Path $SecurityLab 'package.json') '{"scripts":{"test:security":"node test.mjs"},"dependencies":{}}'
`;

test('clean preparation without a lab records SKIPPED and retains eligibility', () => {
  const r = prepare('');
  assert.equal(r.status, 0, r.output);
  assert.equal(r.manifest.securityLab.status, 'SKIPPED');
  assert.match(r.manifest.securityLab.reason, /No external security lab supplied/);
  assert.equal(r.manifest.publishEligible, true);
  assert.deepEqual(r.manifest.calls, []);
  assert.equal(r.manifest.securityLab.summary, undefined);
});

for (const [name, setup] of [
  ['missing directory', "$SecurityLab = Join-Path $PSScriptRoot 'absent'"],
  ['directory without manifest', "$SecurityLab = Join-Path $PSScriptRoot 'empty'; New-Item -ItemType Directory $SecurityLab | Out-Null"],
  ['invalid dependency map', validLab + `Set-Content (Join-Path $SecurityLab 'package.json') '{"scripts":{"test:security":"node test.mjs"},"dependencies":"invalid"}'`],
  ['file path', "$SecurityLab = $mainTar"],
  ['malformed manifest', validLab + "Set-Content (Join-Path $SecurityLab 'package.json') '{broken'"],
  ['missing test command', validLab + `Set-Content (Join-Path $SecurityLab 'package.json') '{"dependencies":{}}'`],
  ['non-string test command', validLab + `Set-Content (Join-Path $SecurityLab 'package.json') '{"scripts":{"test:security":123},"dependencies":{}}'`],
  ['blank test command', validLab + `Set-Content (Join-Path $SecurityLab 'package.json') '{"scripts":{"test:security":"  "},"dependencies":{}}'`],
] as const) test(`invalid optional lab: ${name}`, () => {
  const r = prepare(setup);
  assert.equal(r.status, 0, r.output);
  assert.match(r.output, /WARNING: Security lab SKIPPED/);
  assert.equal(r.manifest.securityLab.status, 'SKIPPED');
  assert.equal(r.manifest.publishEligible, true);
  assert.deepEqual(r.manifest.calls, []);
});

test('supplied valid lab executes and records its actual results', () => {
  const r = prepare(validLab);
  assert.equal(r.status, 0, r.output);
  assert.equal(r.manifest.securityLab.status, 'PASSED');
  assert.equal(r.manifest.securityLab.summary.passed, 1);
  assert.deepEqual(r.manifest.calls, ['Install isolated security lab', 'Run external Firefox security lab']);
});

test('a valid lab execution failure stops preparation', () => {
  const r = prepare(validLab, true);
  assert.notEqual(r.status, 0);
  assert.match(r.output, /fixture lab failure/);
});

test('reported lab failures stop preparation even when the command succeeds', () => {
  const r = prepare(validLab, false, 1);
  assert.notEqual(r.status, 0);
  assert.match(r.output, /External security lab reported failed checks/);
});

test('missing lab cannot override failed required preflights', () => {
  const r = prepare('$preflight.npmAuthenticated = $false');
  assert.equal(r.status, 0, r.output);
  assert.equal(r.manifest.publishEligible, false);
});

test('mandatory framework gates remain and expensive tests are Prepare-only', () => {
  const gates = source.slice(source.indexOf("Invoke-Native 'Synchronize generated metadata'"), source.indexOf('    if ($runSecurityLab)'));
  for (const name of ['Build release candidate', 'Check generated metadata', 'Check documentation', 'Run serialized framework regression', 'Run packed direct-install Firefox gate']) assert.ok(gates.includes(name), name);
  assert.ok(gates.includes("Assert-PackageContents $mainPack 'qbits'"));
  assert.ok(gates.includes("Assert-PackageContents $createPack 'create-qb'"));
  assert.match(source, /\[string\]\$SecurityLab,/);
  assert.ok(!source.includes('qbits-security-lab'));
  assert.match(source, /securityLab = \$securityLabResult/);
  assert.match(gates, /if \(\$Mode -eq 'Prepare'\) \{\s*Invoke-Native 'Run serialized framework regression'/);
  assert.match(source, /if \(\$Mode -ne 'Release' -and -not \[string\]::IsNullOrWhiteSpace\(\$SecurityLab\)\)/);
});


test('release regression forwards serialization before test files', () => {
  const invocation=source.match(/'Run serialized framework regression' \$npm @\(([^)]+)\)/)![1];
  const args=Array.from(invocation.matchAll(/'([^']+)'/g),match=>match[1]);
  assert.deepEqual(args,['exec','--','tsx','--test','--test-concurrency=1','tests/*.test.ts']);
  // Node silently drops test flags placed after file arguments from execArgv.
  const root=mkdtempSync(join(tmpdir(),'qbits-release-argv-'));
  try {
    const fixture=join(root,'probe.mjs');
    writeFileSync(fixture,'console.log(JSON.stringify(process.execArgv));');
    const env={...process.env};delete env.NODE_TEST_CONTEXT;
    const result=spawnSync(process.execPath,[...args.slice(3,-1),fixture],{encoding:'utf8',windowsHide:true,env});
    assert.equal(result.status,0,result.stderr);
    assert.ok(result.stdout.includes('["--test-concurrency=1"]'),result.stdout);
  } finally {rmSync(root,{recursive:true,force:true});}
});
