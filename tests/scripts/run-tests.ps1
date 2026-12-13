[CmdletBinding()]
param([string[]]$Only = @())

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
# Shared helpers; also repairs PSModulePath ordering for Windows PowerShell 5.1
# sessions launched from under PowerShell 7 (see the guard in common.ps1).
. (Join-Path $RepoRoot 'scripts\common.ps1')
$PowerShellExe = (Get-Process -Id $PID).Path
$script:Passed = 0
$script:Failed = 0
$script:TempRoots = @()

function New-TestRoot {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("pi-agent-build-tests-{0}" -f ([guid]::NewGuid().ToString('N')))
    New-Item -ItemType Directory -Path $path -Force | Out-Null
    $script:TempRoots += $path
    return $path
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -ne $Actual) {
        throw "$Message (expected=[$Expected], actual=[$Actual])"
    }
}

function Invoke-PowerShellFile {
    param([string]$Path, [string[]]$Arguments = @())
    $outputFile = Join-Path (New-TestRoot) 'output.txt'
    $argumentList = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Path) + $Arguments
    $priorPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $PowerShellExe @argumentList *> $outputFile
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $priorPreference
    }
    $output = if (Test-Path -LiteralPath $outputFile) {
        [System.IO.File]::ReadAllText($outputFile)
    } else { '' }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

function Invoke-NativeCapture {
    param([string]$Command, [string[]]$Arguments = @(), [hashtable]$Environment = @{})
    $outputFile = Join-Path (New-TestRoot) 'native-output.txt'
    $saved = @{}
    try {
        foreach ($name in $Environment.Keys) {
            $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            [Environment]::SetEnvironmentVariable($name, [string]$Environment[$name], 'Process')
        }
        $priorPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            & $Command @Arguments *> $outputFile
            $exitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $priorPreference
        }
    } finally {
        foreach ($name in $Environment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process')
        }
    }
    $output = if (Test-Path -LiteralPath $outputFile) { [IO.File]::ReadAllText($outputFile) } else { '' }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

function Get-FileHashes {
    param([string[]]$Paths)
    $result = @{}
    foreach ($path in $Paths) { $result[$path] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash }
    return $result
}

function Assert-HashesEqual {
    param([hashtable]$Expected, [hashtable]$Actual, [string]$Message)
    foreach ($path in $Expected.Keys) {
        Assert-Equal $Expected[$path] $Actual[$path] "$Message ($path)"
    }
}

function Copy-RepositoryFixture {
    $root = New-TestRoot
    foreach ($name in @('scripts', 'manifests', 'profiles', 'launchers', 'patches', 'docs', 'README.md', 'CHANGELOG.md')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $name) -Destination (Join-Path $root $name) -Recurse
    }
    return $root
}

function New-VersionExecutable {
    param([string]$Path, [string]$Version, [switch]$CbmHelp)
    $parent = Split-Path $Path -Parent
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
    $className = 'Program' + ([guid]::NewGuid().ToString('N'))
    $help = if ($CbmHelp) { 'if (joined.Contains("--help")) { Console.WriteLine("--format <tree|json>"); return 0; }' } else { '' }
    $source = @"
using System;
public static class $className {
  public static int Main(string[] args) {
    string joined = String.Join(" ", args);
    $help
    Console.WriteLine("$Version");
    return 0;
  }
}
"@
    Add-Type -TypeDefinition $source -Language CSharp -OutputAssembly $Path -OutputType ConsoleApplication
}

function New-FakeInstallToolchain {
    param([string]$Root)
    $manifest = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\pi-packages.lock.json') -Raw | ConvertFrom-Json
    $polzaPin = @($manifest.profiles.common | Where-Object { $_.package -eq 'pi-polza' })[0]
    $bin = Join-Path $Root 'bin'
    $prefix = Join-Path $Root 'npm-prefix'
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $prefix 'node_modules') -Force | Out-Null
    $realNode = (Get-Command node).Source

    $npmJs = @'
const fs = require("fs"), path = require("path");
const root = path.resolve(__dirname, "..");
const prefix = path.join(root, "npm-prefix");
const log = path.join(root, "install-log.jsonl");
const args = process.argv.slice(2);
fs.appendFileSync(log, JSON.stringify({tool:"npm", args, secret:process.env.SECRET_SENTINEL || "", profile:process.env.PI_CODING_AGENT_DIR || ""}) + "\n");
if (args.length === 1 && args[0] === "--version") { console.log("11.11.0"); process.exit(0); }
if (args[0] === "root" && args.includes("--global")) { console.log(path.join(prefix, "node_modules")); process.exit(0); }
if (args[0] === "prefix" && args.includes("--global")) { console.log(prefix); process.exit(0); }
if (args[0] === "install") {
  const specs = args.filter(a => !a.startsWith("-")).slice(1);
  for (const spec of specs) {
    const at = spec.lastIndexOf("@");
    if (at <= 0) continue;
    const name = spec.slice(0, at), version = spec.slice(at + 1);
    const pkg = path.join(prefix, "node_modules", ...name.split("/"));
    fs.mkdirSync(pkg, {recursive:true});
    fs.writeFileSync(path.join(pkg, "package.json"), JSON.stringify({name, version}));
    if (name === "@ast-grep/cli") fs.writeFileSync(path.join(pkg, "ast-grep.exe"), "fake executable");
    if (["@ast-grep/cli", "codebase-memory-mcp"].includes(name) && !args.includes("--ignore-scripts")) {
      fs.writeFileSync(path.join(root, `postinstall-${name.replace(/[^a-z0-9]/gi,"_")}.txt`), "ran");
    }
  }
  process.exit(0);
}
console.error("unsupported fake npm args", args); process.exit(9);
'@
    [IO.File]::WriteAllText((Join-Path $bin 'fake-npm.js'), $npmJs)

    $piJs = @'
const fs = require("fs"), path = require("path");
const root = path.resolve(__dirname, "..");
const args = process.argv.slice(2);
fs.appendFileSync(path.join(root, "install-log.jsonl"), JSON.stringify({tool:"pi", args, secret:process.env.SECRET_SENTINEL || "", profile:process.env.PI_CODING_AGENT_DIR || ""}) + "\n");
if (args[0] !== "install" || !args[1] || !process.env.PI_CODING_AGENT_DIR) process.exit(8);
const source = args[1], agent = process.env.PI_CODING_AGENT_DIR;
const settingsPath = path.join(agent, "settings.json");
const settings = fs.existsSync(settingsPath) ? JSON.parse(fs.readFileSync(settingsPath, "utf8")) : {};
settings.__fakePiTouched = (settings.__fakePiTouched || 0) + 1;
fs.mkdirSync(agent, {recursive:true});
fs.writeFileSync(settingsPath, JSON.stringify(settings));
const failMarker = path.join(root, "fail-pi-install-on.txt");
if (fs.existsSync(failMarker) && source.includes(fs.readFileSync(failMarker, "utf8").trim())) process.exit(7);
if (source.startsWith("npm:")) {
  const spec = source.slice(4), at = spec.lastIndexOf("@");
  const name = spec.slice(0, at), version = spec.slice(at + 1);
  const pkg = path.join(agent, "npm", "node_modules", ...name.split("/"));
  fs.mkdirSync(pkg, {recursive:true});
  fs.writeFileSync(path.join(pkg, "package.json"), JSON.stringify({name, version}));
} else {
  const pkg = path.join(agent, "git", "github.com", "VladimirMonin", "pi-polza");
  fs.mkdirSync(path.join(pkg, ".git"), {recursive:true});
  fs.writeFileSync(path.join(pkg, "package.json"), JSON.stringify({name:"pi-polza", version:__POLZA_VERSION__}));
}
'@
    $piJs = $piJs.Replace('__POLZA_VERSION__', ([string]$polzaPin.version | ConvertTo-Json -Compress))
    [IO.File]::WriteAllText((Join-Path $bin 'fake-pi.js'), $piJs)

    # This suite doubles npm/Pi lifecycle commands. Real Context7 loader and
    # installer configuration-stage coverage lives in context7-defaults.mjs.
    $nodeJs = @'
const fs = require("fs"), path = require("path"), {spawnSync} = require("child_process");
const args = process.argv.slice(2);
if (args.length === 1 && args[0] === "--version") { console.log("v" + __NODE_VERSION__); process.exit(0); }
if (args[0] && path.basename(args[0]) === "ensure-context7.mjs") {
  fs.appendFileSync(path.join(__dirname, "..", "install-log.jsonl"), JSON.stringify({tool:"context7-config-mock", args, secret:process.env.SECRET_SENTINEL || "", scope:"LIFECYCLE_COMMAND_DOUBLE_NOT_CONFIG_LOADER_COVERAGE"}) + "\n");
  process.exit(0);
}
const result = spawnSync(__REAL_NODE__, args, {stdio:"inherit", env:process.env});
if (result.error) throw result.error;
process.exit(result.status === null ? 1 : result.status);
'@
    $nodeVersion = [string](Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\runtime.lock.json') -Raw | ConvertFrom-Json).runtime.node
    $nodeJs = $nodeJs.Replace('__NODE_VERSION__', ($nodeVersion | ConvertTo-Json -Compress)).Replace('__REAL_NODE__', ($realNode | ConvertTo-Json -Compress))
    [IO.File]::WriteAllText((Join-Path $bin 'fake-node.js'), $nodeJs)
    $nodeQuoted = $realNode.Replace('%', '%%')
    [IO.File]::WriteAllText((Join-Path $bin 'node.cmd'), "@`"$nodeQuoted`" `"%~dp0fake-node.js`" %*`r`n")
    [IO.File]::WriteAllText((Join-Path $bin 'npm.cmd'), "@`"$nodeQuoted`" `"%~dp0fake-npm.js`" %*`r`n")
    [IO.File]::WriteAllText((Join-Path $bin 'pi.cmd'), "@`"$nodeQuoted`" `"%~dp0fake-pi.js`" %*`r`n")
    $gitJs = @'
const fs = require("fs"), path = require("path");
const root = path.resolve(__dirname, "..");
const args = process.argv.slice(2);
const pin = __POLZA_PIN__;
const commit = fs.existsSync(path.join(root, "fake-git-head.txt"))
  ? fs.readFileSync(path.join(root, "fake-git-head.txt"), "utf8").trim()
  : pin.commit;
if (args.length === 1 && args[0] === "--version") { console.log("git version 2.54.0.windows.1"); process.exit(0); }
if (args[0] === "-C" && args[2] === "rev-parse") {
  const ref = args[3];
  if (ref === "HEAD") console.log(commit);
  else if (ref === "refs/tags/" + pin.releaseTag) console.log(pin.tagObject);
  else if (ref === pin.tagObject + "^{commit}" || ref === pin.tagObject + "{commit}") console.log(pin.commit);
  else process.exit(7);
  process.exit(0);
}
process.exit(8);
'@
    $gitJs = $gitJs.Replace('__POLZA_PIN__', ($polzaPin | ConvertTo-Json -Depth 10 -Compress))
    [IO.File]::WriteAllText((Join-Path $bin 'fake-git.js'), $gitJs)
    [IO.File]::WriteAllText((Join-Path $bin 'git.cmd'), "@`"$nodeQuoted`" `"%~dp0fake-git.js`" %*`r`n")
    [IO.File]::WriteAllText((Join-Path $bin 'uv.cmd'), "@if `"%1`"==`"--version`" (@echo uv 0.9.27& @exit /b 0)`r`n@>>`"%~dp0..\install-log.jsonl`" echo {`"tool`":`"uv`",`"secret`":`"%SECRET_SENTINEL%`"}`r`n@exit /b 0`r`n")
    return [pscustomobject]@{ Bin = $bin; Prefix = $prefix; Log = (Join-Path $Root 'install-log.jsonl') }
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    if ($Only.Count -gt 0 -and $Only -notcontains $Name) { return }
    try {
        & $Body
        $script:Passed++
        Write-Host "PASS $Name"
    } catch {
        $script:Failed++
        Write-Host "FAIL $Name :: $($_.Exception.Message)" -ForegroundColor Red
    }
}

try {
    Test-Case 'all requested scripts and schemas exist' {
        $required = @(
            'scripts/install.ps1',
            'scripts/apply-patches.ps1',
            'scripts/verify.ps1',
            'scripts/safety-check.ps1',
            'scripts/install-launchers.ps1',
            'manifests/schemas/runtime-lock.schema.json',
            'manifests/schemas/pi-packages-lock.schema.json',
            'manifests/schemas/external-tools-lock.schema.json'
        )
        foreach ($relative in $required) {
            Assert-True (Test-Path -LiteralPath (Join-Path $RepoRoot $relative)) "missing $relative"
        }
    }

    Test-Case 'PowerShell parser accepts every script' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'scripts') -Filter '*.ps1' -File) +
            @(Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.ps1' -File)
        foreach ($file in $files) {
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
            Assert-Equal 0 @($errors).Count "syntax errors in $($file.Name)"
        }
    }

    Test-Case 'version parser preserves vendor-qualified exact versions' {
        . (Join-Path $RepoRoot 'scripts\common.ps1')
        Assert-Equal '2.54.0.windows.1' (Get-VersionFromText 'git version 2.54.0.windows.1') 'Git version was truncated'
        Assert-Equal '25.8.1' (Get-VersionFromText 'v25.8.1') 'Node version parse failed'
    }

    Test-Case 'credential env overrides tolerate providers without apiKey' {
        $root = New-TestRoot
        $modelsPath = Join-Path $root 'models.json'
        [IO.File]::WriteAllText($modelsPath, @'
{
  "providers": {
    "overrides-only": { "modelOverrides": { "contextWindow": 8192 } },
    "null-provider": null,
    "env-ref": { "apiKey": "$TEST_POLZA_FAKE_VAR" },
    "command-key": { "apiKey": "!python dummy.py" }
  }
}
'@)
        $keyName = 'TEST_POLZA_FAKE_VAR'
        $saved = [Environment]::GetEnvironmentVariable($keyName, 'Process')
        try {
            [Environment]::SetEnvironmentVariable($keyName, 'process-scope-sentinel', 'Process')
            $result = Get-CredentialEnvOverrides -ModelsPath $modelsPath
            Assert-Equal 'process-scope-sentinel' ([string]$result[$keyName]) 'env-referenced apiKey was not resolved from Process scope'
            Assert-Equal 1 $result.Count 'missing, null or command apiKey leaked into overrides'
        } finally {
            [Environment]::SetEnvironmentVariable($keyName, $saved, 'Process')
        }
        [IO.File]::WriteAllText((Join-Path $root 'no-providers.json'), '{"default":"some-model"}')
        $noProviders = Get-CredentialEnvOverrides -ModelsPath (Join-Path $root 'no-providers.json')
        Assert-Equal 0 $noProviders.Count 'models.json without providers must yield no overrides'
    }

    Test-Case 'lock manifests reference existing schemas' {
        foreach ($name in @('runtime', 'pi-packages', 'external-tools')) {
            $manifestPath = Join-Path $RepoRoot "manifests\$name.lock.json"
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            Assert-Equal 1 $manifest.schemaVersion "$name schemaVersion"
            $schemaPath = Join-Path (Split-Path $manifestPath -Parent) ([string]$manifest.'$schema')
            Assert-True (Test-Path -LiteralPath $schemaPath) "$name schema target is missing"
            $schema = Get-Content -LiteralPath $schemaPath -Raw | ConvertFrom-Json
            Assert-Equal 'https://json-schema.org/draft/2020-12/schema' $schema.'$schema' "$name schema dialect"
            Assert-Equal $false $schema.additionalProperties "$name root must be closed"
        }
        $packageManifest = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\pi-packages.lock.json') -Raw | ConvertFrom-Json
        $polza = @($packageManifest.profiles.common | Where-Object { $_.package -eq 'pi-polza' })[0]
        Assert-True ([string]$polza.version -match '^\d+\.\d+\.\d+$') 'pi-polza package version format'
        Assert-True ([string]$polza.commit -cmatch '^[a-f0-9]{40}$') 'pi-polza commit pin format'
        Assert-True ([string]$polza.tagObject -cmatch '^[a-f0-9]{40}$') 'pi-polza annotated tag object format'
        Assert-Equal ('v' + [string]$polza.version) ([string]$polza.releaseTag) 'pi-polza release tag metadata'
        Assert-True ([string]$polza.source -match ('@' + [regex]::Escape([string]$polza.commit) + '$')) 'pi-polza source is not pinned to the exact commit'
    }

    Test-Case 'install defaults to plan and does not create Pi root' {
        $root = New-TestRoot
        $piRoot = Join-Path $root 'pi-home'
        $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') @(
            '-Profile', 'Code', '-PiRoot', $piRoot
        )
        Assert-Equal 0 $result.ExitCode 'install plan exit code'
        Assert-True (-not (Test-Path -LiteralPath $piRoot)) 'plan created the Pi root'
        Assert-True ($result.Output -match 'PLAN') 'plan marker missing'
        $runtime = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\runtime.lock.json') -Raw | ConvertFrom-Json
        Assert-True ($result.Output.Contains("$($runtime.runtime.pi.package)@$($runtime.runtime.pi.version)")) 'Pi exact version missing from plan'
        Assert-True ($result.Output -match 'pi-cbm@2\.0\.0') 'Code package exact version missing from plan'
    }

    Test-Case 'PowerShell entrypoints resolve repository root after parameter binding' {
        $root = New-TestRoot
        $piRoot = Join-Path $root 'pi-home'
        $verify = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @('-RepositoryOnly', '-PiRoot', $piRoot)
        Assert-Equal 0 $verify.ExitCode 'repository verification without -RepoRoot'
        $launchers = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install-launchers.ps1') @('-Profile', 'Task', '-TargetDir', (Join-Path $root 'bin'), '-PiRoot', $piRoot)
        Assert-Equal 0 $launchers.ExitCode 'launcher plan without -RepoRoot'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'bin'))) 'launcher plan wrote files'
    }

    Test-Case 'manifest and installed settings enforce goal-x before intercom' {
        $fixture = Copy-RepositoryFixture
        $manifestPath = Join-Path $fixture 'manifests\pi-packages.lock.json'
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $common = @($manifest.profiles.common)
        $subagents = [array]::FindIndex($common, [Predicate[object]]{ param($e) $e.package -eq 'pi-subagents' })
        $goal = [array]::FindIndex($common, [Predicate[object]]{ param($e) $e.package -eq 'pi-goal-x' })
        $intercom = [array]::FindIndex($common, [Predicate[object]]{ param($e) $e.package -eq 'pi-intercom' })
        Assert-True ($subagents -ge 0 -and $goal -gt $subagents -and $intercom -gt $goal) 'Subagents -> Goal X -> Intercom order changed'
        foreach ($pin in @('npm:pi-subagents@0.90.0', 'npm:pi-goal-x@0.35.6', 'npm:pi-intercom@0.19.0', 'npm:pi-mcp-adapter@7.0.1')) {
            Assert-Equal 1 @($common | Where-Object { $_.source -eq $pin }).Count "exact candidate pin missing: $pin"
        }
        foreach ($name in @('code', 'task')) {
            $template = Get-Content -LiteralPath (Join-Path $RepoRoot "profiles\$name\settings.template.json") -Raw | ConvertFrom-Json
            $sources = @($template.packages | ForEach-Object { if ($_ -is [string]) { $_ } else { $_.source } })
            foreach ($entry in $common) { Assert-True ($sources -contains $entry.source) "$name lost manifest pin $($entry.source)" }
            Assert-True ([array]::IndexOf($sources, $common[$subagents].source) -lt [array]::IndexOf($sources, $common[$goal].source)) "$name subagents/goal order"
            Assert-True ([array]::IndexOf($sources, $common[$goal].source) -lt [array]::IndexOf($sources, $common[$intercom].source)) "$name goal/intercom order"
            Assert-True (@($template.extensions) -contains '-builtin:mcp') "$name enabled a second MCP owner"
            Assert-True (@($template.extensions) -notcontains '+builtin:mcp') "$name overrides the MCP owner exclusion"
        }
        $mcp = Get-Content -LiteralPath (Join-Path $RepoRoot 'config\mcp.example.json') -Raw | ConvertFrom-Json
        $mcpSettings = $mcp.PSObject.Properties['settings']
        foreach ($dead in @('scriptMode', 'scriptSkill', 'jev')) {
            Assert-True ($null -eq $mcpSettings -or $null -eq $mcpSettings.Value.PSObject.Properties[$dead]) "dead mcpScript-era key must not ship in mcp.example.json: $dead (scripting moved to Pi's builtin codemode)"
        }
        $temp = $common[$goal]; $common[$goal] = $common[$intercom]; $common[$intercom] = $temp
        $manifest.profiles.common = $common
        [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 100))
        $reversed = Invoke-PowerShellFile (Join-Path $fixture 'scripts\verify.ps1') @('-RepositoryOnly', '-RepoRoot', $fixture)
        Assert-True ($reversed.Output -match 'manifest must load pi-goal-x before pi-intercom') 'reversed manifest was not rejected'

        $piRoot = Join-Path (New-TestRoot) 'pi-home'
        $profile = Join-Path $piRoot 'agent'
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        $settingsPath = Join-Path $profile 'settings.json'
        [IO.File]::WriteAllText($settingsPath, '{"packages":["npm:pi-intercom@0.19.0","npm:pi-goal-x@0.35.6"]}')
        $bad = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @('-Profile', 'Code', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot, '-SkipPatchChecks', '-SkipExternalChecks')
        Assert-True ($bad.Output -match 'installed settings must load pinned pi-goal-x before pi-intercom') 'reversed installed order was not rejected'
        [IO.File]::WriteAllText($settingsPath, '{"packages":["npm:pi-goal-x@0.35.6","npm:pi-intercom@0.19.0"]}')
        $good = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @('-Profile', 'Code', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot, '-SkipPatchChecks', '-SkipExternalChecks')
        Assert-True ($good.Output -match 'PASS Code installed goal-x/intercom order') 'correct installed order was not accepted'
    }

    Test-Case 'adapter 7.x codemode contract replaces the removed mcpScript tool' {
        # Facts from the installed 7.0.1 package: 6.0.0 removed the mcpScript tool; settings.scriptMode/
        # scriptSkill still load but do nothing and raise a removal notice; settings.jev was replaced by
        # settings.semanticSearch. Shipped configs must not carry those dead keys, and the exact guard pins 7.0.1.
        $guard = [IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts\ensure-context7.mjs'))
        Assert-True ($guard.Contains("version!=='7.0.1'")) 'ensure-context7 exact guard must pin pi-mcp-adapter 7.0.1'
        foreach ($config in @('config\mcp-adapter.default.json', 'config\mcp.example.json')) {
            $raw = [IO.File]::ReadAllText((Join-Path $RepoRoot $config))
            foreach ($dead in @('"scriptMode"', '"scriptSkill"', '"jev"')) {
                Assert-True (-not $raw.Contains($dead)) "$config must not carry the dead mcpScript-era key $dead"
            }
        }
        foreach ($template in @('profiles\code\settings.template.json', 'profiles\task\settings.template.json')) {
            $raw = [IO.File]::ReadAllText((Join-Path $RepoRoot $template))
            Assert-True ($raw.Contains('npm:pi-mcp-adapter@7.0.1')) "$template must pin npm:pi-mcp-adapter@7.0.1"
        }
    }

    Test-Case 'install preserves profile configs unless replacement is explicit' {
        $root = New-TestRoot
        $piRoot = Join-Path $root 'pi-home'
        $common = @('-Profile', 'Code', '-Apply', '-SkipPackageInstall', '-SkipPatches', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot)
        $first = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') $common
        Assert-Equal 0 $first.ExitCode 'first config-only apply failed'
        $codeSettings = Join-Path $piRoot 'agent\settings.json'
        $models = Join-Path $piRoot 'agent\models.json'
        $ollama = Join-Path $piRoot 'agent\ollama-cloud.json'
        Assert-True (Test-Path -LiteralPath $codeSettings) 'Code settings were not installed'
        Assert-True (Test-Path -LiteralPath $models) 'Polza memory model template was not installed'
        Assert-True (Test-Path -LiteralPath $ollama) 'Ollama Cloud config was not installed'
        Assert-True (Test-Path -LiteralPath (Join-Path $piRoot 'agent\skills\memory-ops\SKILL.md')) 'memory-ops skill was not installed'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $piRoot 'task\settings.json'))) 'Task profile was unexpectedly written'

        [System.IO.File]::WriteAllText($codeSettings, '{"local":"settings"}')
        [System.IO.File]::WriteAllText($models, '{"local":"models"}')
        [System.IO.File]::WriteAllText($ollama, '{"local":"ollama"}')
        $second = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') $common
        Assert-Equal 0 $second.ExitCode 'second config-only apply failed'
        Assert-Equal '{"local":"settings"}' ([IO.File]::ReadAllText($codeSettings)) 'settings were silently overwritten'
        $mergedModels = Get-Content -LiteralPath $models -Raw | ConvertFrom-Json
        Assert-Equal 'models' ([string]$mergedModels.local) 'existing models field was not preserved'
        Assert-True ($null -ne $mergedModels.providers.'polza-memory') 'polza-memory was not merged into existing models'
        Assert-Equal '{"local":"ollama"}' ([IO.File]::ReadAllText($ollama)) 'ollama config was silently overwritten'
        Assert-True ($second.Output -match 'preserved|merged') 'preservation/merge was not reported'

        $replace = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') ($common + @('-ReplaceProfileConfigs'))
        Assert-Equal 0 $replace.ExitCode 'explicit config replacement failed'
        Assert-True (([IO.File]::ReadAllText($codeSettings)) -notmatch '"local"') 'explicit replacement did not replace settings'
        $backups = @(Get-ChildItem -LiteralPath (Join-Path $piRoot 'agent\.pi-agent-build-backups\install') -Recurse -Filter 'settings.json' -File)
        Assert-True ($backups.Count -ge 1) 'explicit replacement did not back up settings'
        Assert-True (([System.IO.File]::ReadAllText($backups[-1].FullName)) -match '"local"') 'backup did not preserve prior settings'
    }

    Test-Case 'settings-only sync pins all plugins without reinstalling or losing private aliases' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        $piRoot = Join-Path $root 'pi-root'
        $installer = Join-Path $RepoRoot 'scripts\install.ps1'
        $oldPath = $env:PATH
        $keyName = 'POLZA' + '_API_KEY'
        $oldPolzaKey = [Environment]::GetEnvironmentVariable($keyName, 'Process')
        $oldPolzaKeyUser = [Environment]::GetEnvironmentVariable($keyName, 'User')
        $oldPolzaKeyMachine = [Environment]::GetEnvironmentVariable($keyName, 'Machine')
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $first = Invoke-PowerShellFile $installer @('-Profile', 'Task', '-Apply', '-SkipPatches', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot)
            Assert-Equal 0 $first.ExitCode 'fixture install failed'
            $settings = Join-Path $piRoot 'task\settings.json'
            $json = Get-Content -LiteralPath $settings -Raw | ConvertFrom-Json
            $json.packages[0] = 'npm:pi-ollama-cloud'
            $json.packages = @($json.packages) + @('npm:private-extra')
            $json.extensions = @('./private-extension.ts')
            $json.memory | Add-Member -MemberType NoteProperty -Name factProjectAliases -Value @(@{ path = 'C:/private'; scope = 'example' })
            $json | Add-Member -MemberType NoteProperty -Name localPreference -Value 'keep'
            [IO.File]::WriteAllText($settings, (($json | ConvertTo-Json -Depth 100) + "`n"))
            $dist = Join-Path $piRoot 'task\npm\node_modules\@samfp\pi-memory\dist\index.js'
            New-Item -ItemType Directory -Path (Split-Path $dist -Parent) -Force | Out-Null
            [IO.File]::WriteAllText($dist, 'private-bundle-must-not-be-read-or-replaced')
            $callsBefore = @([IO.File]::ReadAllLines($tools.Log)).Count
            # P44 resolves the route credential from Process/User/Machine scope;
            # clear every scope so the readiness state is reached on any machine.
            [Environment]::SetEnvironmentVariable($keyName, $null, 'Process')
            [Environment]::SetEnvironmentVariable($keyName, $null, 'User')
            [Environment]::SetEnvironmentVariable($keyName, $null, 'Machine')
            # Readiness, not a refusal (INSTALL_FOR_AGENTS section 6, P44): the
            # memory-route check reports exit 3 "NOT TESTED" and settings sync
            # continues with the readiness marker instead of failing.
            $probe = Invoke-NativeCapture 'node' @((Join-Path $RepoRoot 'scripts\check-memory-model.mjs'), (Join-Path $piRoot 'task'), (Join-Path $RepoRoot 'profiles\task\settings.template.json'))
            Assert-Equal 3 $probe.ExitCode 'unconfigured credential must be readiness exit 3, not a failure'
            Assert-True ($probe.Output -match 'NOT TESTED') 'memory route check lost its readiness note'
            $readiness = Invoke-PowerShellFile $installer @('-Profile', 'Task', '-Apply', '-SyncSettingsOnly', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot)
            Assert-Equal 0 $readiness.ExitCode "settings sync refused pending credential readiness: $($readiness.Output)"
            Assert-True ($readiness.Output -match 'credential NOT TESTED') 'settings sync lost the readiness marker'
            $manifest = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\pi-packages.lock.json') -Raw | ConvertFrom-Json
            Assert-Equal ([string]$manifest.profiles.common[0].source) ([string](Get-Content -LiteralPath $settings -Raw | ConvertFrom-Json).packages[0]) 'readiness run stopped the settings sync (P44 continues)'
            [Environment]::SetEnvironmentVariable($keyName, 'synthetic-test-only', 'Process')
            $sync = Invoke-PowerShellFile $installer @('-Profile', 'Task', '-Apply', '-SyncSettingsOnly', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot)
            Assert-Equal 0 $sync.ExitCode "settings-only sync failed: $($sync.Output)"
            Assert-Equal $callsBefore @([IO.File]::ReadAllLines($tools.Log)).Count 'settings sync ran a package lifecycle'
            Assert-Equal 'private-bundle-must-not-be-read-or-replaced' ([IO.File]::ReadAllText($dist)) 'settings sync changed private memory bundle'
            $merged = Get-Content -LiteralPath $settings -Raw | ConvertFrom-Json
            Assert-Equal ([string]$manifest.profiles.common[0].source) ([string]$merged.packages[0]) 'unversioned package not pinned'
            Assert-Equal 'npm:private-extra' ([string]$merged.packages[-1]) 'private package was lost'
            Assert-Equal 'example' ([string]$merged.memory.factProjectAliases[0].scope) 'private aliases were lost'
            Assert-Equal 'keep' ([string]$merged.localPreference) 'private settings were lost'
            Assert-True (@($merged.extensions) -contains './private-extension.ts') 'private extension was lost'
            Assert-True (@($merged.extensions) -contains '-builtin:mcp') 'retained adapter did not disable built-in MCP'
        } finally { $env:PATH = $oldPath; [Environment]::SetEnvironmentVariable($keyName, $oldPolzaKey, 'Process'); [Environment]::SetEnvironmentVariable($keyName, $oldPolzaKeyUser, 'User'); [Environment]::SetEnvironmentVariable($keyName, $oldPolzaKeyMachine, 'Machine') }
    }

    Test-Case 'installer preflight refuses unknown memory bundle before any install writes' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        $piRoot = Join-Path $root 'pi-root'
        $profile = Join-Path $piRoot 'agent'
        $dist = Join-Path $profile 'npm\node_modules\@samfp\pi-memory\dist\index.js'
        New-Item -ItemType Directory -Path (Split-Path $dist -Parent) -Force | Out-Null
        [IO.File]::WriteAllText($dist, 'unrecognized private bundle')
        $settings = Join-Path $profile 'settings.json'
        [IO.File]::WriteAllText($settings, '{"owner":"untouched"}')
        $oldPath = $env:PATH
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') @('-Profile', 'Code', '-Apply', '-SkipPatches', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot)
            Assert-True ($result.ExitCode -ne 0 -and $result.Output -match 'Memory preflight refused') 'unknown bundle did not fail closed'
            Assert-Equal '{"owner":"untouched"}' ([IO.File]::ReadAllText($settings)) 'preflight changed settings'
            Assert-Equal 'unrecognized private bundle' ([IO.File]::ReadAllText($dist)) 'preflight changed bundle'
            Assert-True (-not (Test-Path -LiteralPath $tools.Log)) 'preflight launched a package lifecycle'
        } finally { $env:PATH = $oldPath }
    }

    Test-Case 'installer refuses a conflicting static Polza provider before package writes' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        $piRoot = Join-Path $root 'pi-root'
        $profile = Join-Path $piRoot 'agent'
        New-Item -ItemType Directory -Path $profile -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $profile 'settings.json'), '{"owner":"untouched"}')
        [IO.File]::WriteAllText((Join-Path $profile 'models.json'), '{"providers":{"polza":{"apiKey":"!private-command"}}}')
        $oldPath = $env:PATH
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') @('-Profile', 'Code', '-Apply', '-SkipPatches', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot)
            Assert-True ($result.ExitCode -ne 0 -and $result.Output -match 'static polza conflicts') 'conflicting static provider did not fail closed'
            Assert-Equal '{"owner":"untouched"}' ([IO.File]::ReadAllText((Join-Path $profile 'settings.json'))) 'conflict preflight changed settings'
            Assert-True (-not (Test-Path -LiteralPath $tools.Log)) 'conflict preflight launched a package lifecycle'
        } finally { $env:PATH = $oldPath }
    }

    Test-Case 'installer uses sanitized official Pi lifecycle with npm and Git layouts' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        $piRoot = Join-Path $root 'pi-root'
        $existingSettings = Join-Path $piRoot 'agent\settings.json'
        $existingModels = Join-Path $piRoot 'agent\models.json'
        New-Item -ItemType Directory -Path (Split-Path $existingSettings -Parent) -Force | Out-Null
        [IO.File]::WriteAllText($existingSettings, '{"keep":"byte-exact"}')
        [IO.File]::WriteAllText($existingModels, '{"providers":{"local-test":{"name":"keep-me"}}}')
        $oldPath = $env:PATH
        $oldSecret = $env:SECRET_SENTINEL
        $oldNpmPrefix = $env:PI_AGENT_BUILD_NPM_PREFIX
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $env:SECRET_SENTINEL = 'must-not-reach-child-processes'
            $env:PI_AGENT_BUILD_NPM_PREFIX = $null
            $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') @(
                '-Profile', 'Code', '-Apply', '-SkipPatches', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot
            )
        } finally {
            $env:PATH = $oldPath
            $env:SECRET_SENTINEL = $oldSecret
            $env:PI_AGENT_BUILD_NPM_PREFIX = $oldNpmPrefix
        }
        Assert-Equal 0 $result.ExitCode "fake lifecycle install failed: $($result.Output)"
        $installedSettings = Get-Content -LiteralPath $existingSettings -Raw | ConvertFrom-Json
        Assert-Equal 'byte-exact' ([string]$installedSettings.keep) 'custom settings field was not preserved'
        Assert-Equal 15 @($installedSettings.packages).Count 'build package list was not merged into preserved settings'
        Assert-Equal 'polza-memory/deepseek/deepseek-v4.1-flash' ([string]$installedSettings.memory.consolidationModel) 'memory model was not merged'
        $background = @($installedSettings.packages | Where-Object { $_ -isnot [string] -and $_.source -match 'pi-background-tasks' })
        Assert-Equal 1 $background.Count 'background-tasks filter missing after merge'
        Assert-Equal 0 @($background[0].extensions).Count 'background-tasks was not kept disabled'
        $trace = @($installedSettings.packages | Where-Object { $_ -isnot [string] -and $_.source -eq 'npm:pi-trace-extension@0.1.16' })
        Assert-Equal 1 $trace.Count 'Trace exact pinned package/filter missing after merge'
        Assert-True ($trace[0].PSObject.Properties.Name -contains 'extensions') 'Trace default-off filter missing'
        Assert-Equal 0 @($trace[0].extensions).Count 'Trace was enabled by installer merge'
        $installedModels = Get-Content -LiteralPath $existingModels -Raw | ConvertFrom-Json
        Assert-Equal 'keep-me' ([string]$installedModels.providers.'local-test'.name) 'existing model provider was not preserved'
        Assert-True ($null -ne $installedModels.providers.'polza-memory') 'polza-memory provider was not merged'
        $records = @([IO.File]::ReadAllLines($tools.Log) | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-Equal 1 @($records | Where-Object { $_.tool -eq 'context7-config-mock' }).Count 'installer did not dispatch one Context7 configuration stage'
        $context7Call = @($records | Where-Object { $_.tool -eq 'context7-config-mock' })[0]
        Assert-Equal '' ([string]$context7Call.secret) 'secret leaked into Context7 configuration node child'
        $piCalls = @($records | Where-Object { $_.tool -eq 'pi' })
        Assert-Equal 15 $piCalls.Count 'not every profile package was installed through pi install'
        foreach ($call in $piCalls) {
            Assert-Equal 'install' ([string]$call.args[0]) 'Pi lifecycle command was not install'
            Assert-Equal '' ([string]$call.secret) 'secret leaked into Pi install child'
            Assert-Equal (Join-Path $piRoot 'agent') ([string]$call.profile) 'PI_CODING_AGENT_DIR was not process-local to Code profile'
        }
        foreach ($record in @($records | Where-Object { $_.tool -in @('npm', 'uv') })) {
            Assert-Equal '' ([string]$record.secret) "secret leaked into $($record.tool) child"
        }
        $profileNpmInstalls = @($records | Where-Object {
            $_.tool -eq 'npm' -and $_.args[0] -eq 'install' -and $_.args -contains '--prefix'
        })
        Assert-Equal 0 $profileNpmInstalls.Count 'installer bypassed pi install with npm --prefix'
        Assert-True (Test-Path -LiteralPath (Join-Path $piRoot 'agent\npm\node_modules\pi-cbm\package.json')) 'npm Pi package layout missing'
        Assert-True (Test-Path -LiteralPath (Join-Path $piRoot 'agent\git\github.com\VladimirMonin\pi-polza\package.json')) 'Git Pi package layout missing'
        Assert-True (Test-Path -LiteralPath (Join-Path $root 'postinstall-_ast_grep_cli.txt')) '@ast-grep/cli postinstall lifecycle was disabled'
        Assert-True (Test-Path -LiteralPath (Join-Path $root 'postinstall-codebase_memory_mcp.txt')) 'codebase-memory-mcp postinstall lifecycle was disabled'
    }

    Test-Case 'installer rejects a Git checkout whose HEAD differs from the pinned commit' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        [IO.File]::WriteAllText((Join-Path $root 'fake-git-head.txt'), '0000000000000000000000000000000000000000')
        $oldPath = $env:PATH
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') @(
                '-Profile', 'Task', '-Apply', '-SkipPatches', '-PiRoot', (Join-Path $root 'pi-root'), '-RepoRoot', $RepoRoot
            )
        } finally { $env:PATH = $oldPath }
        Assert-True ($result.ExitCode -ne 0) 'tampered Git checkout unexpectedly passed install postcondition'
        Assert-True ($result.Output -match 'HEAD does not match pinned\s+commit') 'Git checkout rejection was not reported'
    }

    Test-Case 'installer creates pre-install settings backup before a failing pi lifecycle' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        [IO.File]::WriteAllText((Join-Path $root 'fail-pi-install-on.txt'), 'pi-trace-extension')
        $piRoot = Join-Path $root 'pi-root'
        $settings = Join-Path $piRoot 'agent\settings.json'
        New-Item -ItemType Directory -Path (Split-Path $settings -Parent) -Force | Out-Null
        $original = '{"ownerField":"must-survive"}'
        [IO.File]::WriteAllText($settings, $original)
        $oldPath = $env:PATH
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\install.ps1') @(
                '-Profile', 'Code', '-Apply', '-SkipPatches', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot
            )
        } finally { $env:PATH = $oldPath }
        Assert-True ($result.ExitCode -ne 0) 'simulated failing pi install unexpectedly passed'
        $backups = @(Get-ChildItem -LiteralPath (Join-Path $piRoot 'agent\.pi-agent-build-backups\install') -Recurse -Filter 'settings.pre-install.json' -File)
        Assert-True ($backups.Count -ge 1) 'settings backup was not created before package lifecycle'
        Assert-Equal $original ([IO.File]::ReadAllText($backups[-1].FullName)) 'pre-install backup does not contain original settings'
    }

    Test-Case 'launcher installer renders custom roots and preserves executable mode' {
        $root = New-TestRoot
        $target = Join-Path $root 'bin'
        $customPi = Join-Path $root 'custom-pi'
        $customNpm = Join-Path $root 'custom-npm'
        $script = Join-Path $RepoRoot 'scripts\install-launchers.ps1'
        $launcherArgs = @('-Profile', 'Task', '-TargetDir', $target, '-RepoRoot', $RepoRoot, '-PiRoot', $customPi, '-NpmPrefix', $customNpm)
        $plan = Invoke-PowerShellFile $script $launcherArgs
        Assert-Equal 0 $plan.ExitCode 'launcher plan failed'
        Assert-True (-not (Test-Path -LiteralPath $target)) 'launcher plan wrote files'
        $apply = Invoke-PowerShellFile $script ($launcherArgs + @('-Apply'))
        Assert-Equal 0 $apply.ExitCode 'launcher apply failed'
        $cmdLauncher = Join-Path $target 'pi-task.cmd'
        $posixLauncher = Join-Path $target 'pi-task'
        Assert-True (Test-Path -LiteralPath $cmdLauncher) 'Windows Task launcher missing'
        Assert-True (Test-Path -LiteralPath $posixLauncher) 'POSIX Task launcher missing'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $target 'pi-code.cmd'))) 'Code launcher unexpectedly installed'
        $cmdText = [IO.File]::ReadAllText($cmdLauncher)
        $posixText = [IO.File]::ReadAllText($posixLauncher)
        Assert-True ($cmdText -match [regex]::Escape($customPi)) 'custom Pi root was not rendered into cmd launcher'
        Assert-True ($cmdText -match [regex]::Escape($customNpm)) 'custom npm prefix was not rendered into cmd launcher'
        Assert-True ($posixText -match [regex]::Escape($customPi.Replace('\', '/'))) 'custom Pi root was not rendered into POSIX launcher'
        Assert-True ($posixText -match 'PI_AGENT_BUILD_NPM_PREFIX') 'custom npm environment is not exported by POSIX launcher'
        foreach ($source in @('launchers/pi-code', 'launchers/pi-task')) {
            $modeLine = (& git -C $RepoRoot ls-files --stage -- $source | Out-String).Trim()
            Assert-True ($modeLine -match '^100755 ') "$source is not executable in Git"
        }

        [System.IO.File]::WriteAllText($cmdLauncher, 'local launcher')
        $second = Invoke-PowerShellFile $script ($launcherArgs + @('-Apply'))
        Assert-Equal 0 $second.ExitCode 'launcher replacement apply failed'
        $launcherBackups = @(Get-ChildItem -LiteralPath (Join-Path $target '.pi-agent-build-backups\launchers') -Recurse -Filter 'pi-task.cmd' -File)
        Assert-True ($launcherBackups.Count -ge 1) 'existing launcher was not backed up'
        Assert-True (([System.IO.File]::ReadAllText($launcherBackups[-1].FullName)) -match 'local launcher') 'launcher backup lost prior content'
    }

    Test-Case 'safety scanner separates tracked and tree scans and redacts values' {
        $root = New-TestRoot
        & git -C $root init --quiet
        & git -C $root config user.email 'test@example.invalid'
        & git -C $root config user.name 'Test'
        [System.IO.File]::WriteAllText((Join-Path $root 'clean.txt'), 'embedder.apiKey = existing.embedder.apiKey;')
        & git -C $root add clean.txt
        $secret = ('gh' + 'p_' + ('A' * 36))
        [System.IO.File]::WriteAllText((Join-Path $root 'untracked.txt'), "token=$secret")
        $randomBytes = New-Object byte[] 72
        $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try { $random.GetBytes($randomBytes) } finally { $random.Dispose() }
        $randomValue = [Convert]::ToBase64String($randomBytes)
        [System.IO.File]::WriteAllText((Join-Path $root 'payload.json'), ('{"blob":"' + $randomValue + '"}'))
        New-Item -ItemType Directory -Path (Join-Path $root 'sessions') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'sessions\event.json'), '{}')
        $personalPath = 'C:' + '\Use' + 'rs\ExampleUser\private'
        [System.IO.File]::WriteAllText((Join-Path $root 'path.txt'), $personalPath)
        $scanner = Join-Path $RepoRoot 'scripts\safety-check.ps1'
        $tracked = Invoke-PowerShellFile $scanner @('-Root', $root, '-Scope', 'Tracked')
        Assert-Equal 0 $tracked.ExitCode 'tracked scan must accept a variable reference and ignore untracked fixture'
        # The same characters quoted as a value are not a reference exemption.
        [System.IO.File]::WriteAllText((Join-Path $root 'literal.txt'), ('apiKey = "' + 'existing.embedder.' + 'apiKey";'))
        $stagedSecret = ('github' + '_pat_' + ('B' * 30))
        [System.IO.File]::WriteAllText((Join-Path $root 'staged.txt'), $stagedSecret)
        & git -C $root add staged.txt
        [System.IO.File]::WriteAllText((Join-Path $root 'staged.txt'), 'clean working-tree replacement')
        $staged = Invoke-PowerShellFile $scanner @('-Root', $root, '-Scope', 'Tracked')
        Assert-True ($staged.ExitCode -ne 0) 'tracked scan missed a secret present only in the Git index'
        Assert-True ($staged.Output -match 'secret-prefix') 'staged secret class missing'
        Assert-True ($staged.Output -notmatch [regex]::Escape($stagedSecret)) 'scanner printed the staged secret value'
        & git -C $root rm --cached --force --quiet staged.txt
        Remove-Item -LiteralPath (Join-Path $root 'staged.txt') -Force
        $tree = Invoke-PowerShellFile $scanner @('-Root', $root, '-Scope', 'Tree')
        Assert-True ($tree.ExitCode -ne 0) 'tree scan did not detect secret fixture'
        Assert-True ($tree.Output -match 'secret-prefix') 'secret finding class missing'
        Assert-True ($tree.Output -match 'literal.txt:1 \[credential-assignment\]') 'quoted value bypassed credential scan'
        Assert-True ($tree.Output -match 'long-random-string') 'high-entropy finding class missing'
        Assert-True ($tree.Output -match 'runtime-data-path') 'runtime data finding class missing'
        Assert-True ($tree.Output -match 'personal-absolute-path') 'personal path finding class missing'
        Assert-True ($tree.Output -notmatch [regex]::Escape($secret)) 'scanner printed the secret value'
        Assert-True ($tree.Output -notmatch [regex]::Escape($randomValue)) 'scanner printed the high-entropy value'
    }

    Test-Case 'patch checks stay inside explicitly selected test roots' {
        $root = New-TestRoot
        $piRoot = Join-Path $root 'pi-home'
        New-Item -ItemType Directory -Path $piRoot -Force | Out-Null
        $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\apply-patches.ps1') @(
            '-Profile', 'Task', '-Mode', 'Check', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot
        )
        Assert-True ($result.ExitCode -ne 0) 'empty test root unexpectedly passed patch checks'
        Assert-True ($result.Output -match [regex]::Escape($piRoot)) 'selected test root was not reported'
        Assert-True ($result.Output -notmatch [regex]::Escape((Join-Path $HOME '.pi'))) 'patch wrapper fell back to live ~/.pi'
    }

    Test-Case 'memory patch uses 0 patched, 1 needs apply, 2 fatal and profile settings' {
        $root = New-TestRoot
        $agent = Join-Path $root 'task-profile'
        $pkg = Join-Path $agent 'npm\node_modules\@samfp\pi-memory'
        $dist = Join-Path $pkg 'dist\index.js'
        New-Item -ItemType Directory -Path (Split-Path $dist -Parent) -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $pkg 'package.json'), '{"name":"@samfp/pi-memory","version":"1.6.1"}')
        Copy-Item -LiteralPath (Join-Path $RepoRoot 'patches\memory-windows-runtime\stock-index.js') -Destination $dist
        $patcher = Join-Path $RepoRoot 'patches\memory-windows-runtime\apply.py'
        [IO.File]::WriteAllText((Join-Path $pkg 'package.json'), '{"name":"@samfp/pi-memory","version":"1.6.2"}')
        $wrongVersion = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--check')
        Assert-Equal 2 $wrongVersion.ExitCode 'memory patch must reject a newer package version despite identical dist bytes'
        [IO.File]::WriteAllText((Join-Path $pkg 'package.json'), '{"name":"@samfp/pi-memory","version":"1.6.1"}')

        $stock = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--check')
        Assert-Equal 1 $stock.ExitCode 'stock memory check must mean needs apply'
        $apply = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent)
        Assert-Equal 0 $apply.ExitCode "memory apply failed: $($apply.Output)"
        $patched = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--check')
        Assert-Equal 0 $patched.ExitCode 'patched memory check must pass'
        $canonical = [IO.File]::ReadAllText($dist)
        $canonicalHash = (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash
        Assert-True ($canonical -match 'PI_CODING_AGENT_DIR') 'canonical memory patch ignores PI_CODING_AGENT_DIR for settings'
        Assert-True ($canonical -match 'memory\.db') 'canonical memory patch unexpectedly removed the shared DB default'
        $runtimeBackups = @(Get-ChildItem -LiteralPath (Join-Path $agent '.pi-agent-build-backups\memory-windows-runtime') -Filter 'index.js.before-apply-*' -File)
        Assert-True ($runtimeBackups.Count -ge 1) 'memory apply did not create a runtime backup'
        [IO.File]::WriteAllText($dist, $canonical + "`n// noncanonical drift`n")
        $drift = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--check')
        Assert-Equal 2 $drift.ExitCode 'noncanonical marker-preserving drift must be fatal'
        $driftHash = (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash
        $restoreDrift = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--restore')
        Assert-Equal 2 $restoreDrift.ExitCode 'restore must refuse noncanonical drift'
        Assert-Equal $driftHash (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash 'restore overwrote noncanonical drift'
        [IO.File]::WriteAllText($dist, $canonical)
        $settingsRegression = Invoke-NativeCapture 'node' @((Join-Path $RepoRoot 'patches\memory-windows-runtime\tests\test-memory-settings-path.mjs'), $dist)
        Assert-Equal 0 $settingsRegression.ExitCode "Task-only memory settings regression failed: $($settingsRegression.Output)"
        $injectionRegression = Invoke-NativeCapture 'node' @((Join-Path $RepoRoot 'patches\memory-windows-runtime\tests\test-memory-injection.mjs'), $dist)
        Assert-Equal 0 $injectionRegression.ExitCode "scoped memory injection regression failed: $($injectionRegression.Output)"
        $consolidationRegression = Invoke-NativeCapture 'node' @((Join-Path $RepoRoot 'patches\memory-windows-runtime\tests\test-memory-consolidation.mjs'), $dist)
        Assert-Equal 0 $consolidationRegression.ExitCode "consolidation budgets regression failed: $($consolidationRegression.Output)"

        $again = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent)
        Assert-Equal 0 $again.ExitCode 'memory idempotent apply failed'
        Assert-Equal $canonicalHash (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash 'idempotent apply changed bytes'
        $restore = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--restore')
        Assert-Equal 0 $restore.ExitCode 'memory restore failed'
        Assert-Equal (Get-FileHash -LiteralPath (Join-Path $RepoRoot 'patches\memory-windows-runtime\stock-index.js') -Algorithm SHA256).Hash (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash 'restore was not byte-exact'
        $reapply = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent)
        Assert-Equal 0 $reapply.ExitCode 'memory reapply failed'
        Assert-Equal $canonicalHash (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash 'reapply did not reproduce canonical bytes'

        Copy-Item -LiteralPath (Join-Path $RepoRoot 'patches\memory-windows-runtime\stock-index.js') -Destination $dist -Force
        $winMarker = @($canonical -split "`r?`n" | Where-Object { $_ -match '^\s*// win32:' })[0].Trim()
        [IO.File]::AppendAllText($dist, "`n$winMarker`nglobalThis.__piMemoryTurns = [];`n}`nfunction pushTurn(role, text) {`n}`n", [Text.Encoding]::UTF8)
        $markerShaped = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--check')
        Assert-Equal 2 $markerShaped.ExitCode 'marker-shaped unknown memory state must be fatal'
        $markerHash = (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash
        $markerApply = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent)
        Assert-Equal 2 $markerApply.ExitCode 'apply must refuse marker-shaped unknown state'
        Assert-Equal $markerHash (Get-FileHash -LiteralPath $dist -Algorithm SHA256).Hash 'apply overwrote marker-shaped unknown state'

        [IO.File]::WriteAllText($dist, 'unknown distribution')
        $unknown = Invoke-NativeCapture 'python' @($patcher, '--agent-dir', $agent, '--check')
        Assert-Equal 2 $unknown.ExitCode 'unknown memory state must be fatal'
    }

    Test-Case 'schema validation fails closed for invalid data and unavailable validator' {
        $invalidRepo = Copy-RepositoryFixture
        $runtimePath = Join-Path $invalidRepo 'manifests\runtime.lock.json'
        $runtime = Get-Content -LiteralPath $runtimePath -Raw | ConvertFrom-Json
        $runtime.platform.architecture = 'sparc'
        [IO.File]::WriteAllText($runtimePath, ($runtime | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding($false)))
        $invalid = Invoke-PowerShellFile (Join-Path $invalidRepo 'scripts\verify.ps1') @('-RepositoryOnly', '-RepoRoot', $invalidRepo)
        Assert-True ($invalid.ExitCode -ne 0) 'schema-invalid manifest passed verification'
        Assert-True ($invalid.Output -match 'sparc') 'schema validator did not report the invalid value'

        $noValidatorRepo = Copy-RepositoryFixture
        $fakeBin = Join-Path (New-TestRoot) 'bin'
        New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $fakeBin 'python.cmd'), "@echo ModuleNotFoundError: No module named 'jsonschema'`r`n@exit /b 1`r`n")
        $oldPath = $env:PATH
        try {
            $env:PATH = "$fakeBin;$oldPath"
            $missing = Invoke-PowerShellFile (Join-Path $noValidatorRepo 'scripts\verify.ps1') @('-RepositoryOnly', '-RepoRoot', $noValidatorRepo)
        } finally { $env:PATH = $oldPath }
        Assert-True ($missing.ExitCode -ne 0) 'verification passed without the JSON Schema validator'
        Assert-True ($missing.Output -match 'jsonschema') 'missing validator was not identified'
    }

    Test-Case 'Serena CBM and session patchers keep tracked stores immutable and refuse drift' {
        $storeFiles = @(
            (Join-Path $RepoRoot 'patches\serena-tools\store\index.ts.orig-0.10.1'),
            (Join-Path $RepoRoot 'patches\pi-cbm-011\store\client.ts.orig-1.2.1'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\config.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\parser.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\dist\index.js'),
            (Join-Path $RepoRoot 'patches\serena-tools\store\guidance.ts.orig-0.10.1'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\index.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\utils.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\session-index.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\fts-index.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\index-service.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\src\embedder.ts'),
            (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1\dist\index-worker.js')
        )
        $before = Get-FileHashes $storeFiles
        $python = (Get-Command python).Source
        $root = New-TestRoot

        $serenaAgent = Join-Path $root 'serena-profile'
        $serenaPkg = Join-Path $serenaAgent 'npm\node_modules\@bacnh85\pi-serena'
        New-Item -ItemType Directory -Path (Join-Path $serenaPkg 'extensions\lib') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $serenaPkg 'package.json'), '{"version":"0.10.1"}')
        Copy-Item -LiteralPath $storeFiles[0] -Destination (Join-Path $serenaPkg 'extensions\index.ts')
        Copy-Item -LiteralPath $storeFiles[5] -Destination (Join-Path $serenaPkg 'extensions\lib\guidance.ts')
        $serenaPatcher = Join-Path $RepoRoot 'patches\serena-tools\apply.py'
        $serena = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--apply')
        Assert-Equal 0 $serena.ExitCode "Serena apply failed: $($serena.Output)"
        Assert-True (Test-Path -LiteralPath (Join-Path $serenaAgent '.pi-agent-build-backups\serena-tools')) 'Serena runtime backup missing'
        $serenaGuidance = Join-Path $serenaPkg 'extensions\lib\guidance.ts'
        Assert-True (-not ([IO.File]::ReadAllText($serenaGuidance).Contains('serena_find_implementations'))) 'Serena guidance still advertises a hidden tool'
        $serenaHashes = Get-FileHashes @((Join-Path $serenaPkg 'extensions\index.ts'), $serenaGuidance)
        $serenaAgain = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--apply')
        Assert-Equal 0 $serenaAgain.ExitCode 'Serena second apply failed'
        Assert-HashesEqual $serenaHashes (Get-FileHashes @((Join-Path $serenaPkg 'extensions\index.ts'), $serenaGuidance)) 'Serena idempotent apply changed bytes'
        [IO.File]::AppendAllText($serenaGuidance, '// drift')
        $guidanceDrift = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--apply')
        Assert-Equal 2 $guidanceDrift.ExitCode 'Serena guidance drift must fail closed'
        Copy-Item -LiteralPath $storeFiles[5] -Destination $serenaGuidance -Force
        $mixedSerena = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--check')
        Assert-Equal 2 $mixedSerena.ExitCode 'Serena mixed tools/guidance state must fail closed'
        Copy-Item -LiteralPath $storeFiles[0] -Destination (Join-Path $serenaPkg 'extensions\index.ts') -Force
        $serenaApply = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--apply')
        Assert-Equal 0 $serenaApply.ExitCode 'Serena reapply failed'
        $serenaRestore = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--restore')
        Assert-Equal 0 $serenaRestore.ExitCode 'Serena restore failed'
        Assert-Equal (Get-FileHash $storeFiles[0]).Hash (Get-FileHash (Join-Path $serenaPkg 'extensions\index.ts')).Hash 'Serena index restore differs'
        Assert-Equal (Get-FileHash $storeFiles[5]).Hash (Get-FileHash $serenaGuidance).Hash 'Serena guidance restore differs'
        [IO.File]::WriteAllText((Join-Path $serenaPkg 'extensions\index.ts'), 'unknown Serena source')
        $serenaDrift = Invoke-NativeCapture $python @($serenaPatcher, '--agent-dir', $serenaAgent, '--apply')
        Assert-Equal 2 $serenaDrift.ExitCode 'Serena apply did not refuse unknown source'

        # pi-cbm-011 is retired: pi-cbm 2.0.0 carries both fixes upstream and the
        # pair is natively compatible. The patcher stays fail-closed for rollback
        # only; verification must never require apply.py --check anymore.
        $cbmLock = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\pi-packages.lock.json') -Raw | ConvertFrom-Json
        $cbmEntry = @($cbmLock.profiles.codeOnly | Where-Object { $_.package -eq 'pi-cbm' })[0]
        Assert-Equal 'npm:pi-cbm@2.0.0' ([string]$cbmEntry.source) 'pi-cbm source pin moved to 2.0.0'
        Assert-Equal 'codebase-memory-mcp@0.12.1' ([string]$cbmEntry.external) 'pi-cbm external pin moved to CBM 0.12.1'
        Assert-True (-not ($cbmEntry.PSObject.Properties.Name -contains 'patch')) 'packages lock still references the retired pi-cbm-011 patch'
        $externalLock = Get-Content -LiteralPath (Join-Path $RepoRoot 'manifests\external-tools.lock.json') -Raw | ConvertFrom-Json
        $cbmTool = @($externalLock.codeProfile | Where-Object { $_.package -eq 'codebase-memory-mcp' })[0]
        Assert-Equal '0.12.1' ([string]$cbmTool.version) 'external CBM pin moved to 0.12.1'
        Assert-Equal 'codebase-memory-mcp/bin/codebase-memory-mcp.exe' ([string]$cbmTool.npmExecutableRelativePath) 'CBM npm executable relative path drifted'

        $cbmAgent = Join-Path $root 'cbm-profile'
        $cbmPkg = Join-Path $cbmAgent 'npm\node_modules\pi-cbm'
        New-Item -ItemType Directory -Path (Join-Path $cbmPkg 'src\cbm') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $cbmPkg 'package.json'), '{"version":"2.0.0"}')
        Copy-Item -LiteralPath $storeFiles[1] -Destination (Join-Path $cbmPkg 'src\cbm\client.ts')
        $cbmExe = Join-Path $root 'tools\codebase-memory-mcp.exe'
        New-VersionExecutable -Path $cbmExe -Version '0.12.1' -CbmHelp
        $cbmPatcher = Join-Path $RepoRoot 'patches\pi-cbm-011\apply.py'
        $cbmTarget = Join-Path $cbmPkg 'src\cbm\client.ts'
        $cbmStockHash = (Get-FileHash -LiteralPath $cbmTarget -Algorithm SHA256).Hash
        $cbmCheck = Invoke-NativeCapture $python @($cbmPatcher, '--agent-dir', $cbmAgent, '--check') @{ PI_CBM_BIN = $cbmExe }
        Assert-Equal 2 $cbmCheck.ExitCode 'retired pi-cbm-011 check must refuse the natively compatible pair 2.0.0 x 0.12.1'
        $cbmApply = Invoke-NativeCapture $python @($cbmPatcher, '--agent-dir', $cbmAgent, '--apply') @{ PI_CBM_BIN = $cbmExe }
        Assert-Equal 2 $cbmApply.ExitCode 'retired pi-cbm-011 apply must refuse pi-cbm 2.0.0'
        Assert-Equal $cbmStockHash (Get-FileHash -LiteralPath $cbmTarget -Algorithm SHA256).Hash 'retired pi-cbm-011 apply rewrote a natively compatible 2.0.0 install'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $cbmAgent '.pi-agent-build-backups\pi-cbm-011'))) 'retired pi-cbm-011 apply created a runtime backup'

        $sessionAgent = Join-Path $root 'session-profile'
        $sessionPkg = Join-Path $sessionAgent 'npm\node_modules\pi-session-search'
        [IO.File]::WriteAllText((New-Item -ItemType File -Path (Join-Path $sessionPkg 'package.json') -Force).FullName, '{"version":"1.6.1"}')
        foreach ($rel in @('src\config.ts', 'src\parser.ts', 'dist\index.js', 'src\index.ts', 'src\utils.ts', 'src\session-index.ts', 'src\fts-index.ts', 'src\index-service.ts', 'src\embedder.ts', 'dist\index-worker.js')) {
            $src = Join-Path (Join-Path $RepoRoot 'patches\session-search-profile\store\1.6.1') $rel
            $dst = Join-Path $sessionPkg $rel
            New-Item -ItemType Directory -Path (Split-Path $dst -Parent) -Force | Out-Null
            Copy-Item -LiteralPath $src -Destination $dst
        }
        $sessionPatcher = Join-Path $RepoRoot 'patches\session-search-profile\apply.py'
        $session = Invoke-NativeCapture $python @($sessionPatcher, '--agent-dir', $sessionAgent, '--apply')
        Assert-Equal 0 $session.ExitCode "session-search apply failed: $($session.Output)"
        Assert-True (Test-Path -LiteralPath (Join-Path $sessionAgent '.pi-agent-build-backups\session-search-profile')) 'session runtime backup missing'
        [IO.File]::WriteAllText((Join-Path $sessionPkg 'src\config.ts'), 'unknown session source')
        $sessionDrift = Invoke-NativeCapture $python @($sessionPatcher, '--agent-dir', $sessionAgent, '--apply')
        Assert-Equal 2 $sessionDrift.ExitCode 'session apply did not refuse unknown source'

        $after = Get-FileHashes $storeFiles
        Assert-HashesEqual $before $after 'tracked pristine store changed during patch apply'
    }

    Test-Case 'verifier applies external probe semantics without executing fetch' {
        $root = New-TestRoot
        $tools = New-FakeInstallToolchain $root
        New-VersionExecutable -Path (Join-Path $tools.Bin 'ast-grep.exe') -Version '0.51.2'
        New-VersionExecutable -Path (Join-Path $tools.Bin 'serena.exe') -Version '1.7.0'
        $cbmExe = Join-Path $tools.Prefix 'node_modules\codebase-memory-mcp\bin\codebase-memory-mcp.exe'
        New-VersionExecutable -Path $cbmExe -Version '0.12.1'
        [IO.File]::WriteAllText((Join-Path $tools.Bin 'context7-mcp.cmd'), "@echo 3.2.2`r`n")
        $braveMeta = Join-Path $tools.Prefix 'node_modules\@brave\brave-search-mcp-server\package.json'
        New-Item -ItemType Directory -Path (Split-Path $braveMeta -Parent) -Force | Out-Null
        [IO.File]::WriteAllText($braveMeta, '{"version":"2.0.85"}')
        $braveMarker = Join-Path $root 'brave-was-executed.txt'
        [IO.File]::WriteAllText((Join-Path $tools.Bin 'brave-search-mcp-server.cmd'), "@echo called>`"$braveMarker`"`r`n@exit /b 9`r`n")
        $fetchMarker = Join-Path $root 'fetch-was-executed.txt'
        [IO.File]::WriteAllText((Join-Path $tools.Bin 'mcp-server-fetch.cmd'), "@echo called>`"$fetchMarker`"`r`n@exit /b 9`r`n")
        $oldPath = $env:PATH
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $ok = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @('-Profile', 'Code', '-ExternalOnly', '-RepoRoot', $RepoRoot)
        } finally { $env:PATH = $oldPath }
        Assert-Equal 0 $ok.ExitCode "external probes failed: $($ok.Output)"
        Assert-True (-not (Test-Path -LiteralPath $fetchMarker)) 'fetch was executed even though it has no version probe'
        Assert-True (-not (Test-Path -LiteralPath $braveMarker)) 'Brave server was executed instead of reading npm metadata'
        Assert-True ($ok.Output -match 'brave-search-mcp-server.*2\.0\.85') 'Brave package version was not checked'
        Assert-True ($ok.Output -match 'codebase-memory-mcp.*0\.12\.1') 'CBM real executable under npm root was not checked'

        $missingRepo = Copy-RepositoryFixture
        $externalPath = Join-Path $missingRepo 'manifests\external-tools.lock.json'
        $externalManifest = Get-Content -LiteralPath $externalPath -Raw | ConvertFrom-Json
        @($externalManifest.mcp | Where-Object { $_.package -eq '@brave/brave-search-mcp-server' })[0].command = 'definitely-missing-brave-probe'
        [IO.File]::WriteAllText($externalPath, ($externalManifest | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding($false)))
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $missingOptional = Invoke-PowerShellFile (Join-Path $missingRepo 'scripts\verify.ps1') @('-Profile', 'Code', '-ExternalOnly', '-RepoRoot', $missingRepo)
        } finally { $env:PATH = $oldPath }
        Assert-Equal 0 $missingOptional.ExitCode "missing optional probe became fatal: $($missingOptional.Output)"
        Assert-True ($missingOptional.Output -match 'brave-search.*optional') 'missing optional MCP command was not a warning'

        [IO.File]::WriteAllText((Join-Path $tools.Bin 'context7-mcp.cmd'), "@echo 0.0.0`r`n")
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $bad = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @('-Profile', 'Code', '-ExternalOnly', '-RepoRoot', $RepoRoot)
        } finally { $env:PATH = $oldPath }
        Assert-Equal 0 $bad.ExitCode 'irrelevant local Context7 CLI affected the remote-only requirement'

        [IO.File]::WriteAllText((Join-Path $tools.Bin 'context7-mcp.cmd'), "@echo 3.2.2`r`n")
        [IO.File]::WriteAllText($braveMeta, '{"version":"0.0.0"}')
        try {
            $env:PATH = "$($tools.Bin);$oldPath"
            $badBrave = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @('-Profile', 'Task', '-ExternalOnly', '-RepoRoot', $RepoRoot)
        } finally { $env:PATH = $oldPath }
        Assert-True ($badBrave.ExitCode -ne 0) 'wrong Brave npm metadata version was not rejected'
        Assert-True ($badBrave.Output -match 'brave-search-mcp-server expected 2\.0\.85') 'Brave version failure was not reported'
        Assert-True (-not (Test-Path -LiteralPath $braveMarker)) 'Brave server was started by a failing probe'
    }

    Test-Case 'Trace remains installed but canonical Code and Task filters reject opt-in drift' {
        function Read-JsonFile { param([string]$Path) return ([IO.File]::ReadAllText($Path) | ConvertFrom-Json) }
        $root = New-TestRoot
        $tokens = $null; $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'scripts\verify.ps1'), [ref]$tokens, [ref]$errors)
        $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Compare-ProfileTemplate' }, $true).Extent.Text
        $manifest = Read-JsonFile (Join-Path $RepoRoot 'manifests\pi-packages.lock.json')
        $version = [string](Read-JsonFile (Join-Path $RepoRoot 'manifests\runtime.lock.json')).runtime.pi.version
        foreach ($profile in @('Code','Task')) {
            foreach ($state in @('canonical','enabled','empty-item','missing-filter','string')) {
                $settings = Read-JsonFile (Join-Path $RepoRoot "profiles\$($profile.ToLowerInvariant())\settings.template.json")
                $index = 0; while ($index -lt $settings.packages.Count -and ($settings.packages[$index] -is [string] -or [string]$settings.packages[$index].source -ne 'npm:pi-trace-extension@0.1.16')) { $index++ }
                Assert-True ($index -lt $settings.packages.Count) 'Installed Trace package missing'
                if ($state -eq 'enabled') { $settings.packages[$index].extensions = @('extensions/trace') }
                if ($state -eq 'empty-item') { $settings.packages[$index].extensions = @('') }
                if ($state -eq 'missing-filter') { $settings.packages[$index].PSObject.Properties.Remove('extensions') }
                if ($state -eq 'string') { $settings.packages[$index] = [string]$settings.packages[$index].source }
                $file = Join-Path $root "$profile-$state.json"
                [IO.File]::WriteAllText($file, ($settings | ConvertTo-Json -Depth 100))
                $rejected = $false
                try {
                    & {
                        function Pass { param($Message) }
                        function Fail { param($Message) throw $Message }
                        function Get-EntrySource { param($Item) if ($Item -is [string]) { return $Item }; return [string]$Item.source }
                        . ([scriptblock]::Create($definition))
                        Compare-ProfileTemplate $profile $file $manifest $version
                    }
                } catch { $rejected = $true }
                Assert-Equal ($state -ne 'canonical') $rejected "$profile/$state Trace filter decision wrong"
            }
        }
    }

    Test-Case 'repository-only verification performs no profile writes' {
        $root = New-TestRoot
        $piRoot = Join-Path $root 'must-not-exist'
        $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @(
            '-RepositoryOnly', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot
        )
        Assert-Equal 0 $result.ExitCode "repository verification failed: $($result.Output)"
        Assert-True (-not (Test-Path -LiteralPath $piRoot)) 'repository verification created a Pi root'
        Assert-True ($result.Output -match 'PASS') 'verification emitted no PASS results'
    }

    Test-Case 'verification continues after a failing child patch process' {
        $root = New-TestRoot
        $piRoot = Join-Path $root 'empty-pi-home'
        New-Item -ItemType Directory -Path $piRoot -Force | Out-Null
        $result = Invoke-PowerShellFile (Join-Path $RepoRoot 'scripts\verify.ps1') @(
            '-Profile', 'Task', '-SkipExternalChecks', '-PiRoot', $piRoot, '-RepoRoot', $RepoRoot
        )
        Assert-True ($result.ExitCode -ne 0) 'empty profile unexpectedly verified'
        Assert-True ($result.Output -match 'VERIFY result:') 'child patch script terminated the parent verifier'
    }
} finally {
    foreach ($path in $script:TempRoots) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "RESULT passed=$script:Passed failed=$script:Failed"
if ($script:Failed -gt 0) { exit 1 }
exit 0
