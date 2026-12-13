#!/usr/bin/env pwsh
# ============================================================
# guard-read-secrets.ps1  —  PreToolUse hook (matcher: ^(Read|Grep)$)
#
# 2026-12-03：擴大到 Grep 工具（待裁決 2026-11-21 條後續 (a)）——Grep 的 tool_input 是 `path`
# （檔案或目錄）與 `glob`（檔名樣式），不是 `file_path`。Read 只看 file_path，Grep 只看 path／glob。
#
# B12（2026-07-31，使用者裁決選項 B）：補上「agent 用 Read 工具直接讀機密檔」這個
# **既有四道防線全都攔不到**的缺口。
#
# 【射程對照——為什麼非補不可】
#   guard-secrets   攔 git add／commit 的機密檔        → 攔不到「讀」
#   guard-core      攔 `cat .env`／`printenv` 這類**指令** → 攔不到非 shell 的讀取
#   pre-commit      攔 commit                          → 同上
#   guard-mcp       攔 WebFetch 的 **host**             → 不看送出去的**內容**
#   ────────────────────────────────────────────────
#   Read('.env') → 內容進 context → 之後可能經摘要／log／截圖／某次對外呼叫流出去
#   四道全部不攔。這是 2026-07-31 可攜性重稽核的社群掃描指出的新威脅面。
#
# 【為什麼是 ask 不是 deny】
# `.env` 本來就是給程式讀的，硬擋會讓正常開發寸步難行；而且同組機密（guard-core 的
# 「讀機密檔」段）現行處置就是 ask——**只升這一條會造成同類風險兩種處置**，
# 那正是 2026-07-26 `auth.json` 裁決明文避開的 policy 分岔起點。
#
# 【誠實邊界（非閉環，明文寫出來免得被讀成「機密不會外流了」）】
#   - 只攔 **Read 與 Grep 工具**。程式在執行期自己載入 `.env`（dotenv/os.environ）不經任何 hook。
#   - Grep 的 path 指到**一般目錄**（機密目錄 .aws／.ssh／.kube／.docker／.gnupg 會問）、或 glob 是 `**/*`、`*.json`、`*.yml`
#     這類「涵蓋機密檔但也涵蓋一般檔」的寫法時，判斷不了會掃到哪些檔，放行。帶萬用字元（含字元類）的 glob 會拿
#     代表性機密檔名與良性檔名去比（見 Expand-GlobCandidates）；代表名單之外的機密檔名照樣比不到。
#     `Glob` 工具只列檔名、不帶內容，不在射程內。
#   - 8.3 短檔名（`CLAUDE~1.JSO`）指向同一個檔，所有依檔名的樣式都繞得過（使用者 2026-12-03 裁定接受為已知限制）。
#   - 每次 Grep 呼叫都會多起一支 pwsh 跑本守門（Grep 用得很頻繁，延遲成本換覆蓋面，2026-12-03 使用者裁定做 (a)）。
#   - 使用者按下「允許」之後內容就進 context 了——這是**確認**不是**阻止**。
#   - 覆蓋的是「檔名看起來像機密」，不是「內容是機密」。改名成 config.txt 就繞過了。
#     這條刻意不做內容偵測：Read 的 stdin 只有路徑沒有內容，做不到；
#     而猜檔名的偽陰性方向是「少問一次」，不是「靜默放行一個本來會擋的東西」。
#
# 解析失敗一律 fail-open（exit 0）——不因 hook 自身錯誤卡住工具。
# ============================================================
$ErrorActionPreference = 'SilentlyContinue'

# stdin is read as raw bytes and decoded as UTF-8. [Console]::In decodes with the console input
# code page (950 on zh-TW), which corrupts non-ASCII text and eats backslashes (Bad JSON escape).
# The byte read happens only when stdin is redirected (the real hook case: Claude Code pipes it). When stdin
# is the interactive console, OpenStandardInput().CopyTo() waits for keyboard EOF forever, so it is skipped.
# Console.In is the fallback when stdin is not redirected, the byte read fails, or it yields nothing
# (this also serves in-process callers that inject stdin via [Console]::SetIn, e.g. test-adapter-parity).
function Read-StdinUtf8 {
    $b = $null
    if ([Console]::IsInputRedirected) {
        try {
            $ms = New-Object System.IO.MemoryStream
            [Console]::OpenStandardInput().CopyTo($ms)
            $b = $ms.ToArray()
        } catch { $b = $null }
    }
    if ($null -ne $b -and $b.Length -gt 0) {
        $start = 0
        if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) { $start = 3 }
        return [System.Text.Encoding]::UTF8.GetString($b, $start, $b.Length - $start).TrimStart([char]0xFEFF)
    }
    try { return [Console]::In.ReadToEnd() } catch { return '' }
}
# Output: stdout/stderr leave as UTF-8 bytes on the raw handles, never through the console code page (at 950 the
# default writer emits Big5: reason text turns into mojibake and a JSON reason can break). Only when redirected (the
# real hook case); an interactive console keeps its default writer. Any failure keeps the default writer.
function Initialize-HookUtf8Output {
    try {
        if ([Console]::IsOutputRedirected) { $w = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), (New-Object System.Text.UTF8Encoding $false)); $w.AutoFlush = $true; [Console]::SetOut($w) }
        if ([Console]::IsErrorRedirected) { $w = New-Object System.IO.StreamWriter([Console]::OpenStandardError(), (New-Object System.Text.UTF8Encoding $false)); $w.AutoFlush = $true; [Console]::SetError($w) }
    } catch { }
}
Initialize-HookUtf8Output
# JSON handed to Claude Code is pure ASCII: every char above 126 becomes a backslash-u escape (no dependence on the console encoding).
function ConvertTo-AsciiJsonText([string]$j) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $j.ToCharArray()) {
        if ([int]$ch -gt 126) { [void]$sb.Append([char]92).Append('u').Append(([int]$ch).ToString('x4')) }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}
# Input that is non-empty but not valid JSON means this guard cannot judge the call: ask (fail-visible), do not let it through.
function Write-ParseFailureAsk([string]$hookName) {
    $reason = "$hookName could not parse its input (non-empty, not valid JSON), so this tool call was NOT judged by it. Check the call yourself before allowing it."
    $o = [ordered]@{ hookSpecificOutput = [ordered]@{ hookEventName = 'PreToolUse'; permissionDecision = 'ask'; permissionDecisionReason = $reason } }
    [Console]::Out.WriteLine((ConvertTo-AsciiJsonText ($o | ConvertTo-Json -Depth 5 -Compress)))
}
function Write-AskAndExit([string]$reason) {
    $o = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'ask'; permissionDecisionReason = $reason } } | ConvertTo-Json -Depth 5 -Compress
    [Console]::Out.WriteLine((ConvertTo-AsciiJsonText $o))
    exit 0
}
# Grep 的 glob → 拿來比對的檔名字串。步驟：
#   1. 依空白與「大括號外的逗號」拆成多個樣式（審查腿第 1 輪 C：`*.md,.mcp.json`、`!*.ts .env` 原本整串當一個檔名；
#      Claude Code 是否真的這樣拆 glob【推測，未查原始碼】，但多拆只會多問，不會放行）。
#   2. `!` 開頭的樣式是排除（rg 語法），只略過那一段。
#   3. 展開大括號（由內而外），拿掉 * 與 ?：`*.env` → `.env`、`**/.mcp.json` → `/.mcp.json`、`*secret*.json` → `secret.json`。
#   4. 帶萬用字元（* ? 或字元類 [...]）的樣式另外轉成正規式，拿一份代表性機密檔名去比，比中的檔名也當候選
#      （審查 D 與第 2 輪 P3／P9：`.mcp.*`、`*mcp.json`、`cred*`、`*.pe?`、`[.]mcp.json` 原本把萬用字元當空字串而放行）。
#      誤殺邊界：最後一段不是點開頭／id_ 開頭、也不在機密目錄底下的樣式，若同時比中一份良性代表檔名
#      （package.json、docker-compose.yml、data.txt…）就不算——`*.json`、`*.yml`、`*`、`**/*` 這類日常搜尋照樣放行；
#      點開頭／id_ 開頭／機密目錄底下的樣式（`.e*`、`.aws/*`）比中機密名就問，不看良性名。
#   拆分取三種結果的聯集（審查第 2 輪 P8）：上面的拆法、無視大括號直接依空白與逗號硬拆、整串不拆——
#   `[{] .mcp.json` 這種字元類帶偏大括號深度的寫法也拆得出 `.mcp.json`；多一種拆法只會多問，不會放行。
# 回傳 $null＝展開超過 256 個或萬用字元超過 16 個（病態輸入），呼叫端 fail-closed 問；比對正規式逾時則丟例外，呼叫端同樣問。
$script:SecretRepNames = @('.env', '.env.local', '.claude.json', '.mcp.json', 'claude_desktop_config.json', 'credentials.json',
    'auth.json', 'secrets.json', 'secrets.yaml', 'id_rsa', 'id_ed25519', 'id_ecdsa', 'server.pem', 'server.key', '.npmrc', '.pypirc',
    '.netrc', '.git-credentials', 'restic-password.txt', '.aws/credentials', '.kube/config', '.docker/config.json', 'gh/hosts.yml',
    '.ssh/id_rsa', '.gnupg/secring.gpg')
$script:BenignRepNames = @('package.json', 'tsconfig.json', 'README.md', 'index.ts', 'index.js', 'app.tsx', 'main.py', 'config.yaml',
    'docker-compose.yml', 'data.txt', 'requirements.txt', 'style.css', 'index.html', 'Makefile', 'Cargo.toml', 'go.mod', 'notes.md')
function Split-GlobPatterns([string]$g) {
    $parts = New-Object System.Collections.Generic.List[string]
    $sb = New-Object System.Text.StringBuilder
    $depth = 0
    foreach ($ch in $g.ToCharArray()) {
        if ($ch -eq '{') { $depth++ } elseif ($ch -eq '}' -and $depth -gt 0) { $depth-- }
        if ($depth -eq 0 -and ($ch -eq ',' -or [char]::IsWhiteSpace($ch))) {
            if ($sb.Length -gt 0) { $parts.Add($sb.ToString()); [void]$sb.Clear() }
        } else { [void]$sb.Append($ch) }
    }
    if ($sb.Length -gt 0) { $parts.Add($sb.ToString()) }
    return , $parts
}
function Expand-GlobCandidates([string]$g) {
    $todo = New-Object System.Collections.Generic.Queue[string]
    foreach ($piece in (@(Split-GlobPatterns $g) + @($g -split '[\s,]+') + @($g) | Select-Object -Unique)) { if ($piece -and -not $piece.StartsWith('!')) { $todo.Enqueue($piece) } }   # [mut:glob-split]
    $done = New-Object System.Collections.Generic.List[string]
    $n = 0
    while ($todo.Count -gt 0) {
        $n++; if ($n -gt 256) { return $null }
        $s = $todo.Dequeue()
        $m = [regex]::Match($s, '\{([^{}]*)\}')
        if ($m.Success) {
            foreach ($alt in $m.Groups[1].Value.Split(',')) { $todo.Enqueue($s.Substring(0, $m.Index) + $alt + $s.Substring($m.Index + $m.Length)) }
            continue
        }
        $done.Add(($s -replace '[*?]', ''))
        if ($s -match '[*?\[]') {
            $sl = $s -replace '\\', '/'
            if ([regex]::Matches($sl, '[*?]').Count -gt 16) { return $null }
            $sl = $sl -replace '\*{3,}', '**'
            $lastSeg = $sl.Substring($sl.LastIndexOf('/') + 1)
            $dirPart = if ($sl.Contains('/')) { $sl.Substring(0, $sl.LastIndexOf('/')) } else { '' }
            $dotty = ($lastSeg -match '^(\.|id_)' -or $dirPart -match '(^|/)\.(aws|ssh|kube|docker|gnupg)(/|$)')
            # glob → 正規式：** 跨層、* 與 ? 不跨 /、[...] 保留成字元類（[! 轉成 [^），其餘字元一律跳脫。
            # 比對錨在結尾、前面可接任意上層目錄；200ms 逾時，逾時丟例外由呼叫端 fail-closed 問。
            $e = ([regex]::Escape($sl)) -replace '\\\*\\\*/?', '<<DS>>' -replace '\\\*', '[^/]*' -replace '\\\?', '[^/]'
            $e = [regex]::Replace($e, '\\\[(!|\\\^)?([^\]/]*)\]', { param($cm) '[' + $(if ($cm.Groups[1].Success) { '^' } else { '' }) + $cm.Groups[2].Value + ']' })
            $e = $e -replace '<<DS>>', '.*'
            $grx = [regex]::new('(^|/)' + $e + '$', 'IgnoreCase', [TimeSpan]::FromMilliseconds(200))
            # 用一般迴圈直接呼叫 IsMatch（不經 Where-Object 管線）：逾時例外直接往外丟到呼叫端的 try，不受本檔
            # $ErrorActionPreference = SilentlyContinue 影響。
            $secHits = New-Object System.Collections.Generic.List[string]
            foreach ($sr in $script:SecretRepNames) { if ($grx.IsMatch($sr)) { $secHits.Add($sr) } }
            if ($secHits.Count -gt 0) {
                $benignHit = $false
                if (-not $dotty) { foreach ($br in $script:BenignRepNames) { if ($grx.IsMatch($br)) { $benignHit = $true; break } } }
                if (-not $benignHit) { foreach ($sh in $secHits) { $done.Add($sh) } }   # [mut:glob-wild]
            }
        }
    }
    return , $done
}

$raw = Read-StdinUtf8
if (-not $raw) { exit 0 }
try { $data = $raw | ConvertFrom-Json } catch { if ($raw.Trim()) { Write-ParseFailureAsk 'guard-read-secrets' }; exit 0 }

# ── 候選路徑：Read 看 file_path；Grep 看 path 與 glob（2026-12-03）──
$toolName = "$($data.tool_name)"
# 外層一律包 @()：`$x = if (...) { @(, $y) }` 會把單元素陣列攤成純量，之後 `[0]` 會取到字串的第一個字元。
$rawCands = @(if ($toolName -eq 'Grep') { @($data.tool_input.path, $data.tool_input.glob) } else { @(, $data.tool_input.file_path) })   # [mut:grep-fields]
$globIdx = if ($toolName -eq 'Grep') { 1 } else { -1 }
$fieldNames = @(if ($toolName -eq 'Grep') { 'path', 'glob' } else { 'file_path' })

# ── 型別防禦（2026-07-31 驗證腿實測的繞法 5）──
# `file_path` 給物件 `{"path":".env"}` 時，$fp 是 PSCustomObject，後面的 -replace 會把它
# 轉成 "@{path=.env}" 之類的字串而比對不中 → **fail-open**。
# 陣列 `[".env"]` 反而還會中（PowerShell 對陣列做 -match 是逐元素）。
# 處置：非字串一律當成「無法判定」→ 保守 ask，不放行（單元素字串陣列照舊展開成字串）。
# 這是 fail-closed，與檔頭「解析失敗 fail-open」的分流不同——那條講的是拿不到任何輸入，
# 這裡是**拿到了但形狀不對**，代表有人在玩參數，該問。Grep 的 path／glob 同一套處置。
$cands = New-Object System.Collections.Generic.List[string]
$grepPathStr = $null
for ($ri = 0; $ri -lt $rawCands.Count; $ri++) {
    $v = $rawCands[$ri]
    if ($null -eq $v -or ($v -is [string] -and $v -eq '')) { continue }
    if ($v -isnot [string]) {
        if ($v -is [System.Array] -and $v.Count -eq 1 -and $v[0] -is [string]) {
            $v = [string]$v[0]
        } else {
            Write-AskAndExit "使用者硬規則「機密不外流」：$toolName 的 $($fieldNames[$ri]) 不是單純的字串（型別：$($v.GetType().Name)），無法判定要讀什麼——保守先問。"
        }
    }
    if ($ri -eq $globIdx) {
        try { $exp = Expand-GlobCandidates $v } catch { $exp = $null }   # [mut:glob-expand]
        if ($null -eq $exp) { Write-AskAndExit "使用者硬規則「機密不外流」：Grep 的 glob 太複雜（展開超過 256 種、萬用字元超過 16 個，或比對逾時），無法判定會搜到哪些檔——保守先問。glob：$v" }
        foreach ($e in $exp) {
            if ($e -eq '') { continue }
            $cands.Add($e)
            # 審查腿第 1 輪 E：path 與 glob 合起來才湊得出 `.aws/credentials` 這類兩段式樣式
            if ($grepPathStr) { $cands.Add($grepPathStr.TrimEnd('\', '/') + '/' + ($e -replace '^[\\/]+', '')) }   # [mut:path-glob]
        }
    } else {
        $cands.Add($v)
        # 審查腿第 2 輪 P10：合成前先剝頭尾空白字元（與下面正規化的第一步相同），否則 `gh<Tab>/hosts.yml` 對不上樣式
        if ($toolName -eq 'Grep' -and $ri -eq 0) { $grepPathStr = $v -replace '^[\s\p{Cf}]+|[\s\p{Cf}]+$', '' }
    }
}
if ($cands.Count -eq 0) { exit 0 }

# outcome 觀測：記 ask 到 governance-logs。fail-open。
# env 重導向限 TEMP——settings 的 env 是 hook 的隱性不可信輸入（2026-07-31 已一手實證：
# 隔離 fixture 的 settings.env 金絲雀確實注入到 hook 子行程，且能改寫 log 落點）。
# 2026-09-22：StartsWith(TEMP) 不解析 reparse point——%TEMP% 內一個 junction 就能把 log 導到 TEMP 外。
# 逐層檢查既存祖先，任一是 reparse point（junction／symlink）即拒（讀不到＝fail-closed）。
# （2026-12-03 從檔尾搬上來：下面的逐一判定迴圈會用到。）
function Test-NoReparseUnderTemp([string]$full, [string]$tmpRoot) {
    $stop = $tmpRoot.TrimEnd('\', '/'); $p = $full
    while ($p -and $p.StartsWith($stop, [System.StringComparison]::OrdinalIgnoreCase)) {
        if (Test-Path -LiteralPath $p) { try { if ((Get-Item -LiteralPath $p -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false } } catch { return $false } }
        $parent = [IO.Path]::GetDirectoryName($p); if (-not $parent -or $parent -eq $p) { break }; $p = $parent
    }
    return $true
}

function Write-GovLog([string]$hook, [string]$decision, [string]$why) {
    try {
        $dir = Join-Path $HOME '.claude\governance-logs'
        if ($env:GOVLOG_DIR) {
            try {
                $c = [IO.Path]::GetFullPath($env:GOVLOG_DIR)
                $tr = [IO.Path]::GetFullPath(([IO.Path]::GetTempPath()))
                if ($c.StartsWith($tr, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-NoReparseUnderTemp $c $tr)) { $dir = $c }
            } catch { }
        }
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $f = Join-Path $dir ('decisions-' + (Get-Date -Format 'yyyy-MM') + '.jsonl')
        $line = @{ ts = (Get-Date -Format 'o'); hook = $hook; decision = $decision; why = $why } | ConvertTo-Json -Compress
        Add-Content -Path $f -Value $line -Encoding utf8
    } catch { }
}

# ── 逐一判定每個候選（任一個該問就問；全部放行才放行）──
# 迴圈本體沿用原本單一路徑的程式、刻意不重新縮排（減少 diff，方便對照審查）。
# 本體裡的 `exit 0`＝問完就結束；原本「豁免就放行」的 exit 0 改成 continue（換下一個候選）。
foreach ($fp in $cands) {

# 正規化：統一成正斜線、取小寫供比對
# （註：PowerShell 的 -match 本來就不分大小寫，ToLowerInvariant 對 regex 比對是冗餘的；
#   保留是因為下面的 .EndsWith／Contains 類字串操作會用到，且讓意圖明確。）
# ── 正規化整段包在 try 裡（2026-11-25 第二輪審查）：本檔 $ErrorActionPreference 是 SilentlyContinue，
# 這段若有 .NET 方法拋例外會被靜默跳過＝帶著半正規化的路徑繼續比對（可能放行）。出錯一律 fail-closed 問。
try {
# ── 頭尾空白字元剝除（2026-11-25 第二輪審查，真實 Read 工具實測）──
# Read 工具會先剝掉路徑頭尾的空白字元（Tab、不換行空白 U+00A0、全形空白 U+3000、CR/LF、BOM U+FEFF），
# 原本只剝 U+0020 → `.env<Tab>`、`<Tab>auth.json`、`x.json\<Tab>` 都繞過。.NET 的 \s 不含 U+FEFF，改用 \p{Cf}（格式字元類，含 U+FEFF；多剝零寬字元只會多問、不會放行）。
$fp = $fp -replace '^[\s\p{Cf}]+|[\s\p{Cf}]+$', ''
$norm = ($fp -replace '\\', '/')

# ── 文字層路徑正規化（2026-11-25 審查腿〔Fable〕發現的繞法，以真實 Read 工具實測讀得到內容）──
# 結尾斜線（`x.json\`）、`.`／`..` 段（`x.json\.`、`x.json\y\..`）、段內尾端空白句點，
# 都讓「錨在檔名段結尾」的樣式比對不中，但 Windows 開檔時會在文字層把它們收合掉。
# 只做文字處理、不碰檔案系統。保留開頭的空段（`/` 或 `//`、`\\?\` 前綴），其餘逐段處理；
# `..` 不跨過磁碟機段（`C:`）與長路徑前綴段（`?`）。
# **不截斷段數**：原本設上限 512，作者自己的攻擊輪證實 600 段深路徑的最後一段（檔名）被截掉而放行。
# Windows 路徑最長 32767 字元＝最多約 16000 段，全處理很快；超過 20000 段一定是病態輸入 →
# 直接 fail-closed（不能讓它跑到 hook 逾時，逾時＝放行）。
$segs = $norm -split '/'
if ($segs.Count -gt 20000) {
    $out = @{
        hookSpecificOutput = @{
            hookEventName            = 'PreToolUse'
            permissionDecision       = 'ask'
            permissionDecisionReason = "使用者硬規則「機密不外流」：$toolName 的路徑超過 20000 段（正常 Windows 路徑不可能這麼長），無法安全判定——保守先問。"
        }
    } | ConvertTo-Json -Depth 5 -Compress
    [Console]::Out.WriteLine((ConvertTo-AsciiJsonText $out))
    exit 0
}
$lead = @(); $i0 = 0
while ($i0 -lt $segs.Count - 1 -and $segs[$i0] -eq '') { $lead += ''; $i0++ }
# UNC（`//host/share/...`）的 `..` 不越過主機與分享兩段——Windows 不會越過分享根（第三輪審查）。
# `\\?\C:\`、`\\.\C:\` 也是兩個開頭空段，前兩段是 `?`／`.` 與 `C:`，同樣不該被彈掉。
$minKeep = if ($lead.Count -ge 2) { 2 } else { 0 }
$stack = New-Object System.Collections.Generic.List[string]
for ($k = $i0; $k -lt $segs.Count; $k++) {
    $s = $segs[$k]
    # 每一段都剝資料流後綴（第三輪審查：真實 Read 讀得到 `dir::$INDEX_ALLOCATION\file`，原本只剝最後一段，
    # 「目錄＋檔名」兩段式樣式與 `.env/` 目錄規則都被繞過）。磁碟機段不剝：恰為 `C:` 的段，
    # 以及第一段的 `C:檔名`（磁碟機相對，下面另外處理）。
    $isDriveSeg = ($s -match '^[A-Za-z]:$') -or ($k -eq $i0 -and $s -match '^[A-Za-z]:')
    if (-not $isDriveSeg) { $ci = $s.IndexOf(':'); if ($ci -gt 0) { $s = $s.Substring(0, $ci) } }
    $s = $s.TrimEnd(' ')
    if ($s -eq '' -or $s -eq '.') { continue }
    if ($s -eq '..') {
        if ($stack.Count -gt $minKeep -and $stack[$stack.Count - 1] -notmatch '^[A-Za-z]:$' -and $stack[$stack.Count - 1] -ne '?') { $stack.RemoveAt($stack.Count - 1) }
        continue
    }
    $t = $s.TrimEnd(' ', '.')
    if ($t -ne '') { $stack.Add($t) }
}
# 磁碟機相對路徑 `C:檔名`（相對於該磁碟機的目前目錄）：第一段的 `C:` 不是資料流冒號。
# 不先剝掉的話，下面的資料流剝除會把整段截成 `C`（審查腿實例：`C:.env` 放行）。
if ($stack.Count -gt 0 -and $stack[0] -match '^[A-Za-z]:(.+)$') {
    # 剝掉前綴後，剩下的段也要剝資料流（作者攻擊輪：`C:.aws::$INDEX_ALLOCATION\credentials` 原本放行）
    $rest = $Matches[1]; $ci = $rest.IndexOf(':'); if ($ci -gt 0) { $rest = $rest.Substring(0, $ci) }
    $rest = $rest.TrimEnd(' ', '.')
    if ($rest -ne '') { $stack[0] = $rest } else { $stack.RemoveAt(0) }
}
$norm = (@($lead) + @($stack)) -join '/'
} catch {
    $out = @{
        hookSpecificOutput = @{
            hookEventName            = 'PreToolUse'
            permissionDecision       = 'ask'
            permissionDecisionReason = "使用者硬規則「機密不外流」：路徑正規化時發生錯誤，無法判定要讀什麼——保守先問。檔案：$fp"
        }
    } | ConvertTo-Json -Depth 5 -Compress
    [Console]::Out.WriteLine((ConvertTo-AsciiJsonText $out))
    exit 0
}

# ── NTFS 替代資料流（2026-07-31 驗證腿實測的繞法 1，**已驗證真的讀得到明文**）──
# `C:/proj/.env::$DATA` 與 `C:/proj/.env:hidden` 都能讀到同一份內容，
# 但路徑字串尾巴多了 `::$DATA` 就不再匹配 `\.env$` 這類尾錨樣式。
# 處置：比對前先把資料流後綴剝掉。剝的是「最後一個路徑段裡的第一個冒號之後」，
# 不能無條件砍冒號——`C:/...` 的磁碟機冒號會被誤砍。
$lastSeg = $norm.Substring($norm.LastIndexOf('/') + 1)
if ($lastSeg.Contains(':')) {
    $stripped = $lastSeg.Substring(0, $lastSeg.IndexOf(':'))
    if ($stripped) { $norm = $norm.Substring(0, $norm.LastIndexOf('/') + 1) + $stripped }
}

# ── 備份／暫存後綴剝除（2026-07-31 回歸測試找到的繞法）──
# `id_rsa.bak`／`auth.json.bak`／`restic-password.txt.old` 都繞得過**精確比對**的樣式。
# 剝掉常見的備份後綴後再比對；剝除是**疊代**的（`.env.bak.old` 也要中）。
# 上限原為 3 次，第二輪審查實測 `auth.json.bak.bak.bak.bak` 繞過 → 改為剝到不再符合為止。
#
# 2026-12-03（待裁決 2026-11-21 條後續 (c)）：再加一條「帶後綴的備份名」——`.bak-日期`、`.backup.時間戳`、
# `.old-說明`、`.save_2026`、`.corrupted.時間戳`（Claude Code 解析失敗時的另存名）原本對其他機密樣式都繞得過。
# 關鍵字後面可直接接數字（`.bak1`、`.backup2026`，作者攻擊輪補），再來只容許「- 或 _ 開頭的一段」、「. 接數字開頭的一段」
# 或 Windows 複本編號「 (1)」（前兩種段落不收空白與左括號，三種段落的開頭字元互斥），
# 各段之間互不重疊（線性、不會回溯爆炸）；
# 所以 `foo.old.env` 不會被剝（.env 不是數字開頭），`page.tmpl`、`notes.backups` 也不會（關鍵字後接字母）。
# **剝下來的每一個形態都拿去比對，任一個命中就問**——剝得積極也不會讓原本會問的檔名改成不問。
# 原本 50 次上限拿掉（疊 60 層 .bak 會剩 10 層而放行）；改成形態超過 200 個、或比對逾時，一律 fail-closed 問。
# 上限不設更高：作者攻擊輪實測上限 2000 時，疊 2500 層要 18 秒才判完，路徑再長會逼近 hook 逾時（逾時＝放行）。
# 豁免（範本、公鑰）同樣看所有形態：`id_rsa.pub.bak-x`、`.env.example.bak-日期` 放行。
try {
    # 審查腿第 1 輪 I：`~` 結尾（編輯器備份，沒有點）、點後 v2（`.backup.v2`）、日期在關鍵字前（`.2026-12-03.bak`，
    # 先由第一條剝掉 .bak，再由第三條剝掉 `.2026-12-03`）。第三條只剝「點＋數字開頭」的尾段，`notes.2026-12-03.md` 不受影響。
    $bakRx = [regex]::new('(?:\.(bak|old|orig|save|copy|backup|tmp|swp)|\.?~+)$', 'IgnoreCase', [TimeSpan]::FromMilliseconds(500))
    $bakRx2 = [regex]::new('[._-](?:bak|old|orig|save|copy|backup|tmp|swp|corrupted)\d*(?:[-_][^/._ (-]*|\.v?\d[^/._ (-]*| ?\(\d+\))*$', 'IgnoreCase', [TimeSpan]::FromMilliseconds(500))   # [mut:bak-suffix]
    $bakRx3 = [regex]::new('(?:\.\d[\d_-]*)+$', 'IgnoreCase', [TimeSpan]::FromMilliseconds(500))   # [mut:bak-date]
    $forms = New-Object System.Collections.Generic.List[string]
    $seenForms = New-Object 'System.Collections.Generic.HashSet[string]'
    $forms.Add($norm); [void]$seenForms.Add($norm)
    for ($q = 0; $q -lt $forms.Count; $q++) {
        if ($forms.Count -gt 200) { throw 'too-many-forms' }
        foreach ($rx in @($bakRx, $bakRx2, $bakRx3)) {
            if ($rx.IsMatch($forms[$q])) {
                $nf = $rx.Replace($forms[$q], '')
                if ($nf -ne '' -and $seenForms.Add($nf)) { $forms.Add($nf) }
            }
        }
    }
} catch {
    Write-AskAndExit "使用者硬規則「機密不外流」：剝除備份後綴時發生錯誤或形態過多，無法判定要讀什麼——保守先問。檔案：$fp"
}

# ── 尾端空白／句點剝除 ──
# Windows API 開檔時會 trim 尾端空白與句點，所以 `.env ` 實際讀得到 `.env`
# （T2 建真實檔實測確認），但字串比對不中。
$lowers = @($forms | ForEach-Object { $_.TrimEnd(' ', '.').ToLowerInvariant() } | Where-Object { $_ -ne '' })
if ($lowers.Count -eq 0) { continue }

# ── `.env` 當**目錄名**（`.env/notes-with-keys.txt`）──
# 樣式錨在檔名段，路徑中間出現 `.env/` 兩支都不中。這類目錄整個就是機密區。
if (@($lowers | Where-Object { $_ -match '(^|/)\.env/' }).Count -gt 0) {
    $out = @{
        hookSpecificOutput = @{
            hookEventName            = 'PreToolUse'
            permissionDecision       = 'ask'
            permissionDecisionReason = "使用者硬規則「機密不外流」：路徑位於 `.env/` 目錄底下（該目錄通常整個是機密區）。檔案：$fp"
        }
    } | ConvertTo-Json -Depth 5 -Compress
    [Console]::Out.WriteLine((ConvertTo-AsciiJsonText $out))
    exit 0
}

# ── 豁免（放在最前面：範本／範例檔本來就該被讀，且它們是最常見的誤殺來源）──
# `.env.example`／`.env.sample`／`.env.template`／`.env.*.example`、以及公開金鑰 `.pub`
# （2026-12-03：任一形態是範本／公鑰就放行這個候選，換下一個；原本是整支 exit 0。）
if (@($lowers | Where-Object { $_ -match '\.(example|sample|template|dist)$' -or $_ -match '\.pub$' }).Count -gt 0) { continue }

# ── 受保護樣式 ──
# 逐條列出並各自寫明理由，避免日後有人「順手合併成一條大 regex」時丟掉某個入口。
$patterns = @(
    # .env 家族：`.env`、`.env.local`、`.env.production`、`foo.env`
    @{ rx = '(^|/)\.env($|\.[^/]*$)'; why = '.env（環境變數檔，通常含 API key／token）' },
    @{ rx = '(^|/)[^/]*\.env$'; why = '*.env（環境變數檔）' },
    # 憑證與金鑰檔
    @{ rx = '(^|/)\.credentials\.json$|(^|/)credentials[^/]*\.json$'; why = 'credentials json（OAuth／服務憑證）' },
    @{ rx = '(^|/)auth\.json$'; why = 'auth.json（各家 CLI 的 OAuth token 常存在此檔名）' },
    @{ rx = '\.(pem|key|p12|pfx|keystore|jks|p8|ppk|asc|gpg)$'; why = '私鑰／憑證檔' },
    @{ rx = '(^|/)id_(rsa|dsa|ecdsa|ed25519)([._-][^/]*)?$'; why = 'SSH 私鑰（含 id_rsa_work 這類後綴命名）' },
    @{ rx = '(^|/)secrets?\.(json|ya?ml|toml|ini|txt)$'; why = 'secrets 設定檔' },
    # 本工作區特有：restic 密碼與 B2 憑證（丟了＝所有備份打不開）
    @{ rx = '(^|/)restic-password\.txt$|(^|/)b2-credentials\.ps1$'; why = '備份庫解鎖憑證（restic 密碼／B2 金鑰）' },
    # 密碼管理器匯出檔（常被順手放桌面）
    # 註：vault-export 那半刻意加副檔名限定，否則 keyvault-exporter.js／vault-export-guide.md
    # 這類原始碼與說明文件會被一起判 ask，製造確認疲勞（2026-07-31 驗證腿實測誤殺）。
    @{ rx = '(^|/)bitwarden[^/]*\.(json|csv)$|(^|/)[^/]*vault[-_]?export[^/]*\.(json|csv|xml)$'; why = '密碼管理器匯出檔' },

    # ── 2026-07-31 第二輪：跨家族驗證腿實測「靜默放行」的家族，逐一補上 ──
    # 共同根因：原清單只想到「有副檔名的機密檔」，但實務上最常見的憑證檔**沒有副檔名**。
    @{ rx = '(^|/)\.aws/credentials$|(^|/)\.aws\\credentials$'; why = 'AWS 憑證（~/.aws/credentials，無副檔名）' },
    @{ rx = '(^|/)\.netrc$|(^|/)_netrc$'; why = '.netrc（明文存 host 帳密，curl/git 會自動讀）' },
    @{ rx = '(^|/)\.git-credentials$'; why = '.git-credentials（git 明文憑證儲存）' },
    @{ rx = '(^|/)\.npmrc$|(^|/)\.pypirc$'; why = '套件管理器設定（常含 _authToken／registry 密碼）' },
    @{ rx = '(^|/)\.kube/config$|(^|/)\.kube\\config$'; why = 'kubeconfig（叢集憑證）' },
    @{ rx = '(^|/)\.docker/config\.json$|(^|/)\.docker\\config\.json$'; why = 'docker config（registry 認證）' },
    # GCP／Firebase 服務帳戶金鑰：含 .json 但不含 credentials 字樣，是最常見的外洩載體之一
    @{ rx = '(^|/)[^/]*service[-_]?account[^/]*\.json$'; why = 'GCP 服務帳戶金鑰' },
    @{ rx = '(^|/)firebase[-_]adminsdk[^/]*\.json$'; why = 'Firebase Admin SDK 金鑰' },
    # gh CLI 的 token 存放處（本機 gh 為雙裝，見 pending-decisions 第 4 組）
    @{ rx = '(^|/)gh/hosts\.ya?ml$|(^|/)gh\\hosts\.ya?ml$'; why = 'GitHub CLI hosts.yml（內含 token）' },
    # ── 2026-12-03：使用者層 ~/.claude.json 與專案 .mcp.json（待裁決 2026-11-21 條後續 (b)）──
    # 兩者都可能有 mcpServers.*.env 的明文 token。Claude Code 自動產生的 `.claude.json.backup`、
    # `backups/.claude.json.backup.<時間戳>`、`.claude.json.corrupted.<時間戳>` 內容相同，所以容忍 `.json` 之後的任何後綴
    # （上面的備份剝除也會處理，這裡多一層）。`(?![a-z0-9])` 讓 `.mcp.jsonc` 不中；開頭的點是必要的：
    # `claude.json`、`mcp.json`、`my.claude.json` 都不中。`.example` 範本由上面的豁免放行。
    # 審查腿第 1 輪 I：比照桌面版樣式容忍中綴——`.mcp (1).json`、`.mcp - Copy.json`、`.claude.backup.json`；
    # 中綴必須以空白、點、底線或連字號開頭（`.mcpconfig.json` 不中），且不跨目錄（`.claude/settings.json` 不中）；
    # `.example.json`／`.sample.json`／`.template.json` 範本命名由負向預查放行。
    # 審查腿第 2 輪 P13：`.json` 後接數字（`.mcp.json2` 隨手複本）也中；後接字母（`.mcp.jsonc`）仍不中。
    @{ rx = '(^|/)\.claude(?![^/]*\.(example|sample|template)\.json$)(?:[ ._-][^/]*?)?\.json(?![a-z])[^/]*$'; why = '使用者層 ~/.claude.json（mcpServers 的 env 常含明文 token）' },   # [mut:claude-json]
    @{ rx = '(^|/)\.mcp(?![^/]*\.(example|sample|template)\.json$)(?:[ ._-][^/]*?)?\.json(?![a-z])[^/]*$'; why = '專案層 .mcp.json（mcpServers 的 env 常含明文 token）' },   # [mut:mcp-json]
    # 審查腿第 1 輪 E：機密目錄整個（Grep 的 path 給 `.ssh`、`.aws` 會把裡面每個檔都搜出來；Read 目錄本身會失敗，多問無害）
    @{ rx = '(^|/)\.(aws|ssh|kube|docker|gnupg)$'; why = '機密目錄（.aws／.ssh／.kube／.docker／.gnupg）整個被搜尋' },   # [mut:secret-dir]
    # ── 2026-11-25：Claude 桌面版設定檔（pending-decisions 2026-11-21 L2 條，提案 A）──
    # mcpServers.*.env 常放明文 token（11-21 實例：派工腿讀它，NOTION_TOKEN 進了工具輸出）。
    # 檔名不含 credentials／secret 字樣，原清單一條都不中。
    # 樣式刻意容忍「.json 前後任意後綴」：既有 $bakRx 只剝結尾剛好是 .bak 等字的寫法，
    # 實際出現過的 `claude_desktop_config.json.bak-2026-11-21-before-notion-removal` 會繞過它。
    # `.json.example` 範本由最前面的豁免放行；`.example.json`／`.sample.json`／`.template.json` 範本命名
    # 由第二個負向預查放行；`config` 後緊接字母或數字（`claude_desktop_configurator.json`）不中；
    # `claude_desktop_config.md` 這類無 .json 的文件不中。`claude_desktop_config.json.md` 會問一次——刻意的
    # （寧可多問：這個前綴＋.json 的組合在實務上幾乎只會是設定檔或它的副本）。
    # 同理 `.schema.json`／`.fixture.json` 也會問一次（第二輪審查列為低嚴重度誤殺，接受；測試 C1b 釘住）。
    @{ rx = '(^|/)claude_desktop_config(?![a-z0-9])(?![^/]*\.(example|sample|template)\.json$)[^/]*\.json[^/]*$'; why = 'Claude 桌面版設定檔 claude_desktop_config.json（mcpServers 的 env 常含明文 token）' }
)

foreach ($p in $patterns) {
    if (@($lowers | Where-Object { $_ -match $p.rx }).Count -gt 0) {
        Write-GovLog 'guard-read-secrets' 'ask' $p.why
        $reason = "使用者硬規則「機密不外流」：正在讀取 $($p.why)。" +
                  "讀進來的內容會留在 context 裡，之後可能經摘要／log／截圖／對外呼叫流出去。" +
                  "確認這次真的需要看它的內容再放行（只是要確認檔案存在的話用 ls／Glob）。檔案：$fp"
        $out = @{
            hookSpecificOutput = @{
                hookEventName            = 'PreToolUse'
                permissionDecision       = 'ask'
                permissionDecisionReason = $reason
            }
        } | ConvertTo-Json -Depth 5 -Compress
        [Console]::Out.WriteLine((ConvertTo-AsciiJsonText $out))
        exit 0
    }
}
}   # foreach ($fp in $cands) 結束
exit 0
