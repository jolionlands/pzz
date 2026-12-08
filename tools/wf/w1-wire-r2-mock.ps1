# Loopback OpenAI chat-completions mock for the w1-wire-r2 smoke run.
# Accepts -Requests connections on 127.0.0.1:-Port, logs each request line and
# the authorization / x-org headers, and answers with a canned SSE stream.
param(
    [int]$Port = 18761,
    [string]$Log = 'mock.log',
    [int]$Requests = 2
)
$ErrorActionPreference = 'Stop'
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
$listener.Start()
try {
    for ($i = 0; $i -lt $Requests; $i++) {
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $buf = New-Object byte[] 65536
            $sb = New-Object System.Text.StringBuilder
            $need = -1
            while ($true) {
                $n = $stream.Read($buf, 0, $buf.Length)
                if ($n -le 0) { break }
                [void]$sb.Append([System.Text.Encoding]::ASCII.GetString($buf, 0, $n))
                $text = $sb.ToString()
                if ($need -lt 0) {
                    $idx = $text.IndexOf("`r`n`r`n")
                    if ($idx -ge 0) {
                        $m = [regex]::Match($text.Substring(0, $idx), '(?im)^content-length:\s*(\d+)')
                        $len = 0
                        if ($m.Success) { $len = [int]$m.Groups[1].Value }
                        $need = $idx + 4 + $len
                    }
                }
                if ($need -ge 0 -and $sb.Length -ge $need) { break }
            }
            $text = $sb.ToString()
            $reqLine = $text.Split([string[]]@("`r`n"), [StringSplitOptions]::None)[0]
            $auth = [regex]::Match($text, '(?im)^authorization:\s*(.+?)\s*$').Groups[1].Value
            $org = [regex]::Match($text, '(?im)^x-org:\s*(.+?)\s*$').Groups[1].Value
            Add-Content -Path $Log -Value ('REQ ' + $reqLine + ' | auth=' + $auth + ' | x-org=' + $org)
            $body = 'data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"pong-from-mock"}}]}' + "`n`n" +
                'data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}' + "`n`n" +
                "data: [DONE]`n`n"
            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            $head = "HTTP/1.1 200 OK`r`nContent-Type: text/event-stream`r`nConnection: close`r`nContent-Length: " + $bodyBytes.Length + "`r`n`r`n"
            $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
            $stream.Write($headBytes, 0, $headBytes.Length)
            $stream.Write($bodyBytes, 0, $bodyBytes.Length)
            $stream.Flush()
        } finally {
            $client.Close()
        }
    }
} finally {
    $listener.Stop()
}
