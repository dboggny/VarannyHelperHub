#Requires -Version 7.0
<#
.SYNOPSIS
    Varanny Helper Hub - local web UI to start/stop varanny.exe and
    edit varanny.json without dealing with JSON brackets.

.DESCRIPTION
    Uses a raw TcpListener (NOT System.Net.HttpListener) so it does
    not depend on http.sys, urlacl reservations, or netsh http.
    No admin needed for daily use. Run Setup.ps1 once to grant
    Modify on varanny.json and open the firewall for port 5000.

.NOTES
    Avoids the PowerShell hashtable-key-shadows-property bug:
      - Form field is renamed 'modem_count' (NOT 'count') so it cannot
        shadow Hashtable.Count.
      - All hashtable size queries use .Keys.Count, never .Count.
      - All array iteration uses foreach with explicit counter,
        never `for ($i; $i -lt $arr.Count; ...)`.
#>

# =============================================================
#  CONFIGURATION
# =============================================================
$Script:VarannyJson = 'C:\Program Files\varanny-windows-amd64\varanny.json'
$Script:VarannyExe  = 'C:\Program Files\varanny-windows-amd64\varanny.exe'
$Script:Port        = 5000
$Script:Listener    = $null


# =============================================================
#  JSON LOAD / SAVE
# =============================================================
function Load-Config {
    if (-not (Test-Path -LiteralPath $Script:VarannyJson)) {
        throw "varanny.json not found at $Script:VarannyJson"
    }
    $raw = Get-Content -LiteralPath $Script:VarannyJson -Raw -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{ Modems = @() }
    }
    $obj = $raw | ConvertFrom-Json -ErrorAction Stop

    $hasModems = $obj.PSObject.Properties.Name -contains 'Modems'
    if (-not $hasModems -or $null -eq $obj.Modems) {
        $obj | Add-Member -NotePropertyName Modems -NotePropertyValue @() -Force
    } elseif ($obj.Modems -isnot [System.Array]) {
        $obj.Modems = @($obj.Modems)
    }
    return $obj
}

function Save-Config {
    param([Parameter(Mandatory)]$Config)
    if ($Config.Modems -isnot [System.Array]) {
        $Config.Modems = @($Config.Modems)
    }
    $json = $Config | ConvertTo-Json -Depth 20
    Set-Content -LiteralPath $Script:VarannyJson -Value $json -Encoding utf8NoBOM -ErrorAction Stop
}


# =============================================================
#  VARANNY PROCESS CONTROL
# =============================================================
function Get-VarannyStatus {
    $proc = Get-Process -Name 'varanny' -ErrorAction SilentlyContinue | Select-Object -First 1
    return [pscustomobject]@{
        Running = [bool]$proc
        Pid     = if ($proc) { $proc.Id } else { $null }
    }
}

function Start-Varanny {
    if ((Get-VarannyStatus).Running) { return }
    if (-not (Test-Path -LiteralPath $Script:VarannyExe)) {
        throw "varanny.exe not found at $Script:VarannyExe"
    }
    $workDir = Split-Path -Parent $Script:VarannyExe
    Start-Process -FilePath $Script:VarannyExe -WorkingDirectory $workDir -WindowStyle Minimized
}

function Stop-Varanny {
    Get-Process -Name 'varanny' -ErrorAction SilentlyContinue |
        Stop-Process -Force -ErrorAction SilentlyContinue
}


# =============================================================
#  HTTP REQUEST PARSING
# =============================================================
function Read-HttpRequest {
    param([System.Net.Sockets.NetworkStream]$Stream)

    $headerBytes = [System.Collections.Generic.List[byte]]::new()
    $buf = [byte[]]::new(1)
    while ($true) {
        $n = $Stream.Read($buf, 0, 1)
        if ($n -eq 0) { return $null }
        $headerBytes.Add($buf[0])
        $c = $headerBytes.Count
        if ($c -ge 4 -and
            $headerBytes[$c - 4] -eq 13 -and $headerBytes[$c - 3] -eq 10 -and
            $headerBytes[$c - 2] -eq 13 -and $headerBytes[$c - 1] -eq 10) {
            break
        }
        if ($c -gt 16384) { return $null }
    }

    $headerText = [System.Text.Encoding]::ASCII.GetString($headerBytes.ToArray())
    $lines = $headerText -split "`r`n"
    if ($lines.Count -lt 1 -or [string]::IsNullOrWhiteSpace($lines[0])) { return $null }

    $parts = $lines[0] -split ' '
    if ($parts.Count -lt 2) { return $null }
    $method = $parts[0]
    $path   = $parts[1]

    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ([string]::IsNullOrEmpty($line)) { break }
        $idx = $line.IndexOf(':')
        if ($idx -gt 0) {
            $headers[$line.Substring(0, $idx).Trim().ToLower()] = $line.Substring($idx + 1).Trim()
        }
    }

    $body = ''
    if ($headers.ContainsKey('content-length')) {
        $len = 0
        [void][int]::TryParse($headers['content-length'], [ref]$len)
        if ($len -gt 0 -and $len -lt 1048576) {
            $bodyBuf = [byte[]]::new($len)
            $read = 0
            while ($read -lt $len) {
                $r = $Stream.Read($bodyBuf, $read, $len - $read)
                if ($r -eq 0) { break }
                $read += $r
            }
            $body = [System.Text.Encoding]::UTF8.GetString($bodyBuf, 0, $read)
        }
    }

    if ($method -eq 'POST' -and $body) {
        Write-Host "  --- RAW BODY (length $($body.Length)) ---" -ForegroundColor Magenta
        Write-Host "  $body" -ForegroundColor Magenta
    }

    return [pscustomobject]@{
        Method  = $method
        Path    = $path
        Headers = $headers
        Body    = $body
    }
}

function Write-HttpResponse {
    param(
        [System.Net.Sockets.NetworkStream]$Stream,
        [int]$Status = 200,
        [string]$Body = '',
        [string]$ContentType = 'text/html; charset=utf-8',
        [hashtable]$ExtraHeaders = @{}
    )
    $statusText = switch ($Status) {
        200 { 'OK' }
        302 { 'Found' }
        400 { 'Bad Request' }
        404 { 'Not Found' }
        500 { 'Internal Server Error' }
        default { 'OK' }
    }
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("HTTP/1.1 $Status $statusText`r`n")
    [void]$sb.Append("Content-Type: $ContentType`r`n")
    [void]$sb.Append("Content-Length: $($bodyBytes.Length)`r`n")
    [void]$sb.Append("Connection: close`r`n")
    [void]$sb.Append("Cache-Control: no-store`r`n")
    foreach ($k in $ExtraHeaders.Keys) {
        [void]$sb.Append("$k`: $($ExtraHeaders[$k])`r`n")
    }
    [void]$sb.Append("`r`n")

    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())
    $Stream.Write($headBytes, 0, $headBytes.Length)
    if ($bodyBytes.Length -gt 0) {
        $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
    }
    $Stream.Flush()
}

function Write-Redirect {
    param([System.Net.Sockets.NetworkStream]$Stream, [string]$Location)
    Write-HttpResponse -Stream $Stream -Status 302 -Body '' -ExtraHeaders @{ Location = $Location }
}


# =============================================================
#  FORM BODY PARSING
# =============================================================
function HtmlEncode { param([string]$s) [System.Net.WebUtility]::HtmlEncode($s) }
function UrlDecode  { param([string]$s) [System.Net.WebUtility]::UrlDecode($s)  }

function Parse-FormBody {
    param([string]$Body)
    $result = @{}
    if ([string]::IsNullOrWhiteSpace($Body)) { return ,$result }
    foreach ($pair in $Body.Split('&')) {
        if ([string]::IsNullOrWhiteSpace($pair)) { continue }
        $idx = $pair.IndexOf('=')
        if ($idx -lt 0) {
            $key = UrlDecode $pair
            $val = ''
        } else {
            $key = UrlDecode $pair.Substring(0, $idx)
            $rawVal = $pair.Substring($idx + 1).Replace('+', ' ')
            $val = UrlDecode $rawVal
        }
        $result[$key] = $val
    }
    # Return wrapped in single-item array so caller doesn't accidentally enumerate
    return ,$result
}


# =============================================================
#  MODEM BUILD / VALIDATE
#  - Uses .Keys.Count, never .Count, on hashtables.
#  - Reads form-count key (renamed to avoid Count-shadowing).
# =============================================================
function Build-ModemsFromForm {
    param($Form)

    # Use Keys.Count, NOT .Count, to avoid the hashtable-key-shadow bug
    $totalKeys = ($Form.Keys | Measure-Object).Count

    $count = 0
    [void][int]::TryParse(([string]$Form['modem_count']), [ref]$count)

    Write-Host "  --- PARSED FORM ($totalKeys keys, modem_count=$count) ---" -ForegroundColor Yellow
    foreach ($k in ($Form.Keys | Sort-Object)) {
        $v = $Form[$k]
        Write-Host "    [$k] = '$v'" -ForegroundColor Yellow
    }

    $list = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $count; $i++) {
        $rawName   = [string]$Form["m${i}_name"]
        $rawType   = [string]$Form["m${i}_type"]
        $rawCmd    = [string]$Form["m${i}_cmd"]
        $rawConfig = [string]$Form["m${i}_config"]
        $rawPort   = [string]$Form["m${i}_port"]

        # CAT (rig control) fields
        $catPort    = [string]$Form["m${i}_cat_port"]
        $catDialect = [string]$Form["m${i}_cat_dialect"]
        $catCmd     = [string]$Form["m${i}_cat_cmd"]
        $catArgs    = [string]$Form["m${i}_cat_args"]

        Write-Host "    modem[$i]: name='$rawName' type='$rawType' cmd='$rawCmd' config='$rawConfig' port='$rawPort'" -ForegroundColor Cyan
        if ($catCmd) {
            Write-Host "      CAT: port='$catPort' dialect='$catDialect' cmd='$catCmd' args='$catArgs'" -ForegroundColor Cyan
        }

        $portInt = 0
        $portVal = if ([int]::TryParse($rawPort, [ref]$portInt)) { $portInt } else { $rawPort }

        # Build ordered hashtable so we can conditionally add CatCtrl
        $mHash = [ordered]@{
            Name   = $rawName
            Type   = $rawType
            Cmd    = $rawCmd
            Config = $rawConfig
            Port   = $portVal
        }

        # Only attach CatCtrl if user filled in the rigctld Cmd path.
        # Blank Cmd = no rig control for this modem; omit CatCtrl entirely.
        if (-not [string]::IsNullOrWhiteSpace($catCmd)) {
            $catPortInt = 4532
            [void][int]::TryParse($catPort, [ref]$catPortInt)
            $dialectVal = if ([string]::IsNullOrWhiteSpace($catDialect)) { 'hamlib' } else { $catDialect }
            $mHash['CatCtrl'] = [pscustomobject][ordered]@{
                Port    = $catPortInt
                Dialect = $dialectVal
                Cmd     = $catCmd
                Args    = $catArgs
            }
        }

        $m = [pscustomobject]$mHash
        [void]$list.Add($m)
    }
    Write-Host "  --- BUILT $($list.Count) MODEMS ---" -ForegroundColor Cyan

    # Return as single-item array to prevent pipeline enumeration
    return ,$list.ToArray()
}

function Validate-Modems {
    param($Modems)
    # Port duplicates are LEGAL: VARA FM modems all use 8300, VARA HF all use 8400.
    # Only one modem runs at a time, so they can't actually collide.
    $errors = New-Object System.Collections.ArrayList
    $names = @{}
    $i = -1
    foreach ($m in $Modems) {
        $i++
        $label = "Modem #$($i + 1)"
        if ([string]::IsNullOrWhiteSpace($m.Name))   { [void]$errors.Add("$label`: Name is required.") }
        if ([string]::IsNullOrWhiteSpace($m.Cmd))    { [void]$errors.Add("$label`: Cmd is required.") }
        if ([string]::IsNullOrWhiteSpace($m.Config)) { [void]$errors.Add("$label`: Config is required.") }
        if (-not ($m.Port -is [int]) -or [int]$m.Port -le 0) {
            [void]$errors.Add("$label`: Port must be a positive number.")
        }
        if ($m.Name) {
            $k = $m.Name.ToLower()
            if ($names.ContainsKey($k)) {
                [void]$errors.Add("$label`: Name '$($m.Name)' duplicates Modem #$($names[$k] + 1).")
            } else { $names[$k] = $i }
        }
        # Validate CatCtrl only if user opted into rig control (CatCtrl exists)
        if ($m.PSObject.Properties.Name -contains 'CatCtrl' -and $null -ne $m.CatCtrl) {
            $cat = $m.CatCtrl
            if (-not ($cat.Port -is [int]) -or [int]$cat.Port -le 0) {
                [void]$errors.Add("$label`: CAT Port must be a positive number.")
            }
            if ([string]::IsNullOrWhiteSpace($cat.Cmd)) {
                [void]$errors.Add("$label`: CAT Cmd (rigctld path) is required when CAT is enabled.")
            }
        }
    }
    return ,$errors.ToArray()
}


# =============================================================
#  HTML RENDERING
#  - foreach with explicit counter (no for-with-Count).
#  - StringBuilder for HTML so we never depend on capturing
#    for-loop pipeline output.
# =============================================================
function Get-PageChrome {
    param([string]$Title, [string]$InnerHtml)
    @"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$(HtmlEncode $Title) - Varanny Helper Hub</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; max-width: 720px; margin: 0 auto; padding: 16px; color: #1a1a1a; background: #fafafa; }
  h1 { margin-top: 0; }
  h2 { margin-top: 24px; }
  .card { border: 1px solid #d0d0d0; border-radius: 8px; padding: 16px; margin: 12px 0; background: #fff; }
  .running { color: #0a7a0a; font-weight: 600; }
  .stopped { color: #888; }
  .err { background: #fde6e6; color: #a00; padding: 12px; border-radius: 6px; border: 1px solid #f4b4b4; margin: 12px 0; white-space: pre-wrap; }
  .ok { background: #e6f7e6; color: #0a5a0a; padding: 12px; border-radius: 6px; border: 1px solid #b4dcb4; margin: 12px 0; }
  .row { display: flex; gap: 12px; margin: 8px 0; align-items: center; }
  .row label { flex: 0 0 80px; font-weight: 600; }
  .row input { flex: 1; padding: 8px; border: 1px solid #c0c0c0; border-radius: 4px; font-size: 16px; }
  .cat-section { margin-top: 12px; padding-top: 10px; border-top: 1px dashed #c0c0c0; }
  .cat-header { font-weight: 600; margin-bottom: 6px; color: #444; }
  button, .btn { font-size: 16px; padding: 10px 16px; border: 1px solid #888; background: #fff; border-radius: 6px; cursor: pointer; text-decoration: none; color: #1a1a1a; display: inline-block; }
  button:hover, .btn:hover { background: #f0f0f0; }
  button.primary { background: #0a5acc; color: #fff; border-color: #0a5acc; }
  button.primary:hover { background: #084aa8; }
  button.danger { background: #fde6e6; color: #a00; border-color: #f4b4b4; }
  .toolbar { display: flex; gap: 8px; flex-wrap: wrap; margin: 12px 0; }
  a { color: #0a5acc; }
  .muted { color: #888; font-size: 0.9em; }
</style>
</head>
<body>
$InnerHtml
</body>
</html>
"@
}

function Get-StatusPage {
    param([string]$Notice = '', [string]$ErrorMsg = '')

    $status = Get-VarannyStatus

    try {
        $cfg = Load-Config
        $modems = @($cfg.Modems)
        $loadErr = $null
    } catch {
        $modems = @()
        $loadErr = $_.Exception.Message
    }

    $statusBlock = if ($status.Running) {
        "<p><span class='running'>RUNNING</span> (PID $($status.Pid))</p>
         <form method='POST' action='/stop' style='display:inline'><button class='danger'>Stop varanny</button></form>"
    } else {
        "<p><span class='stopped'>Stopped</span></p>
         <form method='POST' action='/start' style='display:inline'><button class='primary'>Start varanny</button></form>"
    }

    $editLink = if ($status.Running) {
        "<p class='muted'>Stop varanny to edit varanny.json.</p>"
    } else {
        "<p><a class='btn' href='/edit'>Edit varanny.json</a></p>"
    }

    $modemSb = [System.Text.StringBuilder]::new()
    if ($loadErr) {
        [void]$modemSb.Append("<div class='err'>$(HtmlEncode $loadErr)</div>")
    } elseif ($modems.Length -eq 0) {
        [void]$modemSb.Append("<p class='muted'>No modems configured. Click Edit to add one.</p>")
    } else {
        foreach ($m in $modems) {
            $name = if ($m.Name) { $m.Name } else { '(no name)' }
            $type = if ($m.Type) { $m.Type } else { '' }
            $port = if ($m.Port) { [string]$m.Port } else { '' }
            [void]$modemSb.Append("<div class='card'><b>$(HtmlEncode $name)</b> &nbsp; <span class='muted'>type=$(HtmlEncode $type) port=$(HtmlEncode $port)</span></div>`n")
        }
    }

    $noticeHtml = if ($Notice)   { "<div class='ok'>$(HtmlEncode $Notice)</div>" } else { '' }
    $errorHtml  = if ($ErrorMsg) { "<div class='err'>$(HtmlEncode $ErrorMsg)</div>" } else { '' }

    $inner = @"
<h1>Varanny Helper Hub</h1>
$noticeHtml
$errorHtml
<div class='card'>
  <h2 style='margin-top:0'>Status</h2>
  $statusBlock
  $editLink
</div>
<h2>Modems</h2>
$($modemSb.ToString())
<p class='muted'>Config file: $(HtmlEncode $Script:VarannyJson)</p>
"@
    Get-PageChrome -Title 'Status' -InnerHtml $inner
}

function Get-EditPage {
    param($Modems, [string]$ErrorMsg = '')

    # Normalize $Modems to an array we can foreach over safely.
    # Use .Length (Object[] property) NOT .Count (which can be shadowed).
    $modemArray = @($Modems)
    Write-Host "  --- RENDERING EDIT PAGE ($($modemArray.Length) modems) ---" -ForegroundColor Green

    $cardSb = [System.Text.StringBuilder]::new()
    $idx = -1
    foreach ($m in $modemArray) {
        $idx++
        $name   = HtmlEncode ([string]$m.Name)
        $type   = HtmlEncode ([string]$m.Type)
        $cmd    = HtmlEncode ([string]$m.Cmd)
        $config = HtmlEncode ([string]$m.Config)
        $port   = HtmlEncode ([string]$m.Port)
        $label  = if ($m.Name) { HtmlEncode ([string]$m.Name) } else { '(new)' }

        # CAT fields — pre-populate from existing CatCtrl, defaults otherwise
        $hasCat = ($m.PSObject.Properties.Name -contains 'CatCtrl') -and ($null -ne $m.CatCtrl)
        if ($hasCat) {
            $catPort    = HtmlEncode ([string]$m.CatCtrl.Port)
            $catDialect = HtmlEncode ([string]$m.CatCtrl.Dialect)
            $catCmd     = HtmlEncode ([string]$m.CatCtrl.Cmd)
            $catArgs    = HtmlEncode ([string]$m.CatCtrl.Args)
        } else {
            $catPort    = '4532'
            $catDialect = 'hamlib'
            $catCmd     = ''
            $catArgs    = ''
        }

        Write-Host "    render modem[$idx]: name='$([string]$m.Name)' type='$([string]$m.Type)' hasCat=$hasCat" -ForegroundColor Green

        [void]$cardSb.Append(@"
<fieldset class='card'>
  <legend><b>Modem #$($idx + 1): $label</b></legend>
  <div class='row'><label>Name</label><input name='m${idx}_name' value='$name' /></div>
  <div class='row'><label>Type</label><input name='m${idx}_type' value='$type' /></div>
  <div class='row'><label>Cmd</label><input name='m${idx}_cmd' value='$cmd' /></div>
  <div class='row'><label>Config</label><input name='m${idx}_config' value='$config' /></div>
  <div class='row'><label>Port</label><input name='m${idx}_port' value='$port' /></div>
  <div class='cat-section'>
    <div class='cat-header'>CAT / Rig Control <span class='muted'>(leave Cmd blank to disable)</span></div>
    <div class='row'><label>CAT Port</label><input name='m${idx}_cat_port' value='$catPort' /></div>
    <div class='row'><label>Dialect</label><input name='m${idx}_cat_dialect' value='$catDialect' /></div>
    <div class='row'><label>CAT Cmd</label><input name='m${idx}_cat_cmd' value='$catCmd' placeholder='C:\Program Files (x86)\Hamlib\bin\rigctld.exe' /></div>
    <div class='row'><label>CAT Args</label><input name='m${idx}_cat_args' value='$catArgs' placeholder='-m 311 -r COM5 -s 19200' /></div>
  </div>
  <div style='text-align:right'>
    <button type='submit' name='action' value='delete_$idx' class='danger'>Delete this modem</button>
  </div>
</fieldset>
"@)
    }

    $errorHtml = if ($ErrorMsg) { "<div class='err'>$(HtmlEncode $ErrorMsg)</div>" } else { '' }

    $inner = @"
<h1>Edit varanny.json</h1>
<p><a href='/'>&larr; Cancel and return to status (discards all unsaved changes)</a></p>
$errorHtml
<form method='POST' action='/edit'>
  <input type='hidden' name='modem_count' value='$($modemArray.Length)' />
  $($cardSb.ToString())
  <div class='toolbar'>
    <button type='submit' name='action' value='add'>+ Add Modem</button>
    <button type='submit' name='action' value='save' class='primary'>Save Changes</button>
  </div>
</form>
"@
    Get-PageChrome -Title 'Edit' -InnerHtml $inner
}


# =============================================================
#  ROUTE HANDLERS
# =============================================================
function Handle-Request {
    param($Req, [System.Net.Sockets.NetworkStream]$Stream)

    $method = $Req.Method
    $path = ($Req.Path -split '\?')[0]

    try {
        if ($method -eq 'GET' -and $path -eq '/') {
            Write-HttpResponse -Stream $Stream -Body (Get-StatusPage)
            return
        }

        if ($method -eq 'POST' -and $path -eq '/start') {
            try { Start-Varanny; Write-Redirect -Stream $Stream -Location '/' }
            catch { Write-HttpResponse -Stream $Stream -Status 500 -Body (Get-StatusPage -ErrorMsg $_.Exception.Message) }
            return
        }

        if ($method -eq 'POST' -and $path -eq '/stop') {
            try { Stop-Varanny; Write-Redirect -Stream $Stream -Location '/' }
            catch { Write-HttpResponse -Stream $Stream -Status 500 -Body (Get-StatusPage -ErrorMsg $_.Exception.Message) }
            return
        }

        if ($method -eq 'GET' -and $path -eq '/edit') {
            if ((Get-VarannyStatus).Running) {
                Write-Redirect -Stream $Stream -Location '/'
                return
            }
            try {
                $cfg = Load-Config
                $modems = @($cfg.Modems)
                Write-HttpResponse -Stream $Stream -Body (Get-EditPage -Modems $modems)
            } catch {
                Write-HttpResponse -Stream $Stream -Status 500 -Body (Get-StatusPage -ErrorMsg $_.Exception.Message)
            }
            return
        }

        if ($method -eq 'POST' -and $path -eq '/edit') {
            if ((Get-VarannyStatus).Running) {
                Write-Redirect -Stream $Stream -Location '/'
                return
            }
            $form = Parse-FormBody $Req.Body
            $modemsResult = Build-ModemsFromForm -Form $form
            $modems = @($modemsResult)
            $action = [string]$form['action']

            Write-Host "  ACTION: $action, MODEMS BEFORE: $($modems.Length)" -ForegroundColor Green

            if ($action -eq 'add') {
                $modems = $modems + ([pscustomobject]@{
                    Name = ''; Type = 'fm'; Cmd = ''; Config = ''; Port = 0
                })
                Write-Host "  MODEMS AFTER ADD: $($modems.Length)" -ForegroundColor Green
                Write-HttpResponse -Stream $Stream -Body (Get-EditPage -Modems $modems)
                return
            }

            if ($action -like 'delete_*') {
                $delIdx = -1
                [void][int]::TryParse(($action.Substring(7)), [ref]$delIdx)
                if ($delIdx -ge 0 -and $delIdx -lt $modems.Length) {
                    $kept = New-Object System.Collections.ArrayList
                    $j = -1
                    foreach ($mm in $modems) {
                        $j++
                        if ($j -ne $delIdx) { [void]$kept.Add($mm) }
                    }
                    $modems = $kept.ToArray()
                }
                Write-Host "  MODEMS AFTER DELETE: $($modems.Length)" -ForegroundColor Green
                Write-HttpResponse -Stream $Stream -Body (Get-EditPage -Modems $modems)
                return
            }

            if ($action -eq 'save') {
                $errors = Validate-Modems -Modems $modems
                if (@($errors).Length -gt 0) {
                    Write-HttpResponse -Stream $Stream -Body (Get-EditPage -Modems $modems -ErrorMsg (@($errors) -join "`n"))
                    return
                }
                try {
                    $cfg = Load-Config
                    $cfg.Modems = $modems
                    Save-Config -Config $cfg
                    Write-Redirect -Stream $Stream -Location '/'
                } catch {
                    Write-HttpResponse -Stream $Stream -Body (Get-EditPage -Modems $modems -ErrorMsg "Save failed: $($_.Exception.Message)")
                }
                return
            }

            Write-HttpResponse -Stream $Stream -Body (Get-EditPage -Modems $modems)
            return
        }

        Write-HttpResponse -Stream $Stream -Status 404 -Body (Get-PageChrome -Title '404' -InnerHtml "<h1>404 Not Found</h1><p><a href='/'>Home</a></p>")
    } catch {
        $msg = "Server error: $($_.Exception.Message)`n`n$($_.ScriptStackTrace)"
        try {
            Write-HttpResponse -Stream $Stream -Status 500 -Body (Get-PageChrome -Title 'Error' -InnerHtml "<h1>500 Server Error</h1><pre>$(HtmlEncode $msg)</pre><p><a href='/'>Home</a></p>")
        } catch {}
    }
}


# =============================================================
#  TCP SERVER MAIN LOOP
# =============================================================
function Start-WebServer {
    Write-Host ''
    Write-Host '===========================================' -ForegroundColor Cyan
    Write-Host ' Varanny Helper Hub' -ForegroundColor Cyan
    Write-Host '===========================================' -ForegroundColor Cyan
    Write-Host " Local:   http://localhost:$Script:Port"
    try {
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } |
            ForEach-Object { Write-Host " Network: http://$($_.IPAddress):$Script:Port" }
    } catch {}
    Write-Host " Config:  $Script:VarannyJson"
    Write-Host ''
    Write-Host ' Press Ctrl+C or close this window to stop.' -ForegroundColor Yellow
    Write-Host ''

    $Script:Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Any, $Script:Port)
    try {
        $Script:Listener.Start()
    } catch {
        Write-Host ''
        Write-Host "ERROR: Could not start listener on port $Script:Port." -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
        Read-Host 'Press Enter to close'
        return
    }

    try {
        while ($true) {
            $client = $Script:Listener.AcceptTcpClient()
            try {
                $client.NoDelay = $true
                $client.ReceiveTimeout = 15000
                $client.SendTimeout    = 15000
                $stream = $client.GetStream()
                $req = Read-HttpRequest -Stream $stream
                if ($req) {
                    Write-Host "$(Get-Date -Format 'HH:mm:ss')  $($req.Method) $($req.Path)" -ForegroundColor DarkGray
                    Handle-Request -Req $req -Stream $stream
                }
            } catch {
                Write-Host "Request error: $($_.Exception.Message)" -ForegroundColor Red
            } finally {
                try { $client.Close() } catch {}
            }
        }
    } finally {
        try { if ($Script:Listener) { $Script:Listener.Stop() } } catch {}
        Write-Host ''
        Write-Host 'Listener stopped.' -ForegroundColor Yellow
    }
}

[Console]::TreatControlCAsInput = $false
Start-WebServer
