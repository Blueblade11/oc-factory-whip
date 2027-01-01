<#
.SYNOPSIS
    Hermetic test suite for the Factory profile renderer (board task T072, phase 1).

.DESCRIPTION
    Exercises tools/profile-render.ps1 and the profile artefacts against
    TEMPORARY data only - the live OpenCode config is never read or written, no
    network call is made and no machine-specific value is used. Coverage:

      A  canonical serializer (order independence, arrays, escapes, date normalisation)
      B  profile validation (schema 1 only, required fields, inline-secret rejection)
      C  {{VAR}} resolution (profile vars -> overrides -> legacy aliases, fail closed)
      D  golden render: the host profile from tests/fixtures/host-adapter.json
         reproduces the redacted baseline tests/profiles/golden/opencode.baseline.json
         exactly (text + deep)
      E  merge preservation: unknown providers/MCP servers/top-level keys survive
      F  legacy template path (4-placeholder contract) still works
      G  portable base, @none profile, null-removal merge semantics

    Run it with either edition:
      pwsh tests/profiles/profile-render-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/profiles/profile-render-tests.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\profiles\profile-render-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$renderHelper = Join-Path (Join-Path $repoRoot 'tools') 'profile-render.ps1'
if (-not (Test-Path -LiteralPath $renderHelper)) { throw "renderer not found: $renderHelper" }
. $renderHelper

$goldenDir = Join-Path $PSScriptRoot 'golden'
$baselinePath = Join-Path $goldenDir 'opencode.baseline.json'
$manifestPath = Join-Path $goldenDir 'manifest.json'
. (Join-Path (Join-Path $repoRoot 'tests') 'fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$residentProvider = [string]$hostAdapter.providers.resident
$localGpuProvider = [string]$hostAdapter.providers.localGpu
$otherProvider = [string]$hostAdapter.providers.other
$localGpuToken = ($localGpuProvider -replace '-', '_').ToUpperInvariant()
$otherToken = $otherProvider.ToUpperInvariant()
$residentDefaultModel = [string]$hostAdapter.models.remoteDefault
$legacyProfilePath = Join-Path $repoRoot ([string]$hostAdapter.profile -replace '/', '\')
$templatePath = Join-Path (Join-Path $repoRoot 'config') 'opencode.json.template'
$schemaPath = Join-Path (Join-Path $repoRoot 'config') 'profile.schema.json'

$work = Join-Path $env:TEMP ('opencode\profile-render-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Assert-Throws {
    param([string]$Name, [scriptblock]$Block, [string]$Match = '')
    $threw = $false
    $message = ''
    try { & $Block | Out-Null }
    catch { $threw = $true; $message = $_.Exception.Message }
    $ok = $threw
    if ($ok -and $Match) { $ok = ($message -match $Match) }
    Assert $Name $ok ("(threw: {0}; message: {1})" -f $threw, ($message -replace "`r?`n", ' '))
}
function Write-TestJson {
    # Write a JSON document to the temp dir and return its path.
    param([string]$Name, $Object)
    $p = Join-Path $work $Name
    [System.IO.File]::WriteAllText($p, ($Object | ConvertTo-Json -Depth 100), $utf8)
    return $p
}
function Get-NormalizedSha {
    param([string]$Path)
    $text = (Get-Content -LiteralPath $Path -Raw) -replace "`r`n", "`n"
    $bytes = $utf8.GetBytes($text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '').ToUpperInvariant()
}

# Marker values standing in for the redacted machine-specific values (never real ones).
$legacyMarker = @{
    INFERENCE_BASE_URL = ('__REDACTED_BASE_URL_{0}__' -f $residentProvider)
    API_KEY_FILE       = ('__REDACTED_KEY_FILE_{0}__' -f $residentProvider)
    PYTHONW_PATH       = '__REDACTED_PYTHONW_PATH__'
    UVX_PATH           = '__REDACTED_UVX_PATH__'
}
$overlayMarker = @{
    ("{0}_BASE_URL" -f $localGpuToken)     = ('__REDACTED_BASE_URL_{0}__' -f ($localGpuProvider -replace '-', '_'))
    ("{0}_API_KEY_FILE" -f $localGpuToken) = ('__REDACTED_KEY_FILE_{0}__' -f ($localGpuProvider -replace '-', '_'))
    ("{0}_BASE_URL" -f $otherToken)        = ('__REDACTED_BASE_URL_{0}__' -f $otherProvider)
}
$residentBaseUrlMarker = ('__REDACTED_BASE_URL_{0}__' -f $residentProvider)

function Find-MachinePatterns {
    # Returns the list of machine-specific markers found in raw JSON text or in
    # string values (never returns the values themselves).
    param([string]$Text, $Document)
    $hits = @()
    $rawPatterns = @(
        'C:\\\\Users', 'C:/Users', 'D:\\\\', 'D:/', '127\.0\.0\.1', '10\.0\.0\.', 'api-key\.txt'
    )
    foreach ($pat in $rawPatterns) {
        if ($Text -match $pat) { $hits += "raw:$pat" }
    }
    function Test-Values {
        param($Value, [string]$Path)
        $kind = Get-ValueKind $Value
        if ($kind -eq 'string') {
            if ($Value -match '^[A-Za-z]:[\\/]') { $script:valueHits += "${Path}:drive-path" }
            elseif ($Value -match 'Users[\\/]') { $script:valueHits += "${Path}:users-path" }
            elseif ($Value -match 'AppData') { $script:valueHits += "${Path}:appdata" }
            return
        }
        if ($kind -eq 'array') {
            $i = 0
            foreach ($item in @($Value)) { Test-Values $item "${Path}[$i]"; $i++ }
            return
        }
        if ($kind -eq 'object') {
            foreach ($n in (Get-ObjectMemberNames $Value)) { Test-Values (Get-ObjectMember $Value $n) "${Path}.${n}" }
        }
    }
    $script:valueHits = @()
    Test-Values $Document '$'
    $hits += $script:valueHits
    return $hits
}

function Find-InlineSecrets {
    # Returns paths of apiKey members that are not {file:...}/{env:...} references.
    param($Value, [string]$Path)
    $bad = @()
    $kind = Get-ValueKind $Value
    if ($kind -eq 'object') {
        foreach ($n in (Get-ObjectMemberNames $Value)) {
            $v = Get-ObjectMember $Value $n
            if ($n -eq 'apiKey') {
                if (-not ($v -is [string]) -or -not ($v -match '^(\{file:.+\}|\{env:[A-Za-z_][A-Za-z0-9_]*\})$')) { $bad += "${Path}.${n}" }
            }
            $bad += @(Find-InlineSecrets $v "${Path}.${n}")
        }
    }
    elseif ($kind -eq 'array') {
        $i = 0
        foreach ($item in @($Value)) { $bad += @(Find-InlineSecrets $item "${Path}[$i]"); $i++ }
    }
    return $bad
}

# ===========================================================================
Write-Host '=== A. canonical serializer ==='
# ===========================================================================
$orderA = [ordered]@{ b = 2; a = 1; c = [ordered]@{ z = $true; y = $null } }
$orderB = [ordered]@{ c = [ordered]@{ y = $null; z = $true }; a = 1; b = 2 }
Assert 'A1 key order does not change the text' ((ConvertTo-CanonicalJson $orderA) -eq (ConvertTo-CanonicalJson $orderB))
$single = ConvertFrom-JsonText '{"one": ["text"], "empty": [], "obj": {}}'
$singleText = ConvertTo-CanonicalJson $single
Assert 'A2 single-element array preserved' ($singleText -match '"one": \[' -and $singleText -match '"text"')
Assert 'A2 empty array rendered []' ($singleText -match '"empty": \[\]')
Assert 'A2 empty object rendered {}' ($singleText -match '"obj": \{\}')
$escaped = Format-JsonString ("a`"b\c`nd`te")
Assert 'A3 escapes quote/backslash/newline/tab' ($escaped -eq '"a\"b\\c\nd\te"')
$dateTimeText = ConvertTo-CanonicalJson ([ordered]@{ d = [datetime]'2026-12-14T02:07:27Z' })
Assert 'A4 [DateTime] normalised to JSON text' ($dateTimeText -eq (ConvertTo-CanonicalJson ([ordered]@{ d = '2026-12-14T02:07:27Z' }))) $dateTimeText
$parsedLiveShape = ConvertFrom-JsonText '{"k": 262144, "big": 1800000, "f": true}'
Assert 'A5 numbers round-trip identically' ((ConvertTo-CanonicalJson $parsedLiveShape) -eq (ConvertTo-CanonicalJson ([ordered]@{ f = $true; big = 1800000; k = 262144 })))

# ===========================================================================
Write-Host '=== B. profile validation ==='
# ===========================================================================
$legacyDoc = Read-ProfileDocument -Path $legacyProfilePath
Assert 'B1 legacy profile is valid' (@(Test-ProfileDocument -Document $legacyDoc).Count -eq 0) (@(Test-ProfileDocument -Document $legacyDoc) -join '; ')
Assert 'B2 profile.schema.json parses as JSON' ($null -ne (Read-JsonDocument -Path $schemaPath))
Assert 'B2 profile.schema.json is the v1 schema' ((Get-ObjectMember (Read-JsonDocument -Path $schemaPath) 'title') -eq 'Factory Profile v1')

$schema2 = ConvertFrom-JsonText '{"schema": 2, "providers": {}, "model": "p/m"}'
Assert 'B3 schema 2 fails closed' (@(Test-ProfileDocument -Document $schema2) -match 'unsupported profile schema 2').Count -gt 0
Assert-Throws 'B3 schema 2 render refuses' { New-ConfigFromProfile -ProfilePath (Write-TestJson 'schema2.json' $schema2) } 'unsupported profile schema'
$noProviders = ConvertFrom-JsonText '{"schema": 1, "model": "p/m"}'
Assert 'B4 missing providers rejected' (@(Test-ProfileDocument -Document $noProviders) -match 'providers: required').Count -gt 0
$noModel = ConvertFrom-JsonText '{"schema": 1, "providers": {}}'
Assert 'B5 missing model rejected' (@(Test-ProfileDocument -Document $noModel) -match 'model: required').Count -gt 0
$unknownTop = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "p/m", "mystery": 1}'
Assert 'B6 unknown top-level field rejected' (@(Test-ProfileDocument -Document $unknownTop) -match "unknown top-level field 'mystery'").Count -gt 0
$badModel = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "not-a-model"}'
Assert 'B7 malformed model rejected' (@(Test-ProfileDocument -Document $badModel) -match 'model: must be').Count -gt 0
$inlineSecret = ConvertFrom-JsonText '{"schema": 1, "providers": {"p": {"settings": {"baseURL": "http://x/v1", "apiKey": "sk-super-secret"}}}, "model": "p/m"}'
Assert 'B8 inline-secret apiKey rejected' (@(Test-ProfileDocument -Document $inlineSecret) -match 'inline secret').Count -gt 0
Assert-Throws 'B8 inline-secret render refuses' { New-ConfigFromProfile -ProfilePath (Write-TestJson 'inline.json' $inlineSecret) } 'never an inline secret'
$envKey = ConvertFrom-JsonText '{"schema": 1, "providers": {"p": {"settings": {"baseURL": "http://x/v1", "apiKey": "{env:MY_KEY}"}}}, "model": "p/m"}'
Assert 'B9 {env:...} apiKey accepted' (@(Test-ProfileDocument -Document $envKey).Count -eq 0)
$fileKey = ConvertFrom-JsonText '{"schema": 1, "providers": {"p": {"settings": {"apiKey": "{file:C:/keys/k.txt}"}}}, "model": "p/m"}'
Assert 'B9 {file:...} apiKey accepted' (@(Test-ProfileDocument -Document $fileKey).Count -eq 0)
$badAgent = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "p/m", "agents": {"plan": {"temperature": 1}}}'
Assert 'B10 unknown agent field rejected' (@(Test-ProfileDocument -Document $badAgent) -match 'agents.plan.temperature').Count -gt 0
$badOptional = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "p/m", "optional": {"notASection": {}}}'
Assert 'B11 unknown optional section rejected' (@(Test-ProfileDocument -Document $badOptional) -match 'optional.notASection').Count -gt 0
$policiesOptional = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "p/m", "optional": {"policies": [{"action": "provider.use", "resource": "x", "effect": "deny"}]}}'
Assert 'B12 optional.policies accepted' (@(Test-ProfileDocument -Document $policiesOptional).Count -eq 0)
Assert-Throws 'B13 Assert-ProfileDocument throws field-level' { Assert-ProfileDocument -Document $schema2 -Path 'x.json' } 'schema'
$extendsProfile = ConvertFrom-JsonText '{"schema": 1, "extends": "@inherit", "providers": {}, "model": "p/m"}'
Assert 'B14 extends is accepted by the schema' (@(Test-ProfileDocument -Document $extendsProfile).Count -eq 0)
Assert-Throws 'B14 extends is refused by the phase-1 renderer (no silent ignore)' { New-ConfigFromProfile -ProfilePath (Write-TestJson 'extends.json' $extendsProfile) } "extends' is not supported"
Assert-Throws 'B15 non-object base config refused' { New-ConfigFromProfile -ProfilePath $legacyProfilePath -BaseConfig @(1, 2) -Overrides $overlayMarker -LegacyAliases $legacyMarker } 'must be a JSON object'

# ===========================================================================
Write-Host '=== C. {{VAR}} resolution ==='
# ===========================================================================
$tokenProfile = ConvertFrom-JsonText '{"schema": 1, "providers": {"p": {"settings": {"baseURL": "{{URL}}", "apiKey": "{file:fixed-key}"}}}, "model": "p/m", "vars": {"URL": "from-vars"}, "optional": {"mcp": {"servers": {"s": {"command": ["{{URL}}", "{{ALIAS}}"]}}}}}'
$tokenPath = Write-TestJson 'tokens.json' $tokenProfile
$resolved = Resolve-ProfileDocument -Document $tokenProfile -Overrides @{ URL = 'from-override'; ALIAS = 'from-override-alias' } -LegacyAliases @{ ALIAS = 'from-legacy' }
Assert 'C1 profile vars win over overrides' ((Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $resolved 'providers') 'p') 'settings') 'baseURL') -eq 'from-vars')
Assert 'C2 override wins over legacy alias' ((Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $resolved 'optional') 'mcp') 'servers') 's') 'command')[1] -eq 'from-override-alias')
$resolvedLegacy = Resolve-ProfileDocument -Document $tokenProfile -Overrides @{ URL = 'from-override' } -LegacyAliases @{ ALIAS = 'from-legacy' }
Assert 'C3 legacy alias used when nothing else defines it' ((Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $resolvedLegacy 'optional') 'mcp') 'servers') 's') 'command')[1] -eq 'from-legacy')
Assert-Throws 'C4 unresolved token fails closed' { Resolve-ProfileDocument -Document $tokenProfile } 'unresolved variable \{\{ALIAS\}\}'
$tokenNoVars = ConvertFrom-JsonText '{"schema": 1, "providers": {"p": {"settings": {"baseURL": "{{URL}}"}}}, "model": "p/m"}'
Assert-Throws 'C4 token without any source fails closed' { Resolve-ProfileDocument -Document $tokenNoVars } 'unresolved variable \{\{URL\}\}'
Assert-Throws 'C4 unresolved standalone token fails closed' { Resolve-ProfileValue -Value 'x{{MISSING}}y' -Vars @{} -Overrides @{} -LegacyAliases @{} -Path 'p' } 'unresolved variable \{\{MISSING\}\}'
$nested = Resolve-ProfileValue -Value ([ordered]@{ a = @('x{{V}}y') }) -Vars @{ V = 'Z' } -Overrides @{} -LegacyAliases @{} -Path 'n'
$nestedArray = Get-ObjectMember $nested 'a'
Assert 'C5 token resolved inside nested arrays' ($nestedArray[0] -eq 'xZy')
$emptyOverride = Resolve-ProfileValue -Value '{{V}}' -Vars @{} -Overrides @{ V = '' } -LegacyAliases @{ V = 'legacy' } -Path 'e'
Assert 'C6 empty override counts as provided' ($emptyOverride -eq '')

# ===========================================================================
Write-Host '=== D. golden render ==='
# ===========================================================================
$renderedCfg = New-ConfigFromProfile -ProfilePath $legacyProfilePath -Overrides $overlayMarker -LegacyAliases $legacyMarker
$renderedText = ConvertTo-CanonicalJson $renderedCfg
$baselineText = ((Get-Content -LiteralPath $baselinePath -Raw) -replace "`r`n", "`n").TrimEnd("`n")
$baselineCfg = ConvertFrom-JsonText $baselineText

$goldenDiffs = @(Compare-JsonValue $renderedCfg $baselineCfg)
Assert 'D1 parsed render deep-equals the baseline' ($goldenDiffs.Count -eq 0) (($goldenDiffs | Select-Object -First 5) -join ' | ')
Assert 'D2 rendered text equals the baseline under the same serializer' ($renderedText -eq $baselineText)
$tokensLeft = [regex]::Matches($renderedText, '\{\{[A-Za-z_][A-Za-z0-9_]*\}\}')
Assert 'D3 no {{VAR}} token remains in the render' ($tokensLeft.Count -eq 0) (($tokensLeft | ForEach-Object { $_.Value }) -join ',')
$renderSecrets = @(Find-InlineSecrets $renderedCfg '$')
Assert 'D4 every rendered apiKey is a {file:...}/{env:...} reference' ($renderSecrets.Count -eq 0) ($renderSecrets -join ',')
$baselineHits = @(Find-MachinePatterns -Text $baselineText -Document $baselineCfg)
Assert 'D5 baseline fixture carries no machine-specific value' ($baselineHits.Count -eq 0) ($baselineHits -join ',')
$baselineSecrets = @(Find-InlineSecrets $baselineCfg '$')
Assert 'D5 baseline fixture carries no inline secret' ($baselineSecrets.Count -eq 0) ($baselineSecrets -join ',')

$manifest = Read-JsonDocument -Path $manifestPath
Assert 'D6 manifest has capturedAt' ([bool](Get-ObjectMember $manifest 'capturedAt'))
foreach ($section in @('source', 'template', 'profile')) {
    $sha = Get-ObjectMember (Get-ObjectMember $manifest $section) 'sha256'
    Assert "D6 manifest.$section.sha256 is a SHA-256" ($sha -is [string] -and $sha -match '^[0-9A-F]{64}$')
}
Assert 'D6 manifest.redactionRules is a non-empty array' (@(Get-ObjectMember $manifest 'redactionRules').Count -gt 0)
Assert 'D7 manifest profile hash matches the committed legacy profile' ((Get-ObjectMember (Get-ObjectMember $manifest 'profile') 'sha256') -eq (Get-NormalizedSha $legacyProfilePath))

# ===========================================================================
Write-Host '=== E. merge preservation ==='
# ===========================================================================
$existingDoc = ConvertFrom-JsonText (@'
{
  "$schema": "https://opencode.ai/config.json",
  "model": "existing/model",
  "policies": [ { "action": "provider.use", "resource": "keep-me", "effect": "ask" } ],
  "providers": {
    "mystery-provider": { "name": "Mystery", "settings": { "baseURL": "http://mystery.invalid/v1" } },
    "__RESIDENT_PROVIDER__": { "settings": { "customExtra": "keep-me" } }
  },
  "mcp": { "servers": { "mystery-mcp": { "type": "remote", "url": "https://mystery.invalid/mcp" } } },
  "x-custom-top-level": { "keep": [1, 2, 3] },
  "agents": { "build": { "customAgentField": true, "model": "old/model" } }
}
'@).Replace('__RESIDENT_PROVIDER__', $residentProvider)
$merged = New-ConfigFromProfile -ProfilePath $legacyProfilePath -BaseConfig $existingDoc -Overrides $overlayMarker -LegacyAliases $legacyMarker
$mergedProviders = Get-ObjectMember $merged 'providers'
$mergedMcpServers = Get-ObjectMember (Get-ObjectMember $merged 'mcp') 'servers'
$mergedAgents = Get-ObjectMember $merged 'agents'

Assert 'E1 profile model overrides the existing model' ((Get-ObjectMember $merged 'model') -eq $residentDefaultModel)
Assert 'E2 unknown provider preserved verbatim' ((ConvertTo-CanonicalJson (Get-ObjectMember $mergedProviders 'mystery-provider')) -eq (ConvertTo-CanonicalJson (Get-ObjectMember (Get-ObjectMember $existingDoc 'providers') 'mystery-provider')))
$residentMerged = Get-ObjectMember $mergedProviders $residentProvider
Assert 'E3 provider settings deep-merge (existing extra key kept)' ((Get-ObjectMember (Get-ObjectMember $residentMerged 'settings') 'customExtra') -eq 'keep-me')
Assert 'E3 profile values win on conflict' ((Get-ObjectMember (Get-ObjectMember $residentMerged 'settings') 'baseURL') -eq $residentBaseUrlMarker)
Assert 'E4 unknown MCP server preserved' ($null -ne (Get-ObjectMember $mergedMcpServers 'mystery-mcp'))
Assert 'E4 profile MCP server added' ($null -ne (Get-ObjectMember $mergedMcpServers 'game-dictionary'))
Assert 'E5 unknown top-level key preserved' ((ConvertTo-CanonicalJson (Get-ObjectMember $merged 'x-custom-top-level')) -eq (ConvertTo-CanonicalJson (Get-ObjectMember $existingDoc 'x-custom-top-level')))
$buildMerged = Get-ObjectMember $mergedAgents 'build'
Assert 'E6 unknown agent field preserved' ((Get-ObjectMember $buildMerged 'customAgentField') -eq $true)
Assert 'E6 profile agent field applied' ((Get-ObjectMember $buildMerged 'model') -eq $residentDefaultModel)
$missing = @()
foreach ($n in (Get-ObjectMemberNames $existingDoc)) { if (-not (Test-ObjectMember $merged $n)) { $missing += $n } }
Assert 'E7 no existing top-level key dropped' ($missing.Count -eq 0) ($missing -join ',')
$mergedTwice = New-ConfigFromProfile -ProfilePath $legacyProfilePath -BaseConfig $merged -Overrides $overlayMarker -LegacyAliases $legacyMarker
Assert 'E8 merge is idempotent' ((ConvertTo-CanonicalJson $mergedTwice) -eq (ConvertTo-CanonicalJson $merged))

# ===========================================================================
Write-Host '=== F. legacy template path ==='
# ===========================================================================
# The shipped template is provider-neutral (T340/#423): no host provider/mcp/host
# placeholders. Convert-TemplateToConfig must still render it cleanly and must
# remain backward-compatible for legacy-shaped templates that carry those
# sections.
$legacyCfg = Convert-TemplateToConfig -TemplatePath $templatePath -InferenceBaseUrl 'http://127.0.0.1:9999/v1' -ApiKeyFile 'C:/keys/api-key.txt' -PythonwPath 'C:/py/pythonw.exe' -UvxPath 'C:/py/uvx.exe' -Warn { param($m) }
$legacyText = ConvertTo-CanonicalJson $legacyCfg
Assert 'F1 portable template renders (no crash) with legacy params' ($null -ne $legacyCfg)
Assert 'F1 no legacy placeholder remains' (-not ($legacyText -match '\{\{(INFERENCE_BASE_URL|API_KEY_FILE|PYTHONW_PATH|UVX_PATH)\}\}'))
Assert 'F1 portable template has no providers block' (-not (Test-ObjectMember $legacyCfg 'providers'))
Assert 'F1 portable template has no mcp block' (-not (Test-ObjectMember $legacyCfg 'mcp'))
Assert 'F1 portable template has no top-level model' (-not (Test-ObjectMember $legacyCfg 'model'))

# Backward-compat: a legacy-shaped template (synthetic) still gets substitutions.
$legacyShape = ConvertFrom-JsonText (@'
{
  "$schema": "https://opencode.ai/config.json",
  "default_agent": "orchestrator",
  "providers": {
    "__RESIDENT_PROVIDER__": {
      "settings": {
        "baseURL": "{{INFERENCE_BASE_URL}}",
        "apiKey": "{file:{{API_KEY_FILE}}}"
      }
    }
  },
  "mcp": {
    "servers": {
      "godot-ai": {
        "command": ["{{PYTHONW_PATH}}", "-c", "x", "{{UVX_PATH}}"]
      }
    }
  }
}
'@).Replace('__RESIDENT_PROVIDER__', $residentProvider)
$legacyShapePath = Write-TestJson 'legacy-shape.template.json' $legacyShape
$legacyShapeCfg = Convert-TemplateToConfig -TemplatePath $legacyShapePath -InferenceBaseUrl 'http://127.0.0.1:9999/v1' -ApiKeyFile 'C:/keys/api-key.txt' -PythonwPath 'C:/py/pythonw.exe' -UvxPath 'C:/py/uvx.exe' -Warn { param($m) }
Assert 'F2 legacy-shaped baseURL replaced' ((Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $legacyShapeCfg 'providers') $residentProvider) 'settings') 'baseURL') -eq 'http://127.0.0.1:9999/v1')
Assert 'F2 legacy-shaped apiKey wrapped as {file:...}' ((Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $legacyShapeCfg 'providers') $residentProvider) 'settings') 'apiKey') -eq '{file:C:/keys/api-key.txt}')
$godotCmd = Get-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $legacyShapeCfg 'mcp') 'servers') 'godot-ai') 'command'
Assert 'F2 legacy-shaped pythonw/uvx paths substituted' (($godotCmd[0] -eq 'C:/py/pythonw.exe') -and ($godotCmd[3] -eq 'C:/py/uvx.exe'))
$noKeyWarn = New-Object System.Collections.ArrayList
$noKeyCfg = Convert-TemplateToConfig -TemplatePath $legacyShapePath -ApiKeyFile '' -PythonwPath 'C:/py/pythonw.exe' -UvxPath 'C:/py/uvx.exe' -Warn { param($m) [void]$noKeyWarn.Add($m) }
Assert 'F3 apiKey omitted when no key file' (-not (Test-ObjectMember (Get-ObjectMember (Get-ObjectMember (Get-ObjectMember $noKeyCfg 'providers') $residentProvider) 'settings') 'apiKey'))
Assert 'F3 omission is warned about' ($noKeyWarn.Count -gt 0)
$noMcpCfg = Convert-TemplateToConfig -TemplatePath $legacyShapePath -PythonwPath '' -UvxPath '' -Warn { param($m) }
Assert 'F4 mcp omitted when no tool paths' (-not (Test-ObjectMember $noMcpCfg 'mcp'))
$onePathWarn = New-Object System.Collections.ArrayList
$onePathCfg = Convert-TemplateToConfig -TemplatePath $legacyShapePath -PythonwPath 'C:/py/pythonw.exe' -Warn { param($m) [void]$onePathWarn.Add($m) }
Assert 'F4 mcp omitted when only one tool path' (-not (Test-ObjectMember $onePathCfg 'mcp'))
Assert 'F4 half-provided pair is warned about' (@($onePathWarn | Where-Object { $_ -match 'BOTH' }).Count -gt 0)

# ===========================================================================Write-Host '=== G. portable base / @none / merge semantics ==='
# ===========================================================================
$noneProfile = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "@none"}'
$noneCfg = New-ConfigFromProfile -ProfilePath (Write-TestJson 'none.json' $noneProfile)
Assert 'G1 @none profile omits model' (-not (Test-ObjectMember $noneCfg 'model'))
Assert 'G1 empty providers leave no providers key' (-not (Test-ObjectMember $noneCfg 'providers'))
Assert 'G1 portable base constants present' ((Get-ObjectMember $noneCfg '$schema') -eq 'https://opencode.ai/config.json' -and (Get-ObjectMember $noneCfg 'default_agent') -eq 'orchestrator')
$bareExisting = ConvertFrom-JsonText '{"model": "keep/me"}'
$withBase = New-ConfigFromProfile -ProfilePath (Write-TestJson 'none2.json' $noneProfile) -BaseConfig $bareExisting
Assert 'G2 portable defaults injected into a bare existing config' ((Get-ObjectMember $withBase 'default_agent') -eq 'orchestrator')
$schemaOwned = ConvertFrom-JsonText '{"$schema": "https://example.invalid/config.json", "model": "keep/me"}'
$withOwnSchema = New-ConfigFromProfile -ProfilePath (Write-TestJson 'none3.json' $noneProfile) -BaseConfig $schemaOwned
Assert 'G2 existing values win over portable defaults' ((Get-ObjectMember $withOwnSchema '$schema') -eq 'https://example.invalid/config.json')
$nullProfile = ConvertFrom-JsonText '{"schema": 1, "providers": {}, "model": "p/m", "optional": {"experimental": {"subagent_depth": null}}}'
$nullExisting = ConvertFrom-JsonText '{"experimental": {"subagent_depth": 2, "other": true}}'
$nullMerged = New-ConfigFromProfile -ProfilePath (Write-TestJson 'nulls.json' $nullProfile) -BaseConfig $nullExisting
Assert 'G3 explicit null removes the merged key' (-not (Test-ObjectMember (Get-ObjectMember $nullMerged 'experimental') 'subagent_depth'))
Assert 'G3 sibling keys survive a null removal' ((Get-ObjectMember (Get-ObjectMember $nullMerged 'experimental') 'other') -eq $true)

# ===========================================================================
Remove-Item -LiteralPath $work -Recurse -Force
Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
