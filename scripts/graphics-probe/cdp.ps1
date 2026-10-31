# The DevTools Protocol for the graphics step's browsers (ADR-0114): a free loopback port, a GET of DevTools' JSON,
# and one call on a target's WebSocket.
function Get-FreePort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $listener.Stop()
    $port
}

function Compress-Json($Value) { $Value | ConvertTo-Json -Compress -Depth 4 }

function Get-DevToolsJson([int]$Port, [string]$Path) {
    $client = New-Object System.Net.WebClient
    try { $client.DownloadString("http://127.0.0.1:$Port$Path") | ConvertFrom-Json } finally { $client.Dispose() }
}

function Invoke-Cdp([string]$Url, [string]$Method, [string]$Params = '{}', [int]$Seconds = 20) {
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $none = [System.Threading.CancellationToken]::None
    try {
        if (-not $ws.ConnectAsync([Uri]$Url, $none).Wait($Seconds * 1000)) { return 'connect timed out' }
        $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"id":1,"method":"' + $Method + '","params":' + $Params + '}')
        $segment = New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $bytes)
        if (-not $ws.SendAsync($segment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $none).Wait($Seconds * 1000)) {
            return 'send timed out'
        }
        $buffer = New-Object byte[] 1048576
        $message = New-Object System.IO.MemoryStream
        $deadline = (Get-Date).AddSeconds($Seconds)
        while ((Get-Date) -lt $deadline) {
            $receive = $ws.ReceiveAsync((New-Object 'System.ArraySegment[byte]' -ArgumentList @(, $buffer)), $none)
            if (-not $receive.Wait($Seconds * 1000)) { return 'receive timed out' }
            $message.Write($buffer, 0, $receive.Result.Count)
            if ($receive.Result.EndOfMessage) {
                $text = [System.Text.Encoding]::UTF8.GetString($message.ToArray())
                $message.SetLength(0)
                if ($text -match '"id":1[,}]') { return $text }
            }
        }
        'no answer'
    } catch {
        "error $_"
    } finally {
        $ws.Dispose()
    }
}
