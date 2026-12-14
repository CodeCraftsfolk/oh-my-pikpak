<#
.SYNOPSIS
Search BT/magnet video index metadata via built-in Windows PowerShell 5.1+ (zero external runtime).
Exit codes: 0 ok (even with zero hits), 2 invalid input or network/API/partial failure.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Query = '',
    [Alias('n')][int]$Top = 12,
    [int]$Pages = 2,
    [string]$Type = 'any',
    [string]$Quality = 'any',
    [double]$MinGb = 0,
    [double]$MaxGb = 0,
    [string]$Year = '',
    [switch]$Loose,
    [switch]$Adult,
    [switch]$ShowFiles,
    [switch]$Json,
    [string]$Base = '',
    [Alias('h')][switch]$Help
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
try {
    $proto = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    if ([Enum]::IsDefined([Net.SecurityProtocolType], 'Tls13')) { $proto = $proto -bor [Net.SecurityProtocolType]::Tls13 }
    [Net.ServicePointManager]::SecurityProtocol = $proto
} catch {}

$DefaultBase = if (-not [string]::IsNullOrWhiteSpace($env:BTBIRD_BASE)) { $env:BTBIRD_BASE } else { 'https://www.btbird221101.link' }
$UA = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36'
$MaxLimit = 50
$GB = 1073741824.0
$IC = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

$ReCjk = '[\u4e00-\u9fff]+'
$ReRes2160 = '(2160[pi]|4k(?!\s*(修复|修複|修複版|remaster))(?![a-z])|uhd|ultrahd)'
$ReRes1080 = '(1080[pi]|fhd|蓝光1080)'
$ReRes720 = '(720[pi]|hd720)'
$ReRes480 = '(480p|360p)'
$ReRestoration = '4k[\s._-]*(修复|修複|restor|remaster)'
$ReBadSource = '(枪版|抢先版|\bts\b|\btc\b|\bcam\b|hdts|hdtc|预告|片花|花絮|sample|访谈)'
$ReEpisodeToken = '(第\s*\d{1,3}\s*[集话話]|[Ee][Pp]?\d{1,3}(?!\d)|\bS\d{1,2}E\d{1,3}\b|\b\d{1,3}\s*[-~]\s*\d{1,3}\b|全\s*\d{1,3}\s*[集话話]|合集|季)'
$ReYear = '(19[3-9]\d|20[0-4]\d)'
$ReAdult = '(国产av|\bav\b|无码|無碼|有码|有碼|色情|情色|做爱|做愛|口交|肛交|自慰|淫|骚|騷|裸聊|censored|uncensored|jav|xxx|porn|milf|hentai|91制片|麻豆|swag|onlyfans|fc2|caribbeancom|heyzo|一本道|痴汉|癡漢|巨乳|肉便器|调教|調教|约炮|約炮)'
$ReUnsafeAdult = '(萝莉|蘿莉|幼女|未成年|小学生|初中生|儿童色情|child\s*porn|cp\b|迷奸|迷姦|强奸|強姦|强迫|強迫|偷拍|盗摄|盜攝|hidden\s*cam|revenge\s*porn|兽交|獸交|bestiality)'

function Write-Utf8Out {
    param([string]$Text)
    $b = $Utf8NoBom.GetBytes($Text + "`n")
    $s = [Console]::OpenStandardOutput()
    $s.Write($b, 0, $b.Length); $s.Flush()
}

function Write-Utf8Err {
    param([string]$Text)
    $b = $Utf8NoBom.GetBytes($Text + "`n")
    $s = [Console]::OpenStandardError()
    $s.Write($b, 0, $b.Length); $s.Flush()
}

function Write-ErrorExit {
    param([string]$Message, [string]$Code)
    if ($Json) {
        Write-Utf8Out (([ordered]@{ error = [ordered]@{ code = $Code; message = $Message }; results = @() }) | ConvertTo-Json -Depth 6)
    } else {
        Write-Utf8Err "[btsearch] $Message"
    }
    exit 2
}

function Get-Prop {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function NumVal {
    param($V)
    if ($null -eq $V) { return 0.0 }
    if ($V -is [double] -or $V -is [float] -or $V -is [int] -or $V -is [long] -or $V -is [decimal]) {
        $d = [double]$V; if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return 0.0 }; return $d
    }
    if ($V -is [string] -and -not [string]::IsNullOrWhiteSpace($V)) {
        $p = 0.0
        if ([double]::TryParse($V, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$p) -and -not ([double]::IsNaN($p) -or [double]::IsInfinity($p))) { return $p }
    }
    return 0.0
}

function Round2 { param([double]$V) ([Math]::Floor($V * 100.0 + 0.5)) / 100.0 }

function Test-ValidBaseUrl {
    param([string]$Raw)
    if ([string]::IsNullOrEmpty($Raw)) { return $null }
    foreach ($ch in $Raw.ToCharArray()) {
        if ([char]::IsWhiteSpace($ch) -or [int][char]$ch -lt 32 -or [int][char]$ch -eq 127 -or $ch -eq '\') { return $null }
    }
    if ($Raw -notmatch '^https://' -or $Raw -match '@' -or $Raw -match '\?' -or $Raw -match '#') { return $null }
    $rest = $Raw.Substring(8)
    if ($rest.EndsWith('/')) { $rest = $rest.Substring(0, $rest.Length - 1) }
    if ([string]::IsNullOrEmpty($rest) -or $rest.Contains('/') -or $Raw -match ':0[0-9]*(/|$)') { return $null }
    $uri = $null
    if (-not [System.Uri]::TryCreate($Raw, [System.UriKind]::Absolute, [ref]$uri)) { return $null }
    if ($uri.Scheme -ne 'https' -or [string]::IsNullOrEmpty($uri.Host) -or -not [string]::IsNullOrEmpty($uri.UserInfo)) { return $null }
    if (($uri.AbsolutePath -ne '/' -and $uri.AbsolutePath -ne '') -or -not [string]::IsNullOrEmpty($uri.Query) -or -not [string]::IsNullOrEmpty($uri.Fragment)) { return $null }
    if ($uri.Port -lt 1 -or $uri.Port -gt 65535) { return $null }
    return @{ BaseClean = "https://$rest"; BizId = $rest }
}

function Get-QueryTokens {
    param([string]$RawQuery, [string]$YearArg)
    $raw = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($RawQuery, '[A-Za-z0-9]+')) { $raw.Add($m.Value) }
    foreach ($m in [regex]::Matches($RawQuery, $ReCjk)) { $raw.Add($m.Value) }
    $wy = if ($null -ne $YearArg) { $YearArg } else { '' }
    $tokens = New-Object System.Collections.Generic.List[string]
    foreach ($t in $raw) {
        $low = $t.ToLowerInvariant()
        if ($wy -eq '' -and $low -match '^(19[3-9]\d|20[0-4]\d)$') { $wy = $low; continue }
        $tokens.Add($low)
    }
    if ($tokens.Count -eq 0) { foreach ($t in $raw) { $tokens.Add($t.ToLowerInvariant()) } }
    $longest = ''
    foreach ($t in $tokens) { if ($t.Length -gt $longest.Length) { $longest = $t } }
    return @{ Tokens = @($tokens); WantYear = $wy; Longest = $longest }
}

function Get-Resolution {
    param([string]$Text)
    $c = [regex]::Replace($Text, $ReRestoration, ' ', $IC)
    if ([regex]::IsMatch($c, $ReRes2160, $IC)) { return 2160 }
    if ([regex]::IsMatch($c, $ReRes1080, $IC)) { return 1080 }
    if ([regex]::IsMatch($c, $ReRes720, $IC)) { return 720 }
    if ([regex]::IsMatch($c, $ReRes480, $IC)) { return 480 }
    return 0
}

function Get-TitleMatch {
    param([string]$Name, [string[]]$Tokens)
    if ($null -eq $Tokens -or $Tokens.Length -eq 0) { return 1.0 }
    $low = $Name.ToLowerInvariant(); $hit = 0
    foreach ($t in $Tokens) {
        if ($t -match '^\d{1,2}$') { if ([regex]::IsMatch($low, '(?<!\d)' + [regex]::Escape($t) + '(?!\d)')) { $hit++ } }
        elseif ($low.Contains($t)) { $hit++ }
    }
    return $hit / [double]$Tokens.Length
}

function Test-TlsException {
    param([System.Exception]$Exception)
    $cur = $Exception
    while ($null -ne $cur) {
        if ($cur -is [System.Security.Authentication.AuthenticationException]) { return $true }
        if ($cur -is [System.Net.WebException] -and ($cur.Status -eq [System.Net.WebExceptionStatus]::TrustFailure -or $cur.Status -eq [System.Net.WebExceptionStatus]::SecureChannelFailure)) { return $true }
        if ($cur.Message -match '(SSL|TLS|certificate|secure channel|证书|安全通道)') { return $true }
        $cur = $cur.InnerException
    }
    return $false
}

function Invoke-ApiPage {
    param([string]$Words, [string]$Offset, [string]$BaseClean, [string]$BizId)
    $payload = [ordered]@{ biz_id = $BizId; limit = $MaxLimit; words = $Words }
    if (-not [string]::IsNullOrEmpty($Offset)) { $payload['offset'] = $Offset }
    $bodyBytes = $Utf8NoBom.GetBytes(($payload | ConvertTo-Json -Compress))
    $headers = @{ 'Accept' = 'application/json'; 'Origin' = $BaseClean; 'Referer' = "$BaseClean/search"; 'User-Agent' = $UA }
    $lastErr = ''

    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        try {
            $resp = Invoke-WebRequest -Uri "$BaseClean/api/search" -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $bodyBytes -TimeoutSec 25 -UseBasicParsing
            $rawText = ''
            if ($null -ne $resp.RawContentStream) {
                if ($resp.RawContentStream.CanSeek) { $resp.RawContentStream.Position = 0 }
                $sr = New-Object System.IO.StreamReader($resp.RawContentStream, $Utf8NoBom, $true)
                try { $rawText = $sr.ReadToEnd() } finally { $sr.Dispose() }
            } else {
                $rawText = [string]$resp.Content
            }
            if ([string]::IsNullOrWhiteSpace($rawText)) { throw (New-Object System.ArgumentException('API 返回无效 JSON。')) }
            $data = $rawText | ConvertFrom-Json
            if ($null -eq $data -or $data -isnot [System.Management.Automation.PSCustomObject]) {
                return @{ Ok = $false; Code = 'invalid_response'; Error = 'API 返回格式错误：应为 JSON 对象。' }
            }
            $errVal = Get-Prop $data 'error'
            if ($errVal) {
                $desc = Get-Prop $data 'error_description'
                return @{ Ok = $false; Code = 'search_failed'; Error = "API 报错: $(if ($desc) { $desc } else { $errVal })" }
            }
            $btsVal = Get-Prop $data 'bts'
            if ($null -ne $btsVal) {
                if ($btsVal -isnot [System.Array]) { return @{ Ok = $false; Code = 'invalid_response'; Error = 'API 返回格式错误：bts 应为对象列表。' } }
                foreach ($entry in $btsVal) {
                    if ($null -eq $entry -or $entry -isnot [System.Management.Automation.PSCustomObject]) {
                        return @{ Ok = $false; Code = 'invalid_response'; Error = 'API 返回格式错误：bts 应为对象列表。' }
                    }
                }
            }
            $tcVal = Get-Prop $data 'total_count'
            if ($null -ne $tcVal -and (-not ($tcVal -is [int] -or $tcVal -is [long]) -or $tcVal -lt 0)) {
                return @{ Ok = $false; Code = 'invalid_response'; Error = 'API 返回格式错误：total_count 应为非负整数。' }
            }
            $noVal = Get-Prop $data 'next_offset'
            if ($null -ne $noVal -and $noVal -isnot [string]) {
                return @{ Ok = $false; Code = 'invalid_response'; Error = 'API 返回格式错误：next_offset 应为字符串。' }
            }
            return @{ Ok = $true; Data = $data }
        } catch {
            $ex = $_.Exception
            if (Test-TlsException $ex) {
                return @{ Ok = $false; Code = 'search_failed'; Error = "TLS 校验/连接失败: $($ex.Message)。请检查站点证书、本机时钟及 Windows 受信任的根证书存储；不会跳过证书校验或重试此错误。" }
            }
            if ($ex -is [System.ArgumentException] -or $ex.Message -match 'JSON|ConvertFrom-Json') { $lastErr = 'API 返回无效 JSON。' }
            elseif ($ex -is [System.Net.WebException] -and $null -ne $ex.Response) {
                try { $lastErr = "HTTP $([int]$ex.Response.StatusCode)" } catch { $lastErr = $ex.Message }
            } else { $lastErr = $ex.Message }
            if ($attempt -lt 2) { Start-Sleep -Seconds ($attempt + 2) }
        }
    }
    return @{ Ok = $false; Code = 'search_failed'; Error = "搜索接口不可达: $lastErr。请检查网络及站点 $BaseClean，仅在确认新地址可信后用 BTBIRD_BASE 或 -Base 覆盖。" }
}

function Invoke-CollectPages {
    param([string]$Words, [int]$PagesToFetch, [string]$BaseClean, [string]$BizId)
    $pagesData = New-Object System.Collections.Generic.List[object]
    $warnings = New-Object System.Collections.Generic.List[string]
    $cursors = New-Object 'System.Collections.Generic.HashSet[string]'
    $offset = ''; $validCount = 0

    for ($p = 0; $p -lt $PagesToFetch; $p++) {
        $res = Invoke-ApiPage -Words $Words -Offset $offset -BaseClean $BaseClean -BizId $BizId
        if (-not $res.Ok) {
            if ($p -eq 0) { return @{ Ok = $false; Code = $res.Code; Error = $res.Error } }
            $warnings.Add("第 $($p + 1) 页获取失败，仅保留此前结果：$($res.Error)")
            break
        }
        $data = $res.Data; $pagesData.Add($data)
        $bts = Get-Prop $data 'bts'; if ($null -eq $bts) { $bts = @() }
        foreach ($item in $bts) {
            $h = Get-Prop $item 'info_hash'
            if ($h -is [string] -and $h -match '^[0-9a-fA-F]{40}$') { $validCount++ }
        }
        $nextOffset = Get-Prop $data 'next_offset'
        if ($bts.Length -eq 0 -or [string]::IsNullOrEmpty($nextOffset)) { break }
        if (-not $cursors.Add($nextOffset)) { $warnings.Add('API 重复返回分页游标，已停止分页；结果可能不完整。'); break }
        $offset = $nextOffset
    }
    return @{ Ok = $true; Pages = @($pagesData); ValidCount = $validCount; Warnings = @($warnings) }
}

if ($Help) {
    Write-Utf8Out @'
Usage: btsearch.ps1 <query> [options]

Options:
  -Top, -n <int>           Max results to output (default: 12)
  -Pages <int>             Pages to fetch, 50 items/page (default: 2)
  -Type <kind>             movie | tv | any (default: any)
  -Quality <res>           4k | 1080p | 720p | any (default: any)
  -MinGb <num>             Minimum size in GiB (default: 0)
  -MaxGb <num>             Maximum size in GiB, 0 = no limit (default: 0)
  -Year <YYYY>             Preferred release year
  -Loose                   Keep weak title matches (coverage < 0.5)
  -Adult                   Include adult-labeled entries (unsafe content still blocked)
  -ShowFiles               Preview up to 4 file names in text output
  -Json                    Output structured JSON
  -Base <url>              Override site root HTTPS URL (or set BTBIRD_BASE)
  -Help, -h                Show this help and exit
'@
    exit 0
}

if ([string]::IsNullOrWhiteSpace($Query)) { Write-ErrorExit -Message 'query 不能为空。' -Code 'invalid_arguments' }
if ($Top -le 0 -or $Pages -le 0) { Write-ErrorExit -Message '-Top 和 -Pages 必须是正整数。' -Code 'invalid_arguments' }
if ($Type -cnotin @('movie', 'tv', 'any')) { Write-ErrorExit -Message '-Type 必须是 movie、tv 或 any。' -Code 'invalid_arguments' }
if ($Quality -cnotin @('4k', '1080p', '720p', 'any')) { Write-ErrorExit -Message '-Quality 必须是 4k、1080p、720p 或 any。' -Code 'invalid_arguments' }
if ([double]::IsNaN($MinGb) -or [double]::IsInfinity($MinGb) -or $MinGb -lt 0 -or [double]::IsNaN($MaxGb) -or [double]::IsInfinity($MaxGb) -or $MaxGb -lt 0) {
    Write-ErrorExit -Message '-MinGb 和 -MaxGb 必须是有限非负数。' -Code 'invalid_arguments'
}
if ($MaxGb -gt 0 -and $MaxGb -lt $MinGb) { Write-ErrorExit -Message '-MaxGb 不能小于 -MinGb（0 表示不设上限）。' -Code 'invalid_arguments' }

$rawBase = if (-not [string]::IsNullOrEmpty($Base)) { $Base } else { $DefaultBase }
$parsedBase = Test-ValidBaseUrl -Raw $rawBase
if ($null -eq $parsedBase) { Write-ErrorExit -Message '-Base/BTBIRD_BASE 必须是 HTTPS 站点根地址，不含凭据、路径、查询或片段。' -Code 'invalid_arguments' }
$baseClean = $parsedBase.BaseClean; $bizId = $parsedBase.BizId

$meta = Get-QueryTokens -RawQuery $Query -YearArg $Year
$tokens = $meta.Tokens; $wantYear = $meta.WantYear; $longestToken = $meta.Longest

$searchWords = $Query.Trim()
$collected = Invoke-CollectPages -Words $searchWords -PagesToFetch $Pages -BaseClean $baseClean -BizId $bizId
if (-not $collected.Ok) { Write-ErrorExit -Message $collected.Error -Code $collected.Code }

if ($collected.ValidCount -eq 0 -and $collected.Warnings.Length -eq 0 -and $tokens.Length -gt 1 -and -not [string]::IsNullOrEmpty($longestToken)) {
    $searchWords = $longestToken
    $collected = Invoke-CollectPages -Words $searchWords -PagesToFetch $Pages -BaseClean $baseClean -BizId $bizId
    if (-not $collected.Ok) { Write-ErrorExit -Message $collected.Error -Code $collected.Code }
}

$warnings = @($collected.Warnings)
foreach ($w in $warnings) { Write-Utf8Err "[btsearch] $w" }

$wantRes = @{ '4k' = 2160; '1080p' = 1080; '720p' = 720; 'any' = 0 }[$Quality]
$baseBonus = @{ 2160 = 16; 1080 = 14; 720 = 6; 480 = -6; 0 = 0 }
$seen = New-Object 'System.Collections.Generic.HashSet[string]'
$totalCount = 0; $droppedAdult = 0; $droppedUnsafe = 0; $droppedWeak = 0
$recs = New-Object System.Collections.Generic.List[object]

foreach ($page in $collected.Pages) {
    $tc = Get-Prop $page 'total_count'
    if ($tc -is [int] -or $tc -is [long]) { $totalCount = [int]$tc }
    $bts = Get-Prop $page 'bts'
    if ($null -eq $bts) { continue }
    foreach ($item in $bts) {
        $rh = Get-Prop $item 'info_hash'
        if ($rh -isnot [string] -or $rh -notmatch '^[0-9a-fA-F]{40}$') { continue }
        $hash = $rh.ToUpperInvariant()
        if (-not $seen.Add($hash)) { continue }

        $rn = Get-Prop $item 'name'; $name = if ($rn -is [string]) { $rn } else { '' }
        $subRaw = Get-Prop $item 'sub_files'
        $sub8 = New-Object System.Collections.Generic.List[string]
        if ($subRaw -is [System.Array]) {
            for ($j = 0; $j -lt [Math]::Min(8, $subRaw.Length); $j++) {
                $fp = Get-Prop $subRaw[$j] 'file_path'
                $sub8.Add($(if ($fp -is [string]) { $fp } else { '' }))
            }
        }
        $blob = $name + ' ' + ($sub8 -join ' ')

        if ([regex]::IsMatch($blob, $ReUnsafeAdult, $IC)) { $droppedUnsafe++; continue }
        if (-not $Adult -and [regex]::IsMatch($blob, $ReAdult, $IC)) { $droppedAdult++; continue }
        $coverage = Round2 (Get-TitleMatch -Name $name -Tokens $tokens)
        if (-not $Loose -and $coverage -lt 0.5) { $droppedWeak++; continue }
        $sizeGb = Round2 ((NumVal (Get-Prop $item 'file_size')) / $GB)
        if (($MinGb -gt 0 -and $sizeGb -lt $MinGb) -or ($MaxGb -gt 0 -and $sizeGb -gt $MaxGb)) { continue }

        $fileNum = [int][Math]::Floor((NumVal (Get-Prop $item 'file_num')))
        $hotScore = NumVal (Get-Prop $item 'hot_score')
        $rt = Get-Prop $item 'record_time'; $recordTime = if ($rt -is [string]) { $rt } else { '' }
        $res = Get-Resolution -Text $blob
        $ym = [regex]::Match($name, $ReYear); $itemYear = if ($ym.Success) { $ym.Groups[1].Value } else { '' }
        $hasEp = [regex]::IsMatch($name, $ReEpisodeToken, $IC)

        $s = $coverage * 45.0 + $(if ($coverage -lt 0.5) { -25.0 } else { 0.0 })
        if ($wantYear -ne '') {
            if ($name.Contains($wantYear)) { $s += 12.0 }
            elseif ($itemYear -ne '' -and $itemYear -ne $wantYear) { $s -= 15.0 }
        }
        if ($wantRes -gt 0) { $s += $(if ($res -ge $wantRes) { 25.0 } elseif ($res -gt 0) { -10.0 } else { -4.0 }) }
        else { $s += [double]$baseBonus[$res] }
        $s += 8.0 * [Math]::Log10([Math]::Max(0.0, $hotScore) + 1.0)
        if ($Type -eq 'tv') { $s += $(if ($hasEp -or $fileNum -ge 2) { 10.0 } else { -12.0 }) }
        elseif ($Type -eq 'movie' -and $hasEp -and $fileNum -ge 2) { $s -= 12.0 }
        if ([regex]::IsMatch($name, $ReBadSource, $IC)) { $s -= 35.0 }

        $sub6 = if ($sub8.Count -gt 6) { @($sub8.GetRange(0, 6)) } else { @($sub8) }
        $recs.Add([ordered]@{
            info_hash = $hash; name = $name; magnet = "magnet:?xt=urn:btih:$hash"; size_gb = $sizeGb
            file_num = $fileNum; record_time = $recordTime; hot_score = $hotScore; resolution = $res
            coverage = $coverage; score = (Round2 $s); sub_files = @($sub6)
        })
    }
}

$sorted = @($recs | Sort-Object -Property @{ Expression = { $_.score }; Descending = $true }, @{ Expression = { $_.hot_score }; Descending = $true })
$take = [Math]::Min($Top, $sorted.Length)
$rows = if ($take -gt 0) { @($sorted[0..($take - 1)]) } else { @() }

if ($Json) {
    $out = [ordered]@{
        query = $Query; search_words = $searchWords; adult_mode = [bool]$Adult; total_count = $totalCount
        filtered_adult = $droppedAdult; filtered_unsafe = $droppedUnsafe; filtered_weak = $droppedWeak
        results = @($rows); partial = ($warnings.Length -gt 0); warnings = @($warnings)
    }
    if ($warnings.Length -gt 0) { $out['error'] = [ordered]@{ code = 'partial_search'; message = '部分分页失败或游标重复；结果不完整。' } }
    Write-Utf8Out ($out | ConvertTo-Json -Depth 6)
} else {
    $note = "已去重排序 $($recs.Count) 条"
    if ($droppedAdult -gt 0) { $note += "，过滤成人内容 $droppedAdult 条" }
    if ($droppedUnsafe -gt 0) { $note += "，过滤不安全成人内容 $droppedUnsafe 条" }
    if ($droppedWeak -gt 0) { $note += "，剔除弱相关 $droppedWeak 条" }
    if ($warnings.Length -gt 0) { $note += '，分页中断，仅显示部分结果' }
    $head = "查询: `"$Query`"" + $(if ($searchWords -ne $Query.Trim()) { "  →  检索词 `"$searchWords`"" } else { '' })
    if ($rows.Length -eq 0) {
        Write-Utf8Out "$head`n$note；已取得结果中无可用条目。`n换个说法再试：用原名或英文名、去掉年份、只保留核心片名。"
    } else {
        $lines = New-Object System.Collections.Generic.List[string]
        $lines.Add("$head   索引命中 $totalCount 条，$note")
        $lines.Add('说明：分辨率均为名称标记，未经媒体核验；索引热度不代表做种数或可下载性。')
        $lines.Add('')
        for ($i = 0; $i -lt $rows.Length; $i++) {
            $r = $rows[$i]
            $resStr = if ($r.resolution -gt 0) { "$($r.resolution)p 标记" } else { '分辨率未标注' }
            $lines.Add("[$($i + 1)] $(if ($r.name.Length -gt 110) { $r.name.Substring(0, 110) } else { $r.name })")
            $lines.Add("    $resStr | $($r.size_gb) GB | $($r.file_num) 文件 | 收录 $($r.record_time) | 索引热度 $($r.hot_score) | 评分 $($r.score)")
            $lines.Add("    $($r.magnet)")
            if ($ShowFiles -and $r.sub_files.Length -gt 0) {
                $lines.Add('      文件名预览（可能截断，不保证完整）：')
                for ($k = 0; $k -lt [Math]::Min(4, $r.sub_files.Length); $k++) {
                    $fp = $r.sub_files[$k]
                    $lines.Add("      · $(if ($fp.Length -gt 96) { $fp.Substring(0, 96) } else { $fp })")
                }
            }
            $lines.Add('')
        }
        Write-Utf8Out ($lines -join "`n")
    }
}

if ($warnings.Length -gt 0) { exit 2 }
exit 0
