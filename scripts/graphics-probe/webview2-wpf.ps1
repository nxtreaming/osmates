# The graphics step's WPF window (ADR-0114): a yellow rectangle beside a WebView2 on probe.html; WPF's render tier, the
# page's WebGL and WebGPU result, and SystemInfo.getInfo on the DevTools browser target. Writes webview2.json.
param(
    [string]$Folder = 'C:\Users\Public\osmates-graphics',
    [int]$Seconds = 90,
    [int]$Hold = 0
)
$ErrorActionPreference = 'Stop'
. (Join-Path $Folder 'cdp.ps1')
$sdk = Join-Path $Folder 'webview2'
$out = Join-Path $Folder 'webview2.json'
$state = [ordered]@{ arch = $env:PROCESSOR_ARCHITECTURE; is64 = [Environment]::Is64BitProcess; clr = "$($PSVersionTable.CLRVersion)" }
try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    Add-Type -Path (Join-Path $sdk 'Microsoft.Web.WebView2.Core.dll')
    Add-Type -Path (Join-Path $sdk 'Microsoft.Web.WebView2.Wpf.dll')
    [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::SetLoaderDllFolderPath($sdk)
    $port = Get-FreePort
    $state.port = $port
    $state.tier = [System.Windows.Media.RenderCapability]::Tier -shr 16

    $window = New-Object System.Windows.Window
    $window.Title = 'osmates-webview2'
    $window.WindowStartupLocation = 'Manual'
    $window.Left = 50
    $window.Top = 330
    $window.Width = 820
    $window.Height = 300
    $window.Topmost = $true
    $window.WindowStyle = 'None'
    $grid = New-Object System.Windows.Controls.Grid
    $left = New-Object System.Windows.Controls.ColumnDefinition
    $left.Width = New-Object System.Windows.GridLength -ArgumentList 260
    $grid.ColumnDefinitions.Add($left)
    $grid.ColumnDefinitions.Add((New-Object System.Windows.Controls.ColumnDefinition))
    $rectangle = New-Object System.Windows.Shapes.Rectangle
    $rectangle.Fill = [System.Windows.Media.Brushes]::Yellow
    $rectangle.Width = 240
    $rectangle.Height = 240
    [System.Windows.Controls.Grid]::SetColumn($rectangle, 0)
    $grid.Children.Add($rectangle) | Out-Null
    $view = New-Object Microsoft.Web.WebView2.Wpf.WebView2
    $properties = New-Object Microsoft.Web.WebView2.Wpf.CoreWebView2CreationProperties
    $properties.UserDataFolder = Join-Path $env:LOCALAPPDATA 'osmates-webview2-probe'
    $properties.AdditionalBrowserArguments = "--remote-debugging-port=$port"
    $view.CreationProperties = $properties
    [System.Windows.Controls.Grid]::SetColumn($view, 1)
    $grid.Children.Add($view) | Out-Null
    $window.Content = $grid
    $view.Source = [Uri](Join-Path $Folder 'probe.html')

    $started = Get-Date
    $script:pending = $null
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(500)
    $timer.Add_Tick({
        try {
            if (-not $state.Contains('tierShown')) { $state.tierShown = [System.Windows.Media.RenderCapability]::Tier -shr 16 }
            $core = $view.CoreWebView2
            if ($null -ne $core -and -not $state.Contains('runtime')) { $state.runtime = $core.Environment.BrowserVersionString }
            if ($null -ne $core -and -not $state.Contains('page')) {
                if ($null -eq $script:pending) {
                    $script:pending = $core.ExecuteScriptAsync('document.title')
                } elseif ($script:pending.IsCompleted) {
                    $title = if ($script:pending.IsFaulted) { 'faulted' } else { $script:pending.Result | ConvertFrom-Json }
                    $script:pending = $null
                    $state.lastTitle = $title
                    if ($title -like 'done *') { $state.page = $title.Substring(5) }
                }
            }
            if ($state.Contains('page') -and -not $state.Contains('browser')) {
                $version = Get-DevToolsJson $port '/json/version'
                $state.browserVersion = $version.Browser
                $state.browser = Invoke-Cdp $version.webSocketDebuggerUrl 'SystemInfo.getInfo'
            }
            $elapsed = ((Get-Date) - $started).TotalSeconds
            if (($state.Contains('browser') -and $elapsed -gt $Hold) -or $elapsed -gt $Seconds) {
                $timer.Stop()
                $window.Close()
            }
        } catch {
            $state.tickError = "$_"
        }
    })
    $timer.Start()
    $window.ShowDialog() | Out-Null
} catch {
    $state.error = "$_"
}
$state | ConvertTo-Json -Depth 4 | Set-Content -Path $out -Encoding UTF8
Get-Content -Raw $out
