# Run with pwsh -NoProfile -File agent/test_install_windows.ps1.
# Never run a downloaded executable or modify a real service in this test.
$ErrorActionPreference = "Stop"
$root = Join-Path ([IO.Path]::GetTempPath()) ("nezha-install-test-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $root | Out-Null
try {
    $destination = Join-Path $root "nezha"
    $shared = Join-Path $root "temp"
    New-Item -Path $destination, $shared -ItemType Directory | Out-Null
    $config = Join-Path $destination "config.yml"
    $existing = Join-Path $destination "nezha-agent.exe"
    $unrelated = Join-Path $shared "unrelated.txt"
    $otherArchive = Join-Path $root "nezha.zip"
    foreach ($path in @($config, $unrelated, $otherArchive)) {
        Set-Content -LiteralPath $path -Value "keep"
    }

    $source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot "install.ps1")
    $source = $source.Replace('"C:\nezha"', '$destination').Replace('[System.IO.Path]::GetTempPath()', '$root')
    $source = $source.Replace('& $agentPath service', 'Invoke-TestService').Replace('Global\NezhaAgentInstall', [guid]::NewGuid().ToString("N"))
    if ($source -match 'C:\\|& \$agentPath') { throw "Unisolated installer" }
    $installer = [scriptblock]::Create($source)
    $archives = [Collections.Generic.List[string]]::new()
    $calls = [Collections.Generic.List[string]]::new()
    function Invoke-TestService($action) {
        $calls.Add($action)
        $script:LASTEXITCODE = [int]($scenario -eq $action)
    }
    function Invoke-RestMethod { "loc=US" }
    function Invoke-WebRequest {
        param($Uri, $OutFile, [switch]$UseBasicParsing, $ErrorAction)
        if (!$OutFile) { return '[{"tag_name":"v2.12.2"}]' }
        if (!(Split-Path (Split-Path $OutFile) | Where-Object { $_ -eq $root }) -or $archives.Contains($OutFile)) {
            throw "Unexpected or reused archive path"
        }
        $archives.Add($OutFile)
        if ($scenario -eq "download") { throw "Download interrupted" }
        if ($scenario -eq "corrupt") { Set-Content $OutFile "invalid"; return }
        $payload = Join-Path (Split-Path $OutFile) "payload"
        New-Item -ItemType Directory -Path $payload | Out-Null
        $name = if ($scenario -eq "missing") { "other.txt" } else { "nezha-agent.exe" }
        $content = if ($scenario -eq "empty") { "" } else { "new" }
        [IO.File]::WriteAllText((Join-Path $payload $name), $content)
        Compress-Archive -LiteralPath (Join-Path $payload $name) -DestinationPath $OutFile
    }
    foreach ($scenario in @("download", "corrupt", "missing", "empty", "uninstall", "install", "upgrade", "fresh")) {
        Set-Content $existing "old"
        if ($scenario -eq "fresh") { Remove-Item $existing }
        $calls.Clear()
        $failed = $false
        try { & $installer | Out-Null } catch { $failed = $true; Write-Host $_ }
        if ($failed -ne ($scenario -notin @("fresh", "upgrade"))) { throw "Unexpected result for $scenario" }
        $expectedCalls = switch ($scenario) {
            "uninstall" { "uninstall" }
            "install" { "uninstall,install" }
            "upgrade" { "uninstall,install" }
            "fresh" { "install" }
            default { "" }
        }
        if (($calls -join ",") -ne $expectedCalls) { throw "Incorrect service calls for $scenario" }
        $expected = if ($calls.Contains("install")) { "new" } else { "old" }
        if ((Get-Content $existing) -ne $expected) { throw "Incorrect binary for $scenario" }
        if (Get-ChildItem -LiteralPath $root -Filter "nezha-agent-*") { throw "Installation files leaked" }
        foreach ($path in @($config, $unrelated, $otherArchive)) {
            if ((Get-Content -LiteralPath $path) -ne "keep") { throw "Unrelated file changed" }
        }
    }
    if ($archives.Count -ne 8) { throw "Did not exercise every download" }
    Write-Host "All isolated installer scenarios passed"
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
