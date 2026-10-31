# The graphics step's Edge (ADR-0114): a fresh profile on probe.html, then edge://gpu, read over the DevTools Protocol:
# SystemInfo.getInfo on the browser target, the page's result and edge://gpu's text. Writes edge.json.
param(
    [string]$Folder = 'C:\Users\Public\osmates-graphics',
    [int]$Seconds = 60
)
$ErrorActionPreference = 'Stop'
. (Join-Path $Folder 'cdp.ps1')
$out = Join-Path $Folder 'edge.json'
$state = [ordered]@{}
try {
    $edge = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe').'(default)'
    $state.edge = $edge
    $state.edgeFileVersion = (Get-Item $edge).VersionInfo.ProductVersion
    $port = Get-FreePort
    $state.port = $port
    $profile = Join-Path $env:LOCALAPPDATA ('osmates-edge-probe-' + [guid]::NewGuid().ToString('N'))
    $page = ([Uri](Join-Path $Folder 'probe.html')).AbsoluteUri
    $arguments = @("--remote-debugging-port=$port", "--user-data-dir=`"$profile`"", '--no-first-run',
        '--no-default-browser-check', '--window-position=50,330', '--window-size=900,700', $page)
    Start-Process -FilePath $edge -ArgumentList $arguments | Out-Null
    $deadline = (Get-Date).AddSeconds($Seconds)
    $version = $null
    while ($null -eq $version -and (Get-Date) -lt $deadline) {
        try { $version = Get-DevToolsJson $port '/json/version' } catch { Start-Sleep -Milliseconds 500 }
    }
    if ($null -eq $version) { throw 'DevTools did not answer' }
    $state.browserVersion = $version.Browser
    $browser = $version.webSocketDebuggerUrl
    $state.browser = Invoke-Cdp $browser 'SystemInfo.getInfo'
    function Find-Page([string]$Pattern) {
        Get-DevToolsJson $port '/json/list' | Where-Object { $_.type -eq 'page' -and $_.url -like $Pattern } |
            Select-Object -First 1
    }
    function Get-Value([string]$Pattern, [string]$Expression) {
        $page = Find-Page $Pattern
        if ($null -eq $page) { return $null }
        $answer = Invoke-Cdp $page.webSocketDebuggerUrl 'Runtime.evaluate' (Compress-Json @{ expression = $Expression; returnByValue = $true })
        try { ($answer | ConvertFrom-Json).result.result.value } catch { "unread: $answer" }
    }
    # A navigation can move the page to another renderer, which is a new target: each read looks it up again.
    while (-not $state.Contains('page') -and (Get-Date) -lt $deadline) {
        $value = Get-Value 'file:*' 'document.title'
        $state.lastTitle = $value
        if ($value -like 'done *') { $state.page = $value.Substring(5) } else { Start-Sleep -Milliseconds 500 }
    }
    $page = Find-Page 'file:*'
    if ($null -ne $page) { Invoke-Cdp $page.webSocketDebuggerUrl 'Page.navigate' (Compress-Json @{ url = 'edge://gpu' }) | Out-Null }
    $text = "(function(){var v=document.querySelector('info-view');if(v&&v.shadowRoot){return Array.from(v.shadowRoot.children).map(function(e){return e.innerText||e.textContent}).join('\n').substring(0,30000)}return (document.body.innerText||'').substring(0,30000)})()"
    $gpuDeadline = (Get-Date).AddSeconds(30)
    while (-not $state.Contains('gpuPage') -and (Get-Date) -lt $gpuDeadline) {
        Start-Sleep -Seconds 2
        $value = Get-Value 'edge://gpu*' $text
        if ($value -and $value.Length -gt 200) { $state.gpuPage = $value } else { $state.gpuLast = $value }
    }
    Invoke-Cdp $browser 'Browser.close' | Out-Null
} catch {
    $state.error = "$_"
}
$state | ConvertTo-Json -Depth 4 | Set-Content -Path $out -Encoding UTF8
Get-Content -Raw $out
