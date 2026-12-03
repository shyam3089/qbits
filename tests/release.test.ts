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

test('mandatory preparation gates remain unconditional', () => {
  const gates = source.slice(source.indexOf("Invoke-Native 'Synchronize generated metadata'"), source.indexOf('    if ($runSecurityLab)'));
  for (const name of ['Build release candidate', 'Check generated metadata', 'Check documentation', 'Run serialized framework regression', 'Run packed direct-install Firefox gate']) assert.ok(gates.includes(name), name);
  assert.ok(gates.includes("Assert-PackageContents $mainPack 'qbits'"));
  assert.ok(gates.includes("Assert-PackageContents $createPack 'create-qb'"));
  assert.match(source, /\[string\]\$SecurityLab,/);
  assert.ok(!source.includes('qbits-security-lab'));
  assert.match(source, /securityLab = \$securityLabResult/);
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
