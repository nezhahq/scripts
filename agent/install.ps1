# Download latest release from github
if($PSVersionTable.PSVersion.Major -lt 5){
    Write-Host "Require PS >= 5,your PSVersion:"$PSVersionTable.PSVersion.Major -BackgroundColor DarkGreen -ForegroundColor White
    Write-Host "Refer to the community article and install manually! https://nyko.me/2020/12/13/nezha-windows-client.html" -BackgroundColor DarkRed -ForegroundColor Green
    exit
}
$agentrepo = "nezhahq/agent"
#  x86 or x64 or arm64
if ([System.Environment]::Is64BitOperatingSystem) {
    if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") {
        $file = "nezha-agent_windows_arm64.zip"
    } else {
        $file = "nezha-agent_windows_amd64.zip"
    }
}
else {
    $file = "nezha-agent_windows_386.zip"
}
$agentreleases = "https://api.github.com/repos/$agentrepo/releases"
#TLS/SSL
Write-Host "Determining latest nezha release" -BackgroundColor DarkGreen -ForegroundColor White
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$agenttag = (Invoke-WebRequest -Uri $agentreleases -UseBasicParsing | ConvertFrom-Json)[0].tag_name
if ([string]::IsNullOrWhiteSpace($agenttag)) {
    $optionUrl = "https://fastly.jsdelivr.net/gh/nezhahq/agent/"
    Try {
        $response = Invoke-WebRequest -Uri $optionUrl -UseBasicParsing -TimeoutSec 10
        if ($response.StatusCode -eq 200) {
            $versiontext = $response.Content | findstr /c:"option.value"
            $version = [regex]::Match($versiontext, "@(\d+\.\d+\.\d+)").Groups[1].Value
            $agenttag = "v" + $version
        }
    } Catch {
        $optionUrl = "https://gcore.jsdelivr.net/gh/nezhahq/agent/"
        $response = Invoke-WebRequest -Uri $optionUrl -UseBasicParsing -TimeoutSec 10
        if ($response.StatusCode -eq 200) {
            $versiontext = $response.Content | findstr /c:"option.value"
            $version = [regex]::Match($versiontext, "@(\d+\.\d+\.\d+)").Groups[1].Value
            $agenttag = "v" + $version
        }
    }
}
#Region判断
$ipapi = ""
$region = "Unknown"
foreach ($url in ("https://dash.cloudflare.com/cdn-cgi/trace","https://developers.cloudflare.com/cdn-cgi/trace","https://1.0.0.1/cdn-cgi/trace")) {
    try {
        $ipapi = Invoke-RestMethod -Uri $url -TimeoutSec 5 -UseBasicParsing
        if ($ipapi -match "loc=(\w+)" ) {
            $region = $Matches[1]
            break
        }
    }
    catch {
        Write-Host "Error occurred while querying $url : $_"
    }
}
echo $ipapi
if($region -ne "CN"){
$download = "https://github.com/$agentrepo/releases/download/$agenttag/$file"
Write-Host "Location:$region,connect directly!" -BackgroundColor DarkRed -ForegroundColor Green
}else{
$download = "https://atomgit.com/naiba/nezha-agent/releases/download/$agenttag/$file"
Write-Host "Location:CN,use mirror address" -BackgroundColor DarkRed -ForegroundColor Green
}
echo $download
# Only clean up a directory that this invocation created successfully.
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("nezha-agent-" + [guid]::NewGuid().ToString("N"))
New-Item -Path $workDir -ItemType Directory -ErrorAction Stop | Out-Null
try {
    $archive = Join-Path $workDir "nezha.zip"
    $extracted = Join-Path $workDir "extracted"
    Invoke-WebRequest $download -OutFile $archive -UseBasicParsing -ErrorAction Stop
    Expand-Archive -LiteralPath $archive -DestinationPath $extracted -ErrorAction Stop
    $binary = Get-Item -LiteralPath (Join-Path $extracted "nezha-agent.exe") -ErrorAction Stop
    if ($binary.PSIsContainer -or $binary.Length -eq 0) {
        throw "Invalid Nezha Agent executable"
    }

    $installDir = "C:\nezha"
    $agentPath = Join-Path $installDir "nezha-agent.exe"
    $installLock = New-Object System.Threading.Mutex($false, "Global\NezhaAgentInstall")
    try {
        try {
            $acquired = $installLock.WaitOne(0)
        } catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if (!$acquired) { throw "Another Nezha Agent installation is running" }
        try {
            if (Test-Path -LiteralPath $agentPath -PathType Leaf) {
                & $agentPath service uninstall
                if ($LASTEXITCODE -ne 0) { throw "Failed to uninstall Nezha Agent service" }
            }
            New-Item -Path $installDir -ItemType Directory -Force -ErrorAction Stop | Out-Null
            Copy-Item -LiteralPath $binary.FullName -Destination $agentPath -Force -ErrorAction Stop
            & $agentPath service install
            if ($LASTEXITCODE -ne 0) { throw "Failed to install Nezha Agent service" }
        } finally {
            $installLock.ReleaseMutex()
        }
    } finally {
        $installLock.Dispose()
    }
} finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction Stop
}
Write-Host "Enjoy It!" -BackgroundColor DarkGreen -ForegroundColor Red
