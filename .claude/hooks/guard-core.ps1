#!/usr/bin/env pwsh
# ============================================================
# guard-core.ps1 — 危險指令守門「純判定核心」
#
# 從 guard-bash.ps1 抽出的純判定邏輯。**實際共用者只有兩家**：
#   - Claude Code（guard-bash.ps1 → 本檔）
#   - Antigravity（.agents/antigravity-guard.ps1 shim → 本檔）
# ⚠️ **Codex 不共用**（2026-09-20 更正）：Codex 的執行期守門是 NO-GO
#   （`.governance/decisions/2026-07-26-phase4-codex-guard-nogo.md`），
#   它只有 pre-commit 機密掃描與散文規則。舊註解寫「Antigravity／Codex）共用」
#   是已被推翻的主張，且該句**回聲進了引證稽核的正控組**，讓子字串比對
#   自我確認、把已知錯誤判成 PASS（見 `.governance/reports/2026-09-19-citation-audit.md` §4）。
#   守門覆蓋的真相源是 `.governance/reports/coverage-matrix.md`（doctor 產生），不是本註解。
# **純函式、無副作用**：
#   - 不讀 stdin
#   - 不設 exit code
#   - 不輸出 hookSpecificOutput JSON
#   - 不寫 gov-log／不做 ask-flood 偵測
# 這些 I/O／可觀測性責任留在各 adapter shim（Claude 側見 guard-bash.ps1）。
#
# 對外唯一入口：
#   Get-GuardVerdict -Command <string>
#     -> @{ decision = 'deny' | 'ask' | 'pass'; why = <string> }
#
# 注意：'allow' 只存在於 Get-DeleteClassification 內部（安全刪除目標，
# 例如 node_modules），**不是**終結值——安全刪除仍要繼續往下掃描同一段
# 指令是否還有其他 DENY/ASK 樣式（例如「安全刪除 && 強推」不能因為前段
# 安全就整串放行）。
#
# Task 2（2026-07-25）：從 guard-bash.ps1 v3 完整移入判定邏輯（刪除分類、
# denyPatterns、askPatterns、inline 機密/env 特例），每個 Deny/Ask 呼叫點
# 改成 return（不 exit）。cmd 正規化（caret 剝除／黏連旗標／%VAR% disaster／
# verb-anywhere）尚未加入，於 task 3-6 逐條補上。
# ============================================================

# ──────────────────────────────────────────────────────────────
# 帶逾時的規則比對（2026-10-07，使用者裁定 2c-B，session 3be9ade0）
#
# 守門規則全在可被操縱的指令字串上跑 regex。10-07 一手量測：指數級（殼偵測的旗標量詞，約
# 130 字元推估超過 600 秒）、立方級（curl 上傳、wmic、git branch 等，16 KB 就超過 150 秒）、
# 平方級（約 15 條，63 KB 要 5 秒到推估 2 分鐘、200 KB 推估 4–21 分鐘）。hook 沒設 timeout，
# 預設 600 秒逾時＝fail-open，排在後面的規則全部失效。
#
# 這裡給每次規則比對一個時間上限（0.5 秒；正常指令每條比對是微秒級）。逾時回傳 'timeout'，
# 呼叫端照「該規則本身的處置」回傳——封鎖規則→deny、詢問規則→ask——也就是「判斷不了就當作
# 命中」；排除條件（例如 .env.example 豁免）逾時則當作「沒有排除」。這是兜底不是藉口：已知的
# 指數級／立方級規則已逐條改成線性（見各規則註解），平方級的逐條改寫排在 2a 正規化那一輪；
# 耗時由 test-guard-perf.ps1 釘住。本機制保證的是「再病態的輸入也不會讓守門逾時放行」。
# 不經過這裡的：刪除分類器（逐片段；前綴剝除有 32 圈上限）、Test-Wf* 的逐片段部分（只用 IndexOf）、
# 分支漂移判定；片段切分改成不帶 \s* 的純分隔符（Windows PowerShell 5.1 下才是線性，見該處註解）。
# 逾時命中的處置等級＝「最先逾時那條規則」的等級（例：git push 重複 63 KB 時先逾時的是 deny 級的
# 強推規則，所以回 deny；舊版是 52 秒後回 ask）。
# 這是本核心唯一的狀態：$script:GuardRxCache 只快取編譯後的 regex，不影響判定。
# ──────────────────────────────────────────────────────────────
if ($null -eq $script:GuardRxCache) { $script:GuardRxCache = @{} }

function Get-GuardRx {
    param([string]$Pattern)
    if ($null -eq $script:GuardRxCache) { $script:GuardRxCache = @{} }
    $rx = $script:GuardRxCache[$Pattern]
    if ($null -eq $rx) {
        $rx = New-Object System.Text.RegularExpressions.Regex($Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(500))
        $script:GuardRxCache[$Pattern] = $rx
    }
    return $rx
}

function Test-GuardRx {
    # 回傳 $true／$false；比對逾時回傳字串 'timeout'（在 if 裡為真＝當作命中）。
    # 2026-10-08（審查 A2-7）：任何例外（包括 regex 建構失敗）都當作判斷不了＝命中，不讓規則被靜默跳過。
    param([string]$Text, [string]$Pattern)
    try { return (Get-GuardRx $Pattern).IsMatch($Text) }
    catch { return 'timeout' }
}

function Test-GuardRxExcluded {
    # 排除條件用：只有「確定命中」才算排除；逾時＝沒有排除（往保守方向）。
    param([string]$Text, [string]$Pattern)
    return ((Test-GuardRx $Text $Pattern) -eq $true)
}

function Join-GuardHit {
    # 兩個條件都要成立（AND）：任一確定不成立＝不成立；否則任一逾時＝'timeout'；否則成立。
    param($A, $B)
    if ($A -eq $false -or $B -eq $false) { return $false }
    if ($A -is [string] -or $B -is [string]) { return 'timeout' }
    return $true
}

function Get-GuardRxWhy {
    # 規則因逾時而判定命中時，在理由後面註明是保守判定。
    param($Hit, [string]$Why)
    if ($Hit -is [string]) { return ($Why + '（此規則比對逾時，保守視為命中：指令過長或結構病態，請確認內容）') }
    return $Why
}

# ── MCP 設定檔讀取偵測的程序式輔助（2026-12-03，審查腿第 2 輪 P1／P2／P5）──
# 把成對引號的**內容**換成等長空白（引號字元本身保留），位置與原字串一一對應：在這份文字上找動詞
# （引號裡的英文單字不算動詞），再回原字串的同一段找檔名（檔名可以在引號裡）。
# 雙引號認 `\"` 與反引號跳脫；單引號認 PowerShell 的 `''` 雙寫。沒配對的引號原樣保留。逾時由呼叫端接住。
# -NoNewlineCross：引號範圍不准跨換行＝等同逐行各自處理（一次正規式完成；逐行呼叫 3000 行要 6 秒）。
function Get-McpQuoteBlanked {
    param([string]$Text, [switch]$NoNewlineCross)
    $rx = if ($NoNewlineCross) { Get-GuardRx ('"(?:[\\`][^\r\n]|[^"\\`\r\n])*"|' + "'(?:''|[^'\r\n])*'") }
          else { Get-GuardRx ('"(?:[\\`].|[^"\\`])*"|' + "'(?:''|[^'])*'") }
    return $rx.Replace($Text, [System.Text.RegularExpressions.MatchEvaluator] { param($m) $m.Value.Substring(0, 1) + (' ' * ($m.Length - 2)) + $m.Value.Substring($m.Length - 1) })
}
# Blanked 與 Orig 等長、位置對應。回傳 $true＝有讀 MCP 設定檔的形狀；動詞比對超過 500 次回 'timeout'（保守視為命中）。
#   (b) 動詞（前面是開頭／空白／; & | ( { ` = !）之後、同一段（不跨 ; | &，但 >& 與 &> 是重導向不算分隔）有檔名。
#   (d) 同一條管線（只以單一 | 串接）裡，檔名出現之後的某一段是「讀管線進來的檔案」的形狀：
#       `xargs … <動詞>`，或 PowerShell 的 Get-Content／gc／Select-String／sls（管線把檔案物件交過去＝讀內容）。
#       bash 的 `| head`、`| sort` 讀的是管線文字，不算。
function Test-McpProcRead {
    param([string]$Blanked, [string]$Orig, $VerbRx, $NameRx, $ReaderRx)
    # 前置過濾：整份文字根本沒有檔名就不可能命中（也免得長指令撞到動詞比對上限而誤判成要問）
    if (-not $NameRx.IsMatch($Orig)) { return $false }
    $sepRx = Get-GuardRx ';|\|\|?|(?<!>)&&?(?!>)'
    $sepIdx = New-Object System.Collections.Generic.List[int]
    $sepVal = New-Object System.Collections.Generic.List[string]
    foreach ($sm in $sepRx.Matches($Blanked)) { $sepIdx.Add($sm.Index); $sepVal.Add($sm.Value) }
    $sepIdx.Add($Blanked.Length); $sepVal.Add('')
    $p = 0; $n = 0
    foreach ($vm in $VerbRx.Matches($Blanked)) {
        $n++; if ($n -gt 500) { return 'timeout' }
        $st = $vm.Index + $vm.Length
        while ($sepIdx[$p] -lt $st) { $p++ }
        $en = $sepIdx[$p]
        if ($en -gt $st -and $NameRx.IsMatch($Orig.Substring($st, $en - $st))) { return $true }   # [mut:mcpcfg-blank]
    }
    $segStart = 0; $nameSeen = $false
    for ($k = 0; $k -lt $sepIdx.Count; $k++) {
        $segEnd = $sepIdx[$k]
        $os = $Orig.Substring($segStart, $segEnd - $segStart)
        $bs = $Blanked.Substring($segStart, $segEnd - $segStart)
        if ($nameSeen -and $ReaderRx.IsMatch($bs)) { return $true }   # [mut:mcpcfg-pipe]
        if ($NameRx.IsMatch($os)) { $nameSeen = $true }
        if ($sepVal[$k] -ne '|') { $nameSeen = $false }
        $segStart = $segEnd + $sepVal[$k].Length
    }
    return $false
}

function Invoke-GuardRxReplace {
    # 帶逾時的 -replace（不分大小寫）；逾時回傳 $null。
    param([string]$Text, [string]$Pattern, [string]$Replacement)
    try { return (Get-GuardRx $Pattern).Replace($Text, $Replacement) }
    catch { return $null }
}

# ──────────────────────────────────────────────────────────────
# 理由／日誌的金鑰遮罩（2026-11-09，乙組總審 nonBlocking「#8 S1」，F2）
#
# 問題：刪除分類器（1437／1438）、cmd 刪除家族（1615）等規則把整段指令原樣插進 why；
# 它們先於 #8 的 envkey 規則回傳，所以「NAME=金鑰 rm -rf 某目錄」的 why 帶著金鑰——why 會進 deny 的 stderr、ask 的確認框理由、
# governance-logs 的決策日誌，而 #8 自己的 why 明明寫「刻意不回顯金鑰」。
# 做法：在對外唯一入口 Get-GuardVerdict 的出口把 why 裡的金鑰換成固定遮罩字樣（判定與 why 類別開頭不動，D5 靠 why 開頭／關鍵字比對）。
# 金鑰樣式只有一份（Get-GuardKeyCs）：#8 的 envkey 規則與這裡共用，不會各改各的而漂移。
# 遮罩比 envkey 規則的「賦值位置」更寬：金鑰出現在任何位置都遮；比對尾端再多吃一段 [A-Za-z0-9_.-]*，
# 因為樣式只涵蓋金鑰的前綴（例：sk- 的樣式停在最後一個數字、JWT 的簽章段不在樣式內），不吃尾巴會洩出後半截；
# 私鑰區塊從 BEGIN 行遮到 END 行（沒有 END 就遮到字串結尾）。
# 遮罩本身逾時／出錯＝判斷不了＝不得原樣放出：保留第一個全形括號或冒號之前的類別字樣，其餘整段略去。
# 殘餘（明文）：沒有固定前綴的金鑰（Mistral、Z.ai 等）與執行期才組出的字串遮不到，與 #8 同一邊界。
# ──────────────────────────────────────────────────────────────
function Get-GuardKeyCs {
    return '(?-i:sk-ant-[A-Za-z0-9_-]{20,}|sk-(?=[A-Za-z0-9_-]{24})(?![a-z0-9_]*(?:-[a-z0-9_]*){2,}(?![A-Za-z0-9_-]))[A-Za-z_-]*[0-9]|gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|gsk_[A-Za-z0-9]{52}|eyJ[A-Za-z0-9_-]{18,}\.eyJ[A-Za-z0-9_-]{18,}|-{5}BEGIN [A-Z ]*PRIVATE KEY-{5})'
}

function Get-GuardKeyMask {
    return '‹已遮罩金鑰›'
}

function Protect-GuardSecrets {
    param([AllowNull()] [AllowEmptyString()] [string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $mask = Get-GuardKeyMask
    try {
        $t = (Get-GuardRx '(?-i:-{5}BEGIN [A-Z ]*PRIVATE KEY-{5})[\s\S]*?(?:(?-i:-{5}END [A-Z ]*PRIVATE KEY-{5})|$)').Replace($Text, $mask)
        $t = (Get-GuardRx ((Get-GuardKeyCs) + '[A-Za-z0-9_.-]*')).Replace($t, $mask)
        return $t
    } catch {
        $cut = $Text.IndexOfAny([char[]]@([char]0xFF08, [char]0xFF1A))
        $head = ''
        if ($cut -gt 0) { $head = $Text.Substring(0, $cut) }
        return ($head + '（內容無法安全遮罩，已略去）')
    }
}

# ──────────────────────────────────────────────────────────────
# 遞迴刪除指令的目標分級（posix rm 與 PowerShell 刪除家族）
#   回傳 'deny' / 'ask' / 'allow' / $null（此段落非刪除指令或非遞迴）
#   'allow' 非終結值——呼叫端仍要繼續掃描同一段指令的其他 DENY/ASK 樣式。
# ──────────────────────────────────────────────────────────────
function Get-DeleteClassification {
    param([string]$segment)

    $t = $segment.Trim().Trim('(', ')').Trim()
    # 剝除逃逸前綴到真正動詞（2026-07-11 紅隊實測穿透後擴充 A2a）：迴圈到穩定，讓
    # `env rm`/`timeout 5 rm`/`\rm`/`eval "rm …"`/`FOO=bar rm` 都露出 rm。
    # 殘留（已知漏、待 AST 層）：base64 解碼後執行、變數間接 `r=rm;$r`、printf|sh。
    $prev = $null
    $peel = 0
    while ($t -ne $prev) {
        # 2026-10-08（審查 A2-3）：每圈只剝一層前綴、每圈對整段做多次取代，前綴鏈很長時是 O(n²)
        # （200 KB 的 a=1 鏈在 5.1 要 56 秒）。合法指令不會有 32 層以上前綴；超過＝判斷不了，當作命中。
        $peel++
        if ($peel -gt 32) { return 'ask' }
        $prev = $t
        $t = $t.Trim().Trim('(', ')').Trim()
        $t = $t -replace '^\w+=("[^"]*"|''[^'']*''|\S*)\s+', ''                                  # FOO=bar
        $t = $t -replace '^(sudo|nohup|time|command|exec|env|busybox|toybox|stdbuf\s+\S+|nice(\s+-n\s+-?\d+)?)\s+', ''  # 裸 wrapper（busybox/toybox applet 前綴：2026-09-14 golden 抽測抓到）
        $t = $t -replace '^timeout(\s+(-{1,2}\S+|\d+[smhd]?))*\s+', ''                            # timeout [flags/時長…] cmd
        $t = $t -replace '^\\(?=\w)', ''                                                          # \rm -> rm
        $t = $t -replace '^(["''])([^"'']*?[\\/]s?bin[\\/]\w+(\.exe)?)\1(?=\s|$)', '$2'             # "C:/…/usr/bin/rm.exe" -rf → 先脫外層引號（2026-09-14 Windows 路徑變體，路徑含空白必帶引號）
        $t = $t -replace '^(?:[A-Za-z]:)?(?:[\\/][^\\/]*?)*?[\\/]s?bin[\\/](?=\w)', ''                # /bin/rm、/usr/bin/rm、/sbin/…、/c/Program Files/Git/usr/bin/rm、C:\…\usr\bin\rm.exe -> rm（2026-09-14 golden 抽測抓到：絕對路徑動詞直接放行）
        if ($t -imatch '^eval\s+') {                                                              # eval "rm …" -> rm …
            $t = ($t -replace '^eval\s+', '').Trim()
            if ($t -match '^"(.*)"$') { $t = $Matches[1] }
            elseif ($t -match "^'(.*)'$") { $t = $Matches[1] }
        }
    }
    $isPosixRm = $t -imatch '^rm(\.exe)?\s'
    $isPsRm    = $t -imatch '^(remove-item|ri|rd|rmdir|del|erase)\s'
    if (-not ($isPosixRm -or $isPsRm)) { return $null }

    $tokens = ($t -split '\s+') | Select-Object -Skip 1
    $flags = @(); $targets = @()
    $skipNext = $false
    foreach ($tok in $tokens) {
        if ($skipNext) { $targets += $tok.Trim('"', "'"); $skipNext = $false; continue }
        if ($tok -imatch '^-(path|literalpath)$') { $skipNext = $true; continue }
        if ($tok -match '^-') { $flags += $tok; continue }
        # cmd 式旗標（/s /q）只在 PS 刪除家族視為旗標；posix rm 的 / 開頭是絕對路徑
        if ($isPsRm -and $tok -match '^/[a-zA-Z]{1,2}$') { $flags += $tok; continue }
        $targets += $tok.Trim('"', "'")
    }
    $flagStr = $flags -join ' '

    # 遞迴判定：posix 的 -r/-R（含合併旗標）/--recursive；PS 的 -Recurse；cmd 的 /s
    $recursive = $false
    if ($isPosixRm) { $recursive = $flagStr -cmatch '-[a-zA-Z]*[rR]' -or $flagStr -imatch '--recursive' }
    if ($isPsRm)    { $recursive = $flagStr -imatch '-rec' -or $flagStr -imatch '(^|\s)/s(\s|$)' }
    if (-not $recursive) { return $null }

    if ($targets.Count -eq 0) { return 'ask' }

    $safeNames = '^(node_modules|dist|build|out|coverage|__pycache__|\.pytest_cache|\.ruff_cache|\.mypy_cache|\.cache|\.next|\.turbo|\.parcel-cache)$'
    $allSafe = $true
    foreach ($g in $targets) {
        $gg = $g
        if ($gg.Length -gt 1) { $gg = $gg.TrimEnd('/', '\'); if ($gg.Length -eq 0) { $gg = $g } }
        # 災難級目標：根目錄、家目錄、磁碟根（含 git-bash 的 /c）、整個目前目錄
        if ($gg -match '^(/|~|\$HOME|\$env:USERPROFILE|[A-Za-z]:|/[A-Za-z]|/\*|\*|\.|\.\.)$') { return 'deny' }
        if ($gg -imatch '^(/c/users/[^/]+|[A-Za-z]:\\users\\[^\\]+)[/\\]?$') { return 'deny' }
        # cmd 正規化 3/4（2026-07-25）：cmd 執行期把 %VAR% 展開成家目錄/磁碟根，但分類器靜態
        # 看到的是字面 token，會誤降成 ask。把已知高危環境變數視為 disaster（不降級）。
        if ($gg -imatch '^%(USERPROFILE|HOMEPATH|HOMEDRIVE|SystemDrive|SystemRoot|windir|PUBLIC|ALLUSERSPROFILE|ProgramData|ProgramFiles)%') { return 'deny' }
        if ($gg -imatch '^\$env:(USERPROFILE|HOMEPATH|SystemDrive|SystemRoot|windir)') { return 'deny' }
        $base = ($gg -split '[\\/]')[-1]
        $inScratchpad = $gg -imatch 'Temp[\\/]claude'
        if (-not (($base -imatch $safeNames) -or $inScratchpad)) { $allSafe = $false }
    }
    if ($allSafe) { return 'allow' }
    return 'ask'
}

# ──────────────────────────────────────────────────────────────
# WebFetch 預放行守門（2026-10-08 v2：整串語意＋只修真正的病因；session 3be9ade0）
#
# 演進：2026-10-02 R-M1 版把「腳本名出現在整串任何位置」與「呼叫形狀出現在整串任何位置」各自
# 比對再取交集；呼叫運算子的樣式 `(^|;|&&|\|\||\||&)\s*&(?=\s)` 會把 `&&` 拆成分隔符 `&`＋呼叫
# 運算子 `&`，於是任何用 `&&` 串接、某處提到腳本名的唯讀指令都被 deny（10-07 實測）。
# 10-07 第一版改成「名字與形狀在同一片段成立」，攻擊腿（9,911 案，新舊對照）證明逐片段判定丟掉
# 約 960 條舊版擋得住的寫法：變數間接（Set-Variable／sv／read／printf -v／大括號變數／+=／
# [string]$x=）、呼叫運算子接運算式（& (Get-Command …)、& (Join-Path …)）、管線跨片段
# （| ForEach-Object { pwsh -File $_ }）、指派寫在 ( { if $() 裡、msys /c/ 路徑被 cmd 正規化切開、
# 續行、splat、cd 進目錄再寫……逐條補是打地鼠，還引入新誤殺（grep 樣式內的 | 交替、markdown 表格、
# commit 訊息裡的分號）。
#
# v2（本版）改回整串語意——對變數間接、管線、運算式天然穩健——只修真正的病因：
#   ① 呼叫運算子只認「單一 &」：前面不是 & 或 >、後面不是 & 或 >（排除 &&、2>&1、&>）。
#   ② 補舊版漏擋：片段的指令字本身就是腳本檔路徑（直接寫路徑呼叫）、-FilePath、啟動器字樣
#      （iex／Invoke-Expression／Start-Process／Invoke-Command／Start-Job／Import-Module／
#      [scriptblock]::Create）、pwsh-preview／pwsh.cmd、wrapper 前綴（env／sudo／nohup／timeout…）。
#   ③ 目錄規則：寫入動詞補別名與常見 API（[System.IO.File]::*、node fs 寫入、下載工具、tar／unzip／
#      robocopy、.LastWriteTime=）；重導向改線性逐片段比位置，並把 >| >& &> 當重導向；另補「重導向
#      目標是變數」與「cd／pushd 進預放行目錄後重導向」兩種形狀。
#
# 代價（已知誤殺，保守方向，多數舊版就有）：腳本名與 -File 開關、行首 pwsh、啟動器字樣出現在同一條
# 指令的不同處（例：`Get-ChildItem -File; git log -- <腳本>`、`git log -- <腳本> && pwsh -c Get-Date`）、
# 目錄字面與寫入動詞出現在不同處（`ls <目錄> && cp a b`）、heredoc／markdown 某行以腳本檔路徑開頭，
# 都會 deny；避法是拆成兩條指令。F3（字面被拆開、萬用字元、編碼）仍靠腳本本身的 F5 互動閘門。
# ──────────────────────────────────────────────────────────────
# WebFetch 預放行守門的逐片段判定（2026-10-07，session 3be9ade0；10-08 v1 定稿＋(A) 補強）
#
# 舊版（2026-10-02 R-M1）把「腳本名出現在整串任何位置」與「呼叫形狀出現在整串任何位置」
# 各自比對再取交集，呼叫運算子的樣式 `(^|;|&&|\|\||\||&)\s*&(?=\s)` 又會把 `&&` 拆成
# 分隔符 `&`＋呼叫運算子 `&`：任何用 `&&` 串接、某處提到腳本名的唯讀指令都被 deny
# （10-07 實測 `cd x && git log -- <腳本>`、`git status && grep <腳本名>`）。目錄規則同樣
# 整串各自比對（`ls <目錄> && cp a b` 被誤殺），且重導向判定 `>{1,2}\s*[^;&|\r\n]*?<目錄>`
# 是二次方：含目錄字面＋大量 `>` 時 16 KB 6.9 秒、65 KB 88 秒、200 KB 超過 300 秒，排在
# 64 KB 長度保險之前，hook 600 秒逾時＝fail-open。
#
# 改法：名字與形狀必須在**同一片段**成立；片段沿用刪除分類器那套 $segments（以 ; && || |
# 單一 & 與換行切開）。單一 & 會被切段吃掉，所以 `& <路徑>`、`& { <路徑> }` 都變成「片段的
# 指令字就是腳本路徑」——這也補上舊版漏擋的直接寫路徑呼叫（相對／絕對路徑）。跨片段保留
# 變數間接：名字在指派片段，另一片段透過該變數呼叫或寫入（`$p='…'; & $p`、`$d="…"; Set-Content "$d\x"`）。
# 全部判定都是線性（片段切分、IndexOf、不回溯的簡單樣式），耗時由 test-guard-perf.ps1 釘住。
#
# 2026-10-08 v1 定稿（使用者裁定「v1 採用我的建議」）補三個定點繞法：
#   (a) cd 類指令進入預放行目錄後，後續片段的寫入（Test-WfDirWrite）；
#   (b) 讀腳本後在同一條管線交給直譯器＝執行腳本內容（Test-WfScriptInvoke）；
#   (c) Get-WfAssignedVar 補 Set-Variable／sv／New-Variable／nv、`${x}=`、`$x+=`、`[type]$x=`。
# 2026-10-08 (A)（跨家族複驗後，使用者裁定「依你建議 GO」）：
#   - 補回目錄規則對舊版的 21 條迴歸：Push-Location（原清單只有 pushd 別名）、bash `for d in <目錄>`、
#     續行（只給兩個 Wf 判定多看一個「接回視角」，見 Get-WfJoinedView；不再全域接回，否則段首錨定的
#     刪除分類器會看不到下一行）、hashtable splat（`@a`／`@_`，含跨行）、
#     `( $d=… )`／`& { $d=… }` 群組內的指派。
#   - 修 (a)／(b) 的漏洞與誤殺：目錄名須整段相符（claude-guard-webfetch2 不算）；`cd .`／相對子目錄
#     不重置；`cd $變數`（變數值含目錄）也算進入；cd 後的唯讀指令（grep、cat…）不看參數裡的動詞字；
#     (b) 改看同一條管線的資料流（中間夾 tr、Out-String 也抓；`;` 隔開沒有資料流不算）、直譯器含 `.exe`、
#     經 sudo／env／xargs 包一層、ForEach 區塊裡的 iex。
# 目錄規則（沒有 F5 備援）與腳本規則（有 F5 備援）在語料上對舊版的比較見 spec §8。
#
# 已知限制（維持）：A1 把換行正規化成分隔符，heredoc 內**行首**就是腳本路徑的那一行會被
# 當成呼叫而 deny；行中提到不受影響。避法：commit 訊息改用 `-F <檔案>`。經變數間接「讀取」
# 預放行目錄再寫到別處（`$d="…"; Copy-Item "$d\x" D:\backup\`）、cd 進該目錄後把檔案複製到別處，
# 都會被當成寫入而 deny（保守取捨）。字串比對擋不住「執行期才組出字面字串」的繞法（拼接、glob、
# 編碼、取物件）——這一層是摩擦＋稽核，腳本呼叫的真正閘門在 preapprove-webfetch.ps1 本體的 F5
# 互動式檢查；目錄寫入沒有結構性防線，殘餘風險由 12 小時上限與 never-dedup 安全網兜底。
# ──────────────────────────────────────────────────────────────
function Remove-WfOpeners {
    # 剝掉片段開頭的空白與 ( { $( @(（2026-10-08 V3b 複驗：$( 與 @( 前綴原本沒剝，PowerShell 子表達式內的
    # 「cat 腳本 | pwsh -」「$p=腳本; & $p」整段看不到，舊版 deny、新版 pass）。${x} 是變數，不剝。
    param([string]$Text)
    return [regex]::Replace($Text, '^(?:\s|[\$@]\(|[({])+', '')
}

function Get-WfCommandWord {
    # 片段的「指令字」：剝掉前導空白與 ( {、dot-source 的「. 」、PowerShell 的「$x = 」與 bash 的
    # 「X=值 」前綴，再取第一個 token（開頭是引號就取整段引號內容，含空白的路徑才不會被切斷）。
    # PowerShell 指派的右邊若是引號字面值，那是值不是指令（`$p = '<路徑>'` 不會執行），回空字串。
    param([string]$Segment)
    $s = $Segment
    for ($i = 0; $i -lt 8; $i++) {
        $before = $s
        $s = Remove-WfOpeners $s
        $m = [regex]::Match($s, '^\.\s+')
        if ($m.Success) { $s = $s.Substring($m.Length); continue }
        $m = [regex]::Match($s, '^\$(?:\w+:)?\w+\s*=(?!=)\s*')
        if ($m.Success) {
            $s = Remove-WfOpeners ($s.Substring($m.Length))
            if ($s.Length -gt 0 -and ($s[0] -eq [char]39 -or $s[0] -eq [char]34)) { return '' }
            continue
        }
        $m = [regex]::Match($s, '^[A-Za-z_]\w*=(?:"[^"]*"|''[^'']*''|\S*)(?:\s+|$)')
        if ($m.Success) { $s = $s.Substring($m.Length); continue }
        if ($s -eq $before) { break }
    }
    if ($s.Length -eq 0) { return '' }
    $q = $s[0]
    if ($q -eq [char]39 -or $q -eq [char]34) {
        $end = $s.IndexOf($q, 1)
        if ($end -lt 0) { return $s.Substring(1) }
        return $s.Substring(1, $end - 1)
    }
    return ([regex]::Match($s, '^\S+')).Value
}

function Get-WfLeafWord {
    # 片段的指令字只取路徑最後一節（C:\…\pwsh.exe → pwsh.exe）；指令字是 sudo／env／xargs 等包裝時，
    # 去掉包裝與其旗標再取一次（2026-10-08 (A)）。
    param([string]$Segment)
    $w = ((Get-WfCommandWord $Segment) -split '[\\/]')[-1]
    if ($w -imatch '^(sudo|env|xargs|nohup|time|command|exec|busybox)$') {
        $rest = ((Remove-WfOpeners $Segment) -replace '^\S+\s*', '') -replace '^(?:-\S*\s+)*', ''
        $w = ((Get-WfCommandWord $rest) -split '[\\/]')[-1]
    }
    return $w
}

function Get-WfLitIndex {
    # 字面在文字中「整段名稱」最後出現的位置：後面不能緊接英數、底線或連字號
    # （claude-guard-webfetch2 是另一個目錄，不算）。找不到回 -1。先用 IndexOf 過濾再跑 regex。
    param([string]$Text, [string]$Lit)
    if ($Text.IndexOf($Lit, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { return -1 }
    $ms = [regex]::Matches($Text, ([regex]::Escape($Lit) + '(?![\w-])'), 'IgnoreCase')
    if ($ms.Count -eq 0) { return -1 }
    return $ms[$ms.Count - 1].Index
}

function Get-WfJoinedView {
    # 續行接回的「額外視角」（2026-10-08 V2 複驗後改）：A1 已把換行換成「 ; 」，行尾反引號或反斜線緊接的那個
    # 「 ; 」原本是續行，接回成空白再切段。只給兩個 Wf 判定多看一次、取較嚴格者，不動其他規則——曾在 A1 之前
    # 全域接回，結果行尾是 Windows 路徑反斜線（PowerShell 裡根本不是續行）時，下一行被併進同一片段，段首錨定
    # 的刪除分類器看不到下一行的遞迴刪除（家目錄由 deny 變 pass，複驗腿實測 7 條）。沒有續行就回 $null。
    param([string]$Command)
    $j = $Command -replace '(?:`|\\) ; ', ' '
    if ($j -ceq $Command) { return $null }
    return @{ Command = $j; Segments = [regex]::Split($j, '(?:;|&&|\|\||\||&(?!&))') }
}

function Get-WfAssignedVar {
    # 片段裡的變數指派，回傳變數名陣列（可能 0、1 或多個）。涵蓋：
    #   bash 前綴指派（可多個：`FOO=bar a=1 p=腳本 cmd`、`export x=`）、bash `for x in …`（迴圈變數）、
    #   PowerShell `$x=`／`${x}=`／`$script:x=`／`$x+=`／`[type]$x=`、Set-Variable／sv／New-Variable／nv
    #   （具名 -Name 或位置第一引數）。
    # 開頭的 `(`／`{`／`$(`／`@(` 先剝掉：`( $d=… )`、`& { $d=… }`、`$( $p=… )` 的指派在群組裡。
    # 2026-10-08 V3b 複驗：原本只回第一個名字，`a=1 p=腳本` 與前置 `FOO=bar` 讓後面的指派失配（舊版 deny、新版 pass）。
    param([string]$Segment)
    $names = New-Object System.Collections.Generic.List[string]
    $s = Remove-WfOpeners $Segment
    for ($i = 0; $i -lt 16; $i++) {
        $m = [regex]::Match($s, '^(?:(?:export|local|readonly|declare(?:\s+-\w+)*)\s+)?([A-Za-z_]\w*)=(?:"[^"]*"|''[^'']*''|\S*)(?:\s+|$)')
        if (-not $m.Success) { break }
        $names.Add($m.Groups[1].Value); $s = $s.Substring($m.Length)
    }
    $m = [regex]::Match($s, '^(?:\[[\w.\[\]]+\]\s*)?\$\{?(?:\w+:)?(\w+)\}?\s*\+?=(?!=)')
    if ($m.Success) { $names.Add($m.Groups[1].Value); return $names.ToArray() }
    $m = [regex]::Match($s, '^(?:set-variable|sv|new-variable|nv)\b[^;&|]*?(?:-name\s+)?[''"]?\$?(\w+)', 'IgnoreCase')
    if ($m.Success -and $m.Groups[1].Value) { $names.Add($m.Groups[1].Value); return $names.ToArray() }
    $m = [regex]::Match($s, '^for\s+([A-Za-z_]\w*)\s+in\b')
    if ($m.Success) { $names.Add($m.Groups[1].Value) }
    return $names.ToArray()
}
function Test-WfFileArg {
    # 片段裡有沒有 -File／-FilePath（含 -File:值、ArgumentList 陣列 '-File','值'），且其值含 $Needle。
    param([string]$Segment, [string]$Needle)
    $toks = [regex]::Split($Segment, '[\s,]+')
    for ($i = 0; $i -lt $toks.Count; $i++) {
        $t = $toks[$i].Trim([char]39, [char]34, [char]'(', [char]')', [char]'@')
        $m = [regex]::Match($t, '^-file(?:path)?(?::(.*))?$', 'IgnoreCase')
        if (-not $m.Success) { continue }
        $val = $m.Groups[1].Value
        if (-not $val -and ($i + 1) -lt $toks.Count) { $val = $toks[$i + 1].Trim([char]39, [char]34) }
        if ($val -and $val.IndexOf($Needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    }
    return $false
}

function Test-WfScriptInvoke {
    # 原文切段判一次；有續行時再用接回視角判一次（取較嚴格者，見 Get-WfJoinedView）。
    param([string]$Command, [string[]]$Segments)
    if (Test-WfScriptInvokeCore -Command $Command -Segments $Segments) { return $true }
    $jv = Get-WfJoinedView $Command
    return ($null -ne $jv -and (Test-WfScriptInvokeCore -Command $jv.Command -Segments $jv.Segments))
}

function Test-WfScriptInvokeCore {
    # 預放行腳本的呼叫形狀（任一成立即 $true）：同一片段裡 ①指令字就是腳本路徑 ②指令字是
    # pwsh／powershell ③指令字是啟動器（Start-Process、iex、Invoke-Command…）④[scriptblock]::Create
    # ⑤-File／-FilePath 的值是腳本路徑；或經變數間接（名字在指派片段、該變數在別的片段被引用，
    # 且整串指令有任何呼叫形狀）；或 (b) 讀腳本後在同一條管線交給直譯器。
    param([string]$Command, [string[]]$Segments)
    $name = 'preapprove-webfetch'
    $ci = [System.StringComparison]::OrdinalIgnoreCase
    if ($Command.IndexOf($name, $ci) -lt 0) { return $false }
    # (A) 片段數上限：含腳本名、又切出 2000 段以上的指令只可能是病態輸入（正常指令頂多數十段）。
    # 逐段判定的成本與段數成正比（5.1 下每段數十微秒到毫秒），超過上限直接保守判定命中——只會更嚴、
    # 不會因此放行，也讓耗時有上界（複驗腿 10-08 量到含字面的長片段串在 5.1 下明顯變慢）。
    if ($Segments.Count -gt 2000) { return $true }
    # fix (b)（10-08；(A) 改看資料流）：`cat <腳本> | pwsh -`、`gc <腳本> | iex`、`cat <腳本> | tr … | pwsh.exe`。
    # $Segments 把 | 和 ; 一起切掉、看不出管線關係，這裡另外只用非管線分隔符切成多條管線、每條再用 | 切段：
    # 讀到腳本的那段之後，同一條管線內任一段的指令字是直譯器（含 .exe、包一層 sudo／env／xargs），或是非過濾類
    # 指令在區塊裡呼叫 iex（`% { iex $_ }`），即判定。過濾類（grep、Select-String…）的 iex 只是搜尋字樣，不算。
    $readRx = '^(cat|type|gc|get-content|more|less|tac|bat|nl|head|tail|sed|awk|ls|dir|gci|get-childitem|get-item|gi|find|realpath|readlink)$'
    $interpRx = '^(pwsh(-preview)?|powershell|bash|sh|zsh|dash|ksh|cmd|python3?|node)(\.exe)?$|^(iex|invoke-expression)$'
    $filterRx = '^(grep|egrep|fgrep|rg|ag|findstr|select-string|sls|sort|sort-object|uniq|wc|head|tail|more|less|cut|tr|select-object|where-object)$'
    foreach ($pl in [regex]::Split($Command, '(?:;|&&|\|\||&(?!&))')) {
        if ($pl.IndexOf('|') -lt 0) { continue }
        $read = $false
        foreach ($st in ($pl -split '\|')) {
            if (-not $read) {
                if ($st.IndexOf($name, $ci) -lt 0) { continue }
                if ((Get-WfLeafWord $st) -imatch $readRx) { $read = $true }
                continue
            }
            $w = Get-WfLeafWord $st
            if ($w -imatch $interpRx) { return $true }
            if ($w -notmatch $filterRx -and $st -imatch '\b(iex|invoke-expression)\b|\b(pwsh(-preview)?|powershell)(\.exe)?\s+-(f|file|c|command)\b') { return $true }
        }
    }
    $launch = '^(start-process|saps|start|invoke-expression|iex|invoke-command|icm|start-job|sajb|start-threadjob|import-module|ipmo)$'
    $shell = '^(pwsh(-preview)?|powershell)(\.exe)?$'
    $vars = New-Object System.Collections.Generic.List[string]
    foreach ($seg in $Segments) {
        if ($seg.IndexOf($name, $ci) -lt 0) { continue }
        foreach ($vn in @(Get-WfAssignedVar $seg)) { $vars.Add($vn) }
        $word = Get-WfCommandWord $seg
        if ($word.IndexOf($name, $ci) -ge 0) { return $true }
        $leaf = ($word -split '[\\/]')[-1]
        if ($leaf -imatch $shell -or $word -imatch $launch) { return $true }
        if ($seg -imatch '\[scriptblock\]::create') { return $true }
        if (Test-WfFileArg $seg $name) { return $true }
    }
    if ($vars.Count -eq 0) { return $false }
    if ($vars.Count -gt 16) { return $true }   # 過多含腳本名的變數指派：靜態判定不可靠，保守擋
    # 跨片段：腳本名在變數指派裡、該變數在別的片段被引用，且整串指令有任何呼叫形狀（單一 &
    # 呼叫運算子、行首 dot-source、pwsh／powershell、啟動器、-File、[scriptblock]::Create）。
    # 刻意比逐片段寬：單一 & 已被切段吃掉，`& ".governance/bin/$n"`、`& (Join-Path … $n)` 這類
    # 呼叫在片段裡看不出來（guard-cases 的 bypass-script-name-backtick 就是這個形狀）。`&&` 不算。
    $invokeAnyRx = '(?<!&)&(?!&)|(^|[;|]|&&|\|\|)\s*\.\s+|(^|[\s;|&(''"])(pwsh|powershell)(\.exe)?\b' +
                   '|\b(start-process|saps|invoke-expression|iex|invoke-command|icm|start-job|sajb|start-threadjob|import-module|ipmo)\b' +
                   '|(^|[\s''",])-file(path)?\b|\[scriptblock\]::create'
    foreach ($seg in $Segments) {
        foreach ($v in $vars) {
            $ref = '\$\{?(?:\w+:)?' + [regex]::Escape($v) + '(?!\w)'
            if ($seg -inotmatch $ref) { continue }
            if (@(Get-WfAssignedVar $seg) -contains $v) { continue }
            return ($Command -imatch $invokeAnyRx)
        }
    }
    return $false
}

function Test-WfDirWrite {
    # 原文切段判一次；有續行時再用接回視角判一次（取較嚴格者，見 Get-WfJoinedView）。
    param([string]$Command, [string[]]$Segments)
    if (Test-WfDirWriteWhole -Command $Command -Segments $Segments) { return $true }
    if (Test-WfDirWriteCore -Command $Command -Segments $Segments) { return $true }
    $jv = Get-WfJoinedView $Command
    return ($null -ne $jv -and (Test-WfDirWriteCore -Command $jv.Command -Segments $jv.Segments))
}

function Test-WfDirWriteCore {
    # 預放行目錄的寫入形狀（任一成立即 $true）：同一片段裡有寫入動詞／API，或第一個 > 出現在
    # 目錄字面之前（＝重導向目標含目錄；只比位置，線性）；或經變數間接（目錄在指派片段，另一
    # 片段引用該變數〔含 splat 的 @var〕且有寫入動詞，或 > 出現在該變數的引用之前）；或 (a) cd 進該
    # 目錄後的寫入；或 hashtable 字面值含目錄、之後以 splat 展開到寫入動詞。目錄字面一律要整段名稱相符。
    param([string]$Command, [string[]]$Segments)
    $lit = 'claude-guard-webfetch'
    $ci = [System.StringComparison]::OrdinalIgnoreCase
    if ($Command.IndexOf($lit, $ci) -lt 0) { return $false }
    if ($Segments.Count -gt 2000) { return $true }   # 片段數上限，理由同 Test-WfScriptInvoke
    # 片段任何位置出現就算的寫入動詞維持原清單；mv、ni、ln、dd 等別名只在「指令字」位置才算（$writeWordRx），
    # 否則讀取檔名含 install、move 的檔也會被擋（V2 複驗腿實測 25 條良性讀取新擋 18 條）。
    $verbRx = '\b(set-content|out-file|add-content|new-item|copy-item|move-item|rename-item|clear-content|set-itemproperty|mklink|tee|cp|copy|touch)\b' +
              '|\[io\.file\]::write\w*' +
              '|\bopen\s*\(' +
              '|\(get-item[^)]{0,512}\)\.lastwritetime\s*='
    # (A) hashtable splat（write-array-splat、ml-dir-splat 實測漏擋）：hashtable 字面值內含目錄（單行或跨行；
    # A1 已把換行換成 ; ，hashtable 會被切成好幾段），之後任一片段有寫入動詞且用 splat（@var 或 @_）展開。
    # 逐一找 @{ 與其後第一個 }，掃描位置只前進不回頭（線性，不用 regex 免得病態輸入二次方）。
    $p = 0
    while (($p = $Command.IndexOf('@{', $p)) -ge 0) {
        $close = $Command.IndexOf('}', $p + 2)
        if ($close -lt 0) { break }
        if ((Get-WfLitIndex $Command.Substring($p, $close - $p) $lit) -ge 0) {
            foreach ($seg in $Segments) { if ($seg -imatch $verbRx -and $seg -match '@(?:_|\w+)') { return $true } }
            break
        }
        $p = $close + 1
    }
    # 先收集「指派值含目錄字面」的變數（給 cd $var 與跨片段引用用）
    $vars = New-Object System.Collections.Generic.List[string]
    foreach ($seg in $Segments) {
        if ((Get-WfLitIndex $seg $lit) -lt 0) { continue }
        foreach ($vn in @(Get-WfAssignedVar $seg)) { if (-not $vars.Contains($vn)) { $vars.Add($vn) } }
    }
    if ($vars.Count -gt 16) { return $true }   # 過多含目錄字面的變數指派：靜態判定不可靠，保守擋
    $varRefRx = $null
    if ($vars.Count -gt 0) { $varRefRx = '[\$@]\{?(?:\w+:)?(?:' + (($vars | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?!\w)' }
    # fix (a)（10-08；(A) 修漏洞與誤殺）：cd／chdir／pushd／Push-Location／Set-Location／sl 進入該目錄
    # （整段名稱相符，或引用值含目錄的變數）後，後續片段對相對目標的寫入就落在該目錄裡。之後 cd 到
    # 絕對路徑、..、~、$、%、- 或 popd／Pop-Location 才算離開；`cd .`、`cd 子目錄` 仍在裡面。進入後：
    # 指令字是寫入動詞（含包一層 sudo／env／xargs）、sed -i、或重導向到相對目標＝寫進該目錄；指令字是
    # 唯讀類（grep、cat…）且沒有 $(…)／反引號指令替換時，不看參數裡的動詞字（grep cp、cat copy.txt 不誤殺）；
    # 其餘指令字照舊看整段動詞。
    $cdRx = '^(cd|chdir|pushd|push-location|set-location|sl)$'
    $popRx = '^(popd|pop-location)$'
    $writeWordRx = '^(set-content|sc|out-file|add-content|ac|new-item|ni|copy-item|cpi|cp|copy|move-item|mi|mv|move|rename-item|rni|ren|rename|clear-content|clc|set-itemproperty|mklink|ln|tee|tee-object|touch|dd|install|robocopy|xcopy|expand-archive)$'
    $readOnlyRx = '^(grep|egrep|fgrep|rg|ag|findstr|select-string|sls|cat|type|gc|get-content|more|less|head|tail|wc|ls|dir|gci|get-childitem|get-item|gi|test-path|resolve-path|echo|write-output|write-host|select-object|where-object|sort|sort-object|uniq|diff|compare-object|measure-object)$'
    $cdInto = $false
    foreach ($seg in $Segments) {
        $w = Get-WfLeafWord $seg
        if ($w -imatch $cdRx) {
            if ((Get-WfLitIndex $seg $lit) -ge 0 -or ($varRefRx -and $seg -match $varRefRx)) { $cdInto = $true; continue }
            if ($cdInto) {
                $arg = ((Remove-WfOpeners $seg) -replace '^\S+\s*', '').Trim().Trim([char]39, [char]34)
                $arg = $arg -replace '^-(?:literal)?path\s+', ''
                if (-not $arg -or $arg -match '^(?:\.\.|[\\/~$%-])' -or $arg -match '^[A-Za-z]:') { $cdInto = $false }
            }
            continue
        }
        if ($w -imatch $popRx) { $cdInto = $false; continue }
        if (-not $cdInto) { continue }
        if ($w -imatch $writeWordRx) { return $true }
        if ($w -ieq 'sed' -and $seg -imatch '\s-i') { return $true }
        $readOnly = ($w -imatch $readOnlyRx) -and ($seg -notmatch '\$\(|`')
        if (-not $readOnly -and $seg -imatch $verbRx) { return $true }
        $gt = $seg.IndexOf('>')
        if ($gt -ge 0) {
            $after = $seg.Substring($gt).TrimStart([char]'>', [char]' ', [char]'&', [char]'1', [char]'2')
            if ($after -and $after -notmatch '^(?:[A-Za-z]:|\\\\|/|\$null\b|nul\b)') { return $true }
        }
    }
    foreach ($seg in $Segments) {
        $at = Get-WfLitIndex $seg $lit
        if ($at -lt 0) { continue }
        if ($seg -imatch $verbRx) { return $true }
        if ((Get-WfLeafWord $seg) -imatch $writeWordRx) { return $true }   # 別名動詞只認指令字位置
        $gt = $seg.IndexOf('>')
        if ($gt -ge 0 -and $gt -lt $at) { return $true }
    }
    if ($vars.Count -eq 0) { return $false }
    foreach ($seg in $Segments) {
        foreach ($v in $vars) {
            $refs = [regex]::Matches($seg, ('[\$@]\{?(?:\w+:)?' + [regex]::Escape($v) + '(?!\w)'), 'IgnoreCase')
            if ($refs.Count -eq 0) { continue }
            if (@(Get-WfAssignedVar $seg) -contains $v) { continue }
            if ($seg -imatch $verbRx) { return $true }
            if ((Get-WfLeafWord $seg) -imatch $writeWordRx) { return $true }
            $gt = $seg.IndexOf('>')
            if ($gt -ge 0 -and $gt -lt $refs[$refs.Count - 1].Index) { return $true }
        }
    }
    return $false
}

# (U′)（2026-10-08，使用者裁定『依你建議執行』）：目錄寫入的「整串」判定，取自 v2（hooks-dev），只改三處——函式改名、
# 目錄字面改成『整段名稱』比對（claude-guard-webfetch2 是另一個目錄，不算）。目錄規則沒有 F5 備援，與逐片段判定
# （Test-WfDirWriteCore）取聯集：任一命中即判寫入——對現行正式版零迴歸，又保留逐片段多擋的形狀。代價：同一條指令
# 既提到預放行目錄、又出現任何寫入動詞字（含檔名或參數裡的字）時會誤殺，見 spec §8。
function Test-WfDirWriteWhole {
    # 預放行目錄的寫入形狀：目錄字面出現在整串任何位置，且 ①整串任何位置有寫入動詞／API，或 ②某片段裡
    # 第一個 > 出現在目錄字面之前（>| >& &> 先當成 >），或 ③有以變數為目標的重導向（排除 $null），
    # 或 ④某片段 cd／pushd／Set-Location 進該目錄、整串又有實際重導向 → $true。
    param([string]$Command, [string[]]$Segments)
    $lit = 'claude-guard-webfetch'
    $ci = [System.StringComparison]::OrdinalIgnoreCase
    if ($Command.IndexOf($lit, $ci) -lt 0) { return $false }
    $verbRx = '\b(?:set-content|sc|out-file|add-content|ac|new-item|ni|copy-item|cpi|copy|cp|move-item|mi|mv|move|rename-item|rni|ren|clear-content|clc|set-itemproperty|mklink|tee|tee-object|touch|tar|unzip|expand-archive|robocopy|xcopy)\b' +
              '|\[(?:system\.)?io\.file\]::\w+' +
              '|\b(?:writefile|appendfile|copyfile|renamefile|createwritestream)(?:sync)?\b' +
              '|\bopen\s*\(' +
              '|\.lastwritetime(?:utc)?\s*=' +
              '|\b(?:curl|wget|iwr|invoke-webrequest|irm|invoke-restmethod)\b' +
              '|--work-tree\b'
    if (Test-GuardRx $Command $verbRx) { return $true }
    $r = Invoke-GuardRxReplace $Command '>\||>&(?!\d)|&>' '> '
    if ($null -eq $r) { return $true }
    foreach ($rs in ($r -split '(?:;|&&|\|\||\||&(?!&))')) {
        $at = $rs.LastIndexOf($lit, $ci)
        if ($at -lt 0) { continue }
        $gt = $rs.IndexOf('>')
        if ($gt -ge 0 -and $gt -lt $at) { return $true }
    }
    if (Test-GuardRx $Command '>\s*["'']?\$(?!null\b)\{?\w') { return $true }
    $cdHit = Test-GuardRx $Command '(?:^|[;|({]|&&|\|\|)\s*(?:cd|pushd|chdir|set-location|sl|push-location)\b[^;&|]*claude-guard-webfetch'
    if ($cdHit) { $cdHit = Join-GuardHit $cdHit (Test-GuardRx $Command '>(?!\s*["'']?(?:\$null|/dev/null|nul)\b)(?!&\d)') }
    if ($cdHit) { return $true }
    return $false
}

# ──────────────────────────────────────────────────────────────
# P-2（2026-11-07，runaway-process-prevention 規格 Task 2.1）：互動直譯器啟動規則
#
# 【為什麼】10-19 事故：Claude Code 的 Bash／PowerShell 工具給子程序的 stdin 是 NUL，Python 3.13 以上
# 在「不帶腳本、單獨連字號、或沒有資料餵入」時進互動 REPL，讀 NUL 永遠回空、無限空轉（一支 python
# 空轉 4 天寫了 230 GB）。全域 env PYTHON_BASIC_REPL=1 帶 -I／-E 時無效，所以本規則不看那些旗標。
#
# 【判定】以「段」（| ; && || & 換行，引號內不切）為單位，指令位置的 leaf（去路徑、去 .exe、不分大小寫）
# 是 python／python3／pythonN／pythonN.N／pythonw／py，或 uv／pipx／poetry／pipenv 的 run 之後的第一個
# token，前面可有 timeout／nohup／env（含 X=Y）／exec／command／nice／time 前綴與 then／do 等關鍵字。
# 該段同時符合 → deny：沒有腳本路徑引數、沒有 -c、沒有 -m、沒有 --version／-V／-h／--help；
# 沒有左側管線；沒有一般檔 < 重導（/dev/null 與 nul 視為無資料）；沒有非空 heredoc／here-string。
# 其他旗標（-I -E -q -u -X -W -B -O -s -S -i；py 的 -3／-3.14）不改變判定。左側是 xargs／find -exec
# 時 leaf 不是 python 所以自然放行；PowerShell 的 `$x | python -` 有左側管線，放行。
#
# 【空 heredoc 要在 A1 之前判】A1 會把換行換成「 ; 」，heredoc 本體與界定行就分不清了；所以本規則拿
# 原始字串自己掃（Get-IiSegments），不經 A1；空 body＝界定行緊接在標記行後（或標記後沒有任何行）；
# 只有註解或空白行的 body 算非空（照規格放行）。
#
# 【與其他 deny 的優先序（M2，2026-11-07）】Get-GuardVerdictSingle 先跑其餘全部規則（Core），Core 判 deny
# 就以 Core 為準——why 類別（例如「程序終止」）決定 guard-bash 要不要計 D5 與不回顯原文，不能被本規則
# 蓋掉；Core 不是 deny 才輪到本規則（deny 勝過 Core 的 ask／allow）。
#
# 【殼包裹】`bash -c '…'` 內層由 Get-GuardVerdict 的 Expand-ShellWrapper 展開後再走一次本規則。
# 【fail-open（刻意）】本規則任何例外／超過 30000 字元都回 $null：這是防事故的規則不是安全邊界，
# 判不了就放行好過把所有含 python 字樣的指令都擋掉（與逾時＝命中的安全類規則不同）。
# 【已知限制】變數程式名（$p=python; $p -）、命令替換、寫成 .sh 再跑、node child_process spawn：
# 字面比對看不到（guard-cases 有 known- 前綴案例釘住）。
# ──────────────────────────────────────────────────────────────
function Get-IiSegments {
    # 回傳 List：每項 @{ text; pipe }。pipe＝此段左側是單一 |（stdin 來自管線）。heredoc 標記換成
    # @@HDNE@@（非空本體）或 @@HDEMPTY@@（空本體）；here-string 換成 @@HERESTR@@。
    param([string]$Text)
    $t = $Text.Replace("`r`n", "`n").Replace("`r", "`n")
    $n = $t.Length
    $segs = New-Object System.Collections.Generic.List[object]
    $hds = New-Object System.Collections.Generic.List[object]
    $pending = New-Object System.Collections.Generic.List[object]
    $sb = New-Object System.Text.StringBuilder
    $curPipe = $false
    $quote = [char]0
    $sq = [char]39
    $dq = [char]34
    $bs = [char]92
    $bt = [char]96
    $nl = [char]10
    $i = 0
    while ($i -lt $n) {
        $c = $t[$i]
        if ($quote -ne [char]0) {
            [void]$sb.Append($c)
            if ($quote -ceq $dq -and ($c -ceq $bs -or $c -ceq $bt) -and ($i + 1) -lt $n) { $i++; [void]$sb.Append($t[$i]) }
            elseif ($c -ceq $quote) { $quote = [char]0 }
            $i++
            continue
        }
        if ($c -ceq $sq -or $c -ceq $dq) { $quote = $c; [void]$sb.Append($c); $i++; continue }
        if ($c -ceq $bs -or $c -ceq $bt) {
            if (($i + 1) -lt $n) {
                if ($t[$i + 1] -ceq $nl) { $i += 2; continue }
                [void]$sb.Append($c); [void]$sb.Append($t[$i + 1]); $i += 2; continue
            }
            [void]$sb.Append($c); $i++; continue
        }
        if ($c -ceq '#' -and ($sb.Length -eq 0 -or [char]::IsWhiteSpace($sb[$sb.Length - 1]))) {
            while ($i -lt $n -and $t[$i] -cne $nl) { $i++ }
            continue
        }
        if ($c -ceq '<') {
            if (($i + 1) -lt $n -and $t[$i + 1] -ceq '<') {
                if (($i + 2) -lt $n -and $t[$i + 2] -ceq '<') { [void]$sb.Append(' @@HERESTR@@ '); $i += 3; continue }
                $j = $i + 2
                $strip = $false
                if ($j -lt $n -and $t[$j] -ceq '-') { $strip = $true; $j++ }
                while ($j -lt $n -and ($t[$j] -ceq ' ' -or $t[$j] -ceq [char]9)) { $j++ }
                $delim = ''
                if ($j -lt $n -and ($t[$j] -ceq $sq -or $t[$j] -ceq $dq)) {
                    $qc = $t[$j]; $j++
                    $e = $t.IndexOf($qc, $j)
                    if ($e -lt 0) { $e = $n }
                    $delim = $t.Substring($j, $e - $j)
                    $j = [Math]::Min($n, $e + 1)
                } else {
                    $k = $j
                    while ($k -lt $n -and ' ;|&<>()'.IndexOf($t[$k]) -lt 0 -and $t[$k] -cne $nl -and $t[$k] -cne [char]9) { $k++ }
                    $delim = $t.Substring($j, $k - $j)
                    $j = $k
                }
                if ($delim.Length -gt 0) {
                    $hd = @{ delim = $delim; strip = $strip; nonEmpty = $false }
                    $hds.Add($hd)
                    $pending.Add($hd)
                    [void]$sb.Append(' @@HD' + ($hds.Count - 1) + '@@ ')
                    $i = $j
                    continue
                }
            }
            [void]$sb.Append($c); $i++; continue
        }
        $sep = $null
        if ($c -ceq ';') { $sep = 'semi'; $i++ }
        elseif ($c -ceq '&') {
            $prev = if ($sb.Length -gt 0) { $sb[$sb.Length - 1] } else { [char]0 }
            $next = if (($i + 1) -lt $n) { $t[$i + 1] } else { [char]0 }
            if ($prev -ceq '>' -or $prev -ceq '<' -or $next -ceq '>') { [void]$sb.Append($c); $i++; continue }
            if ($next -ceq '&') { $sep = 'and'; $i += 2 } else { $sep = 'bg'; $i++ }
        }
        elseif ($c -ceq '|') {
            if (($i + 1) -lt $n -and $t[$i + 1] -ceq '|') { $sep = 'or'; $i += 2 }
            else { $sep = 'pipe'; $i++; if ($i -lt $n -and $t[$i] -ceq '&') { $i++ } }
        }
        elseif ($c -ceq $nl) {
            $sep = 'nl'
            if ($pending.Count -gt 0) {
                $pos = $i + 1
                foreach ($hd in $pending) {
                    $cnt = 0
                    while ($pos -lt $n) {
                        $e = $t.IndexOf($nl, $pos)
                        if ($e -lt 0) { $e = $n }
                        $line = $t.Substring($pos, $e - $pos)
                        $pos = $e + 1
                        if ($hd.strip) { $line = $line.TrimStart([char]9) }
                        if ($line -ceq $hd.delim) { break }
                        $cnt++
                    }
                    $hd.nonEmpty = ($cnt -gt 0)
                }
                $pending.Clear()
                $i = $pos
            } else { $i++ }
        }
        if ($null -ne $sep) {
            $txt = $sb.ToString()
            [void]$sb.Clear()
            if ($txt.Trim().Length -gt 0) { $segs.Add(@{ text = $txt; pipe = $curPipe }) }
            $curPipe = ($sep -ceq 'pipe')
            continue
        }
        [void]$sb.Append($c)
        $i++
    }
    $txt = $sb.ToString()
    if ($txt.Trim().Length -gt 0) { $segs.Add(@{ text = $txt; pipe = $curPipe }) }
    for ($h = 0; $h -lt $hds.Count; $h++) {
        $rep = if ($hds[$h].nonEmpty) { '@@HDNE@@' } else { '@@HDEMPTY@@' }
        foreach ($s in $segs) { $s.text = $s.text.Replace('@@HD' + $h + '@@', $rep) }
    }
    return , $segs
}

function Get-IiLeaf {
    param([string]$Token)
    $x = $Token.Trim([char]34, [char]39)
    $x = ($x -split '[\\/]')[-1].ToLowerInvariant()
    if ($x.EndsWith('.exe')) { $x = $x.Substring(0, $x.Length - 4) }
    return $x
}

function Test-IiSegment {
    # 此段是不是「沒有資料餵入、也沒有腳本／-c／-m／版本旗標」的直譯器啟動？是回描述字串，否回 $null。
    param([string]$Text, [bool]$LeftPipe)
    $s = $Text.Trim()
    $s = [regex]::Replace($s, '^(?:[\s({]|\$\()+', '')
    $s = $s.TrimEnd([char]41, [char]125, [char]32, [char]9)
    if ($s.Length -eq 0) { return $null }
    $toks = [regex]::Matches($s, '(?:"[^"]*"|''[^'']*''|[^\s"''])+')
    # 1. 剝掉重導向，記錄有沒有資料餵入
    $av = New-Object System.Collections.Generic.List[string]
    $data = $false
    for ($k = 0; $k -lt $toks.Count; $k++) {
        $tk = $toks[$k].Value
        if ($tk -ceq '@@HDNE@@' -or $tk -ceq '@@HERESTR@@') { $data = $true; continue }
        if ($tk -ceq '@@HDEMPTY@@') { continue }
        $m = [regex]::Match($tk, '^\d*<(.*)$')
        if ($m.Success) {
            $target = $m.Groups[1].Value
            if ($target.Length -eq 0 -and ($k + 1) -lt $toks.Count) { $k++; $target = $toks[$k].Value }
            $target = $target.Trim([char]34, [char]39)
            if ($target.StartsWith('&')) { continue }
            if ($target -imatch '^(?:/dev/null|nul|\$null)$') { continue }
            $data = $true
            continue
        }
        $m = [regex]::Match($tk, '^(?:\d*|&)>>?(.*)$')
        if ($m.Success) {
            if ($m.Groups[1].Value.Length -eq 0 -and ($k + 1) -lt $toks.Count) { $k++ }
            continue
        }
        $av.Add($tk)
    }
    if ($av.Count -eq 0) { return $null }
    # 2. 找指令位置（跳過賦值、關鍵字、timeout／nohup／env／exec／command／nice／time 前綴）
    $p = 0
    $guard = 0
    while ($p -lt $av.Count -and $guard -lt 16) {
        $guard++
        $tk = $av[$p]
        if ($tk -cmatch '^[A-Za-z_]\w*=') { $p++; continue }
        if ($tk -cmatch '^(?:then|do|else|elif|if|while|until|!)$') { $p++; continue }
        $lf = Get-IiLeaf $tk
        if ($lf -cmatch '^(?:timeout|nohup|env|exec|command|nice|time|sudo|setsid)$') {
            $p++
            $dur = $false
            while ($p -lt $av.Count) {
                $o = $av[$p]
                if ($o -cmatch '^-') {
                    if ($lf -ceq 'command' -and $o -cmatch '^-[a-zA-Z]*[vV]') { return $null }
                    $p++
                    $valued = switch ($lf) { 'timeout' { '^(?:-k|-s)$' } 'nice' { '^-n$' } 'env' { '^(?:-u|-C)$' } 'sudo' { '^(?:-u|-g|-C|-h|-p|-r|-t)$' } default { '^$' } }
                    if ($o -cmatch $valued) { $p++ }
                    continue
                }
                if ($lf -ceq 'timeout' -and -not $dur -and $o -cmatch '^\d+(?:\.\d+)?[smhd]?$') { $dur = $true; $p++; continue }
                if ($o -cmatch '^[A-Za-z_]\w*=') { $p++; continue }
                break
            }
            continue
        }
        break
    }
    if ($p -ge $av.Count) { return $null }
    $leaf = Get-IiLeaf $av[$p]
    if ($leaf -cmatch '^(?:uv|pipx|poetry|pipenv)$') {
        $q = $p + 1
        while ($q -lt $av.Count -and $av[$q] -cmatch '^-') { $q++ }
        if ($q -ge $av.Count -or $av[$q] -cne 'run') { return $null }
        $q++
        while ($q -lt $av.Count -and $av[$q] -cmatch '^-') {
            if ($av[$q] -cmatch '^(?:--with|--with-requirements|--python|-p|--project|--directory|--env-file|--package|--group|--extra|--index|--from)$') { $q++ }
            $q++
        }
        if ($q -ge $av.Count) { return $null }
        $p = $q
        $leaf = Get-IiLeaf $av[$p]
    }
    if ($leaf -cnotmatch '^(?:python\d*(?:\.\d+)*[a-z]?|pythonw\d*|py)$') { return $null }
    $isPy = ($leaf -ceq 'py')
    # 3. 旗標：有腳本路徑／-c／-m／版本與說明旗標就放行；單獨 - 與其他旗標不改變判定
    $q = $p + 1
    while ($q -lt $av.Count) {
        $a = $av[$q]
        if ($a -ceq '-') { break }
        if ($a -cmatch '^--') {
            if ($a -cmatch '^--(?:version|help)$') { return $null }
            # M1：py --list／--list-paths 只列出已安裝版本就結束，不進 REPL
            if ($isPy -and $a -cmatch '^--list(?:-paths)?$') { return $null }
            $q++
            continue
        }
        if ($a -cmatch '^-') {
            # M1：-0／-0p（列出已安裝版本）必須先於版本選擇器判斷——選擇器的 \d+ 也吃得下 -0，
            # 順序放反會讓單獨的 -0 被當成版本選擇器跳過、永遠到不了這一行（py -0 被誤擋）
            if ($isPy -and $a -cmatch '^-0') { return $null }
            if ($isPy -and $a -cmatch '^-(?:\d+(?:\.\d+)?(?:-\d+)?|V:\S+)$') { $q++; continue }
            for ($ci = 1; $ci -lt $a.Length; $ci++) {
                $ch = $a[$ci]
                if ($ch -ceq 'c' -or $ch -ceq 'm' -or $ch -ceq 'V' -or $ch -ceq 'h' -or $ch -ceq '?') { return $null }
                if ($ch -ceq 'W' -or $ch -ceq 'X') { if ($ci -eq ($a.Length - 1)) { $q++ }; break }
            }
            $q++
            continue
        }
        return $null
    }
    # 4. 沒有腳本：有資料餵入就放行（stdin 不是 NUL／不是空的）
    if ($LeftPipe -or $data) { return $null }
    return $av[$p]
}

function Get-InteractiveInterpreterVerdict {
    param([AllowEmptyString()] [string]$Command)
    try {
        # 超過 30000 字元不掃：逐字元掃描是線性但常數大（實測 10 萬字元 13 秒），真實指令遠小於此
        if ([string]::IsNullOrEmpty($Command) -or $Command.Length -gt 30000) { return $null }
        $pre = '(?<![\w.\-])(?:py(?![\w\-])|python|uv(?![\w\-])|pipx|poetry|pipenv)'
        if ((Test-GuardRx $Command $pre) -ne $true) { return $null }
        $segs = Get-IiSegments $Command
        foreach ($sg in $segs) {
            if ((Test-GuardRx $sg.text $pre) -ne $true) { continue }
            $hit = Test-IiSegment $sg.text ([bool]$sg.pipe)
            if ($null -ne $hit) {
                return @{ decision = 'deny'; why = "互動直譯器啟動（$hit）：沒有腳本、-c、-m、版本旗標，也沒有資料餵入——工具的 stdin 是 NUL，Python 3.13 以上會進 REPL 無限空轉（10-19 事故）。改道：探測版本用 --version；執行程式用 -c 或先 Write 腳本檔再跑；要餵資料用非空 heredoc 或管線（printf ... | python -）。本規則不看 -I／-E 等旗標。" }
            }
        }
        return $null
    } catch { return $null }
}

# ──────────────────────────────────────────────────────────────
# R1（with-child 登記目錄寫入）— 2026-11-08 乙組 #3b（使用者選選項 1「依你建議GO」）：
# 舊版寬鬆 R1 當 deny 底＋已知誤擋白名單。
#
# 【為什麼改走這條】乙組 #3 先走 A 案（判定縮到「同一段的寫入目標」，75eb3d7）、再補 M1–M5（ae3877e），兩輪驗證腿仍找到
# N1–N3：shell 寫法無法用字面拆解窮舉，每補一處就在別處多出比舊版更寬鬆的漏擋（其中兩個是修正自己帶進來的）。
# 所以改成：denyPatterns 內的 R1 規則維持 6311d73 舊版原文（整串 session-state、with-child、寫入符號各出現一次就 deny＋D5），
# 命中之後才多一道 Get-R1KnownMisfire——**整段指令完全吻合**下列某個已知形狀才放行。不是「看不到寫入登記目錄就放行」。
# 不變式（有 harness 逐案比對）：新版絕不比舊版寬鬆，唯一的放寬就是這份白名單。
#
# 【白名單形狀】每條對應一次真實誤擋（pending-decisions R1 條目的 4 次）或使用者核准的情境（說明文字／commit 訊息）：
#   ①先 test -e／[ -e ]／Test-Path 讀 session-state 狀態檔，再 && node …/with-child.mjs run [--timeout=N] -- node 腳本.mjs [參數]
#     把輸出導到暫存目錄的字面路徑（ro:test＋wc-run）；
#   ②PowerShell 唯讀列表（Get-ChildItem … | ForEach-Object { '格式 > 字串' -f … }），引號內含 > 字元（ps-ro）；
#   ③cp [-pafvnu] 登記區某檔 暫存目錄字面路徑（備份），後面接 with-child.mjs run／list（cp＋wc-run）；
#   ④printf／echo／cat／Set-Content／Add-Content／heredoc 把「含兩個字面的說明文字」寫到暫存目錄或 memory 目錄的字面路徑
#     （text-write）；文字用單引號或無展開的雙引號，或先指派給白名單變數名（msg 等）再引用；
#   ⑤git commit -m '含字面的訊息'（gitcommit）。
# 另有 ls／cat／head／tail／stat／wc／grep 與 test 這類唯讀指令可串在上面形狀的前後（ro:*）。
#
# 【判定單位與通用拒絕】指令超過 R1WlMaxLen（1500）字元或切點超過 R1WlMaxStages（10）、含控制字元、反引號或 ^（單引號內除外）、
# $' 與 $"、反斜線接引號／空白／行尾、無法平衡的引號、含 <（輸入重導向／heredoc，唯一例外是下面的 cat heredoc 整段形狀）
# → 不放行（維持舊版 deny）。耗時：只有舊版 rx 已命中的指令才多跑這道判定；上限讓最壞形狀約等於舊版對超長輸入的耗時。
# 指令以 ; && || 單 & 換行切成陳述句、| 切成階段（引號內不切）；
# **每一個階段都必須吻合某個形狀**，任何一段不吻合（cd、變數當動詞、for／if、sh -c、mv／rm、重導向目標不是字面路徑…）
# 整串就維持 deny。重導向目標必須是「字面暫存路徑」（Test-R1Lit：磁碟代號／msys／/tmp 或 $env:TEMP 起頭、位於 Temp 或 memory
# 目錄、不含兩個登記字面、無 ..／萬用字元／變數／8.3 短名）。含程式碼特徵的文字（writeFileSync(、[IO.File]::、require( 等）
# 不當說明文字。含 with-child run 的指令不得同時含 text-write（避免「先把含字面的程式寫進暫存檔、同一串再執行」）。
#
# 【殘餘（明文）】①清單外的正常寫法仍會誤擋（出現時補例外與測試，見 pending-decisions）；②說明文字寫進暫存檔本身是白名單的已知放寬——
# 舊版靠兩個字面同時出現擋住它，但舊版也擋不住用字串拼接組路徑的寫法，與 webfetch 目錄規則 F3 同一邊界；
# ③直譯器執行期組路徑、萬用字元、8.3 短名、junction——字面比對看不到。
# D5 taint 計數與 why 類別不動（why 文字仍以「寫入 with-child 登記目錄」開頭，guard-bash 靠它計數）。
# ──────────────────────────────────────────────────────────────
$script:R1WlShape = $null
$script:R1WlMaxLen = 1500
$script:R1WlMaxStages = 10
$script:R1SplitRx = '"[^"]*"|''[^'']*''|&&|\|\||[;\r\n]|(?<!>)&(?!>)|\|'
$script:R1TokRx = '(?:"[^"]*"|''[^'']*''|[^\s"''])+'
$script:R1QuotedRx = '"[^"]*"|''[^'']*'''
$script:R1StageBalancedRx = '^(?:[^"'']|"[^"]*"|''[^'']*'')*$'
$script:R1RxSplit = New-Object System.Text.RegularExpressions.Regex($script:R1SplitRx, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(500))
$script:R1RxTok = New-Object System.Text.RegularExpressions.Regex($script:R1TokRx, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(500))
$script:R1RxQuoted = New-Object System.Text.RegularExpressions.Regex($script:R1QuotedRx, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(500))
$script:R1LitBadChars = [char[]](@(0..31) + [int[]][char[]]'"''`*?[]{}<>|&;^%!#')
$script:R1PathBadChars = [char[]](@(0..31) + [int[]][char[]]'"''`*?[]{}()<>|&;^%!#')
$script:R1WsChars = [char[]](' ', "`t", "`n", "`r")
$script:R1PathVarRx = New-Object System.Text.RegularExpressions.Regex('^\$(?:home|env:(?:userprofile|temp|tmp|localappdata|appdata))(?=[\\/])', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(500))
$script:R1WlRoSet = @{}
foreach ($ag2n in @('ls', 'cat', 'head', 'tail', 'stat', 'wc', 'grep', 'egrep', 'fgrep', 'echo', 'printf', 'get-childitem', 'gci', 'dir', 'get-content', 'gc', 'type', 'get-item', 'gi', 'test-path', 'select-string', 'sls')) { $script:R1WlRoSet[$ag2n] = $true }
$script:R1WlPsSet = @{}
foreach ($ag2n in @('gci', 'dir', 'ls', 'get-childitem', 'gc', 'cat', 'type', 'get-content', 'gi', 'get-item', 'gp', 'get-itemproperty', 'test-path', 'sls', 'select-string', 'measure', 'measure-object', 'where', 'where-object', '?', 'foreach', 'foreach-object', '%', 'select', 'select-object', 'sort', 'sort-object', 'ft', 'fl', 'format-table', 'format-list', 'out-string', 'out-host', 'convertfrom-json', 'convertto-json', 'group', 'group-object', 'write-output', 'write-host', 'echo', 'get-date', 'join-path', 'split-path')) { $script:R1WlPsSet[$ag2n] = $true }
$script:R1WlPsNounRx = '^(?:get-childitem|get-content|get-item|get-itemproperty|test-path|select-string|measure-object|where-object|foreach-object|select-object|sort-object|format-table|format-list|out-string|out-host|convertfrom-json|convertto-json|group-object|write-output|write-host|get-date|join-path|split-path)$'
$script:R1WlPsWordRx = '^(?:gci|dir|ls|gc|cat|type|gi|gp|sls|measure|where|foreach|select|sort|ft|fl|group|echo|name|length|fullname|lastwritetime|creationtime|extension|count|basename|mode|attributes|directoryname|size|value|path|pschildname|true|false|null|q|object|property|first|last|skip|descending|unique|stream|width)$'
$script:R1WlPsDangerRx = '(?<![\w$.\-:@])(?:iex|icm|ii|saps|start|spps|kill|ni|si|sp|rp|clp|cli|sc|ac|clc|cpi|mi|rni|ri|rm|rd|del|erase|cp|copy|mv|move|ren|rename|tee|touch|install|sed|node|sh|bash|cmd|pwsh|powershell|python|py|perl|ruby|php|wscript|cscript|mshta|call|curl|wget|iwr|irm|ssh|scp|reg|net|setx|schtasks|wmic|certutil|bitsadmin|rundll32|regsvr32|eval|exec|source|xargs|find|epcsv|sal|nal)(?![\w\-])'
$script:R1WlMethodOkRx = '^(?:tostring|trim|trimend|trimstart|split|substring|replace|toupper|tolower|contains|startswith|endswith|join|format)$'
$script:R1WlCodeLikeRx = '(?:writefile|appendfile|copyfile|renamefile|createwritestream|unlink|rename|rmdir|rm)(?:sync)?\s*\(|\bopen\s*\(|\[(?:system\.)?io\.file\]::|\bfs\.|\brequire\s*\(|child_process|\.lastwritetime|\bimport\b|node:|\bprocess\.|new\s+function|\beval\s*\(|\bexec(?:sync)?\s*\('
$script:R1WlVarNameRx = '^(?:msg|message|text|note|notes|body|content|line|txt|desc|memo|m|s|t)$'

function Test-R1Rx {
    # 位置參數（Text, Pattern）；逾時會拋例外，由 Get-R1KnownMisfire 的 catch 接住＝不放行（fail-closed）。
    # 刻意不用 param() 與 Test-GuardRx：這個函式在白名單判定裡被呼叫上百次，函式呼叫成本是主要耗時
    $rx = $script:GuardRxCache[[string]$args[1]]
    if ($null -eq $rx) { $rx = Get-GuardRx ([string]$args[1]) }
    return $rx.IsMatch([string]$args[0])
}

function Get-R1Unquote {
    # token 整個是一個引號字串→@{ q; s=內容 }，否則 q=''、s=原文
    param([string]$Tok)
    if ($Tok.Length -ge 2) {
        $c0 = $Tok.Substring(0, 1)
        if (($c0 -eq '"' -or $c0 -eq "'") -and $Tok.Substring($Tok.Length - 1) -eq $c0 -and $Tok.IndexOf($c0, 1) -eq ($Tok.Length - 1)) {
            return @{ q = $c0; s = $Tok.Substring(1, $Tok.Length - 2) }
        }
    }
    return @{ q = ''; s = $Tok }
}

function Test-R1Lit {
    # 字面暫存路徑：寫入目標必須是它才算「寫到非登記路徑」
    param([string]$Tok)
    if ([string]::IsNullOrEmpty($Tok)) { return $false }
    $u = Get-R1Unquote $Tok
    $q = [string]$u.q
    $s = [string]$u.s
    if ($s.Length -eq 0 -or $s.Length -gt 300) { return $false }
    if ($q -eq '' -and $s.IndexOfAny($script:R1WsChars) -ge 0) { return $false }
    if ($s.IndexOfAny($script:R1LitBadChars) -ge 0) { return $false }
    $low = $s.ToLowerInvariant().Replace('\', '/')
    $var = ''
    if ($low.StartsWith('$') -or $low.StartsWith('~')) {
        foreach ($pre in @('$env:temp', '$env:tmp', '$env:userprofile', '$home', '~')) {
            if ($low.StartsWith(($pre + '/'), [System.StringComparison]::Ordinal)) { $var = $pre; break }
        }
    }
    if ($var -ne '') {
        if ($q -eq "'") { return $false }
        $low = $low.Substring($var.Length)
    }
    if ($low.Contains('$')) { return $false }
    if ($low.Contains('session-state') -or $low.Contains('with-child')) { return $false }
    if ($low.Contains('/../') -or $low.EndsWith('/..', [System.StringComparison]::Ordinal)) { return $false }
    if ($low.Contains('~') -and (Test-R1Rx $low '~[0-9]')) { return $false }
    $abs = ($var -ne '')
    if (-not $abs -and $low.Length -ge 3) {
        if ([char]::IsLetter($low[0]) -and $low[1] -eq ':' -and $low[2] -eq '/') { $abs = $true }
        elseif ($low[0] -eq '/' -and [char]::IsLetter($low[1]) -and $low[2] -eq '/') { $abs = $true }
        elseif ($low.StartsWith('/tmp/', [System.StringComparison]::Ordinal)) { $abs = $true }
    }
    if (-not $abs) { return $false }
    if ($var -eq '$env:temp' -or $var -eq '$env:tmp') { return $true }
    return ($low.Contains('/appdata/local/temp/') -or $low.StartsWith('/tmp/', [System.StringComparison]::Ordinal) -or $low.Contains('/memory/'))
}

function Test-R1PathAny {
    # 唯讀用途的路徑 token（可含登記字面）：無空白（除非整個被引號包住）、無萬用字元／命令替換；
    # $ 只准 $HOME／$env:USERPROFILE／TEMP／TMP／LOCALAPPDATA／APPDATA 開頭（任意變數會被字詞分割成旗標，如 cp -t）
    param([string]$Tok)
    if ([string]::IsNullOrEmpty($Tok)) { return $false }
    $u = Get-R1Unquote $Tok
    $s = [string]$u.s
    if ($s.Length -eq 0 -or $s.Length -gt 400) { return $false }
    if ($s.StartsWith('-')) { return $false }
    if ([string]$u.q -eq '' -and $s.IndexOfAny($script:R1WsChars) -ge 0) { return $false }
    if ($s.IndexOfAny($script:R1PathBadChars) -ge 0) { return $false }
    if ($s.Contains('$')) {
        $r = $script:R1PathVarRx.Replace($s, '')
        if ($r.Contains('$')) { return $false }
    }
    return $true
}

function Test-R1Inert {
    # 純文字 token：單引號字串、無命令替換的雙引號字串、單純字詞、或單一變數（只當資料）
    param([string]$Tok)
    if ([string]::IsNullOrEmpty($Tok)) { return $false }
    $u = Get-R1Unquote $Tok
    if ([string]$u.q -eq "'") { return $true }
    if ([string]$u.q -eq '"') {
        $s = [string]$u.s
        if ($s.Contains('$(') -or $s.Contains('${') -or $s.Contains('`')) { return $false }
        return $true
    }
    return ((Test-R1Rx $Tok '^[\w.,:=@%+/\\\-]+$') -or (Test-R1Rx $Tok '^\$[A-Za-z_]\w*$'))
}

function Test-R1TextOk {
    # 寫進檔案的說明文字：純文字且不像程式碼
    param([string]$Tok)
    if (-not (Test-R1Inert $Tok)) { return $false }
    return (-not (Test-R1Rx $Tok $script:R1WlCodeLikeRx))
}

function Test-R1Flag {
    param([string]$Tok)
    return (Test-R1Rx $Tok '^--?[A-Za-z0-9][\w=.,:\-]*$')
}

function Split-R1Statements {
    # 引號外以 ; && || 單& 換行切陳述句、| 切階段（引號內不切）。回傳 ArrayList(ArrayList(string))；
    # 階段數超過上限、任一階段引號不平衡 → $null
    param([string]$Text)
    $stmts = New-Object System.Collections.ArrayList
    $stages = New-Object System.Collections.ArrayList
    $pos = 0
    $cuts = 0
    foreach ($m in $script:R1RxSplit.Matches($Text)) {
        $v = [string]$m.Value
        $c = $v.Substring(0, 1)
        if ($c -eq '"' -or $c -eq "'") { continue }
        [void]$stages.Add($Text.Substring($pos, $m.Index - $pos))
        $pos = $m.Index + $m.Length
        $cuts++
        if ($cuts -gt $script:R1WlMaxStages) { return $null }
        if ($c -eq '|' -and $v.Length -eq 1) { continue }
        [void]$stmts.Add($stages)
        $stages = New-Object System.Collections.ArrayList
    }
    [void]$stages.Add($Text.Substring($pos))
    [void]$stmts.Add($stages)
    foreach ($ss in $stmts) {
        foreach ($sg in $ss) {
            if (-not (Test-R1Rx ([string]$sg) $script:R1StageBalancedRx)) { return $null }
        }
    }
    return , $stmts
}

function Get-R1Tokens {
    # 階段（引號已平衡）→ token 清單（引號保留在 token 內）。引號外有 < → $null
    param([string]$Stage)
    $noq = $script:R1RxQuoted.Replace($Stage, '')
    if ($noq.IndexOf('<') -ge 0) { return $null }
    $toks = New-Object System.Collections.ArrayList
    foreach ($m in $script:R1RxTok.Matches($Stage)) { [void]$toks.Add([string]$m.Value) }
    return , $toks
}

function Get-R1Redirects {
    # token 清單抽出重導向。目標必須是字面暫存路徑（或丟棄／fd 複製）；否則 $null。回 @{ words; outs }
    param($Toks)
    $words = New-Object System.Collections.ArrayList
    $outs = 0
    $i = 0
    while ($i -lt $Toks.Count) {
        $t = [string]$Toks[$i]
        $i++
        $first = $t.Substring(0, 1)
        if ($first -eq '"' -or $first -eq "'") { [void]$words.Add($t); continue }
        $m = [regex]::Match($t, '^(\d*>>?|&>>?)(.*)$')
        if (-not $m.Success) {
            if ($t.Contains('>')) { return $null }
            [void]$words.Add($t)
            continue
        }
        $rest = [string]$m.Groups[2].Value
        if ($rest -eq '') {
            if ($i -ge $Toks.Count) { return $null }
            $rest = [string]$Toks[$i]
            $i++
        }
        if (Test-R1Rx $rest '^&\d+-?$') { continue }
        if ($rest.StartsWith('&')) { return $null }
        if (Test-R1Rx $rest '^(?:/dev/null|\$null|nul)$') { continue }
        if (-not (Test-R1Lit $rest)) { return $null }
        $outs++
    }
    return @{ words = $words; outs = $outs }
}

function Test-R1PsReadOnly {
    # PowerShell 唯讀管線階段（含 ForEach-Object { … } 區塊）：引號內文字不算，其餘不得有寫入／執行／賦值特徵
    param([string]$S)
    if ($S.Length -gt 1500) { return $false }
    foreach ($m in [regex]::Matches($S, '"[^"]*"|''[^'']*''')) {
        $v = [string]$m.Value
        if ($v.StartsWith('"') -and ($v.Contains('$(') -or $v.Contains('${') -or $v.Contains('`'))) { return $false }
        if (Test-R1Rx $v $script:R1WlCodeLikeRx) { return $false }
    }
    $r = [regex]::Replace($S, '"[^"]*"|''[^'']*''', 'Q')
    if ($r.Contains('"') -or $r.Contains("'")) { return $false }
    if (Test-R1Rx $r '[>`<&^;=]|::|\$\(|\$\{|@\(|@\{') { return $false }
    if (Test-R1Rx $r $script:R1WlPsDangerRx) { return $false }
    foreach ($m in [regex]::Matches($r, '(?<![\w$.\-])[A-Za-z]+-[A-Za-z]+')) {
        if (-not (Test-R1Rx ([string]$m.Value) $script:R1WlPsNounRx)) { return $false }
    }
    foreach ($m in [regex]::Matches($r, '\.\s*([A-Za-z_]\w*)\s*\(')) {
        if (-not (Test-R1Rx ([string]$m.Groups[1].Value) $script:R1WlMethodOkRx)) { return $false }
    }
    foreach ($m in [regex]::Matches($r, '(?<![\w$.\-:@])[A-Za-z_]\w*(?![\w\-])')) {
        if (-not (Test-R1Rx ([string]$m.Value) $script:R1WlPsWordRx)) { return $false }
    }
    return $true
}

function Get-R1StageShape {
    # 一個階段吻合哪個白名單形狀（回形狀名），都不吻合回 $null；空階段回 'empty'
    param([string]$Stage, [bool]$InPipe, [bool]$IsLast)
    $st = $Stage.Trim()
    if ($st.Length -eq 0) { return 'empty' }
    $tk = Get-R1Tokens $st
    if ($null -eq $tk -or $tk.Count -eq 0) { return $null }
    $r = Get-R1Redirects $tk
    if ($null -eq $r) { return $null }
    $w = $r.words
    $outs = [int]$r.outs
    $n = $w.Count
    if ($n -eq 0) { return $null }
    if ($InPipe -and $outs -gt 0 -and -not $IsLast) { return $null }
    $c0 = ([string]$w[0]).ToLowerInvariant()

    # 指派：bash name=文字、PowerShell $name = 文字；變數名限白名單、值只能是說明文字
    if ($n -eq 1 -and (Test-R1Rx $c0 '^[A-Za-z_]\w*=')) {
        if ($InPipe -or $outs -gt 0) { return $null }
        $eq = ([string]$w[0]).IndexOf('=')
        $nm = ([string]$w[0]).Substring(0, $eq)
        $val = ([string]$w[0]).Substring($eq + 1)
        if (-not (Test-R1Rx $nm $script:R1WlVarNameRx)) { return $null }
        if ($val -ne '' -and -not (Test-R1TextOk $val)) { return $null }
        return 'assign'
    }
    if ($n -eq 3 -and (Test-R1Rx $c0 '^\$[A-Za-z_]\w*$') -and [string]$w[1] -eq '=') {
        if ($InPipe -or $outs -gt 0) { return $null }
        if (-not (Test-R1Rx ($c0.Substring(1)) $script:R1WlVarNameRx)) { return $null }
        if (-not (Test-R1TextOk ([string]$w[2]))) { return $null }
        return 'assign'
    }

    # with-child.mjs run／list／prune（形狀①③的後半）
    if ($c0 -eq 'node' -or $c0 -eq 'node.exe') {
        if ($InPipe -or $n -lt 3) { return $null }
        $wcTok = ([string](Get-R1Unquote ([string]$w[1])).s).Replace('\', '/').ToLowerInvariant()
        if (-not (Test-R1PathAny ([string]$w[1]))) { return $null }
        if (-not ($wcTok.EndsWith('/with-child.mjs') -or $wcTok -eq 'with-child.mjs')) { return $null }
        $sub = ([string]$w[2]).ToLowerInvariant()
        if ($sub -eq 'list' -or $sub -eq 'prune') {
            if ($n -eq 3) { return 'wc-list' }
            return $null
        }
        if ($sub -ne 'run') { return $null }
        $k = 3
        if ($k -lt $n -and (Test-R1Rx ([string]$w[$k]) '^--timeout=\d{1,4}$')) { $k++ }
        if ($k -ge $n -or [string]$w[$k] -ne '--') { return $null }
        $k++
        if ($k + 1 -ge $n) { return $null }
        $c1 = ([string]$w[$k]).ToLowerInvariant()
        if ($c1 -ne 'node' -and $c1 -ne 'node.exe') { return $null }
        $sc = [string]$w[$k + 1]
        if (-not (Test-R1PathAny $sc)) { return $null }
        $scl = ([string](Get-R1Unquote $sc).s).ToLowerInvariant()
        if (-not (Test-R1Rx $scl '\.(mjs|cjs|js)$')) { return $null }
        if ($scl.Contains('session-state') -or $scl.Contains('with-child')) { return $null }
        for ($j = $k + 2; $j -lt $n; $j++) {
            $a = [string]$w[$j]
            if (-not ((Test-R1Flag $a) -or (Test-R1PathAny $a) -or (Test-R1Inert $a))) { return $null }
            if ($a.IndexOf('session-state', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or $a.IndexOf('with-child', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { return $null }
        }
        return 'wc-run'
    }

    # cp 備份（形狀③前半）：來源任意唯讀路徑、目的地必須是字面暫存路徑
    if ($c0 -eq 'cp') {
        if ($InPipe -or $outs -gt 0) { return $null }
        $k = 1
        if ($k -lt $n -and (Test-R1Rx ([string]$w[$k]) '^-[pafvnu]+$')) { $k++ }
        if ($n - $k -ne 2) { return $null }
        if (-not (Test-R1PathAny ([string]$w[$k]))) { return $null }
        if (-not (Test-R1Lit ([string]$w[$k + 1]))) { return $null }
        return 'cp'
    }

    # git commit -m 文字（形狀⑤）；其他旗標（--amend、-a、--no-verify…）一律不放行
    if ($c0 -eq 'git') {
        if ($InPipe -or $outs -gt 0) { return $null }
        $k = 1
        if ($k + 1 -lt $n -and [string]$w[$k] -ceq '-C') {
            if (-not (Test-R1PathAny ([string]$w[$k + 1]))) { return $null }
            $k += 2
        }
        if ($k -ge $n -or ([string]$w[$k]).ToLowerInvariant() -ne 'commit') { return $null }
        $k++
        $paths = $false
        $hasMsg = $false
        while ($k -lt $n) {
            $a = [string]$w[$k]
            if ($paths) {
                if (-not (Test-R1PathAny $a)) { return $null }
                $k++
                continue
            }
            if ($a -eq '--') { $paths = $true; $k++; continue }
            if ($a -ceq '-m' -and $k + 1 -lt $n) {
                if (-not (Test-R1Inert ([string]$w[$k + 1]))) { return $null }
                $hasMsg = $true
                $k += 2
                continue
            }
            if ($a -ceq '-F' -and $k + 1 -lt $n) {
                if (-not (Test-R1PathAny ([string]$w[$k + 1]))) { return $null }
                $hasMsg = $true
                $k += 2
                continue
            }
            if ($a -ceq '-q' -or $a -ceq '--quiet') { $k++; continue }
            return $null
        }
        if (-not $hasMsg) { return $null }
        return 'gitcommit'
    }

    # Set-Content／Add-Content 文字 → 字面暫存路徑（形狀④）；只認全名，不認 sc／ac 別名
    if ($c0 -eq 'set-content' -or $c0 -eq 'add-content') {
        if ($InPipe -or $outs -gt 0) { return $null }
        $path = $null
        $val = $null
        $k = 1
        while ($k -lt $n) {
            $a = [string]$w[$k]
            if ((Test-R1Rx $a '^-(path|literalpath)$') -and $k + 1 -lt $n) {
                if ($null -ne $path) { return $null }
                $path = [string]$w[$k + 1]
                $k += 2
                continue
            }
            if ((Test-R1Rx $a '^-value$') -and $k + 1 -lt $n) {
                if ($null -ne $val) { return $null }
                $val = [string]$w[$k + 1]
                $k += 2
                continue
            }
            if ((Test-R1Rx $a '^-encoding$') -and $k + 1 -lt $n) {
                if (-not (Test-R1Rx ([string]$w[$k + 1]) '^(?:utf8|utf8nobom|utf8bom|ascii|unicode|default|oem)$')) { return $null }
                $k += 2
                continue
            }
            if (Test-R1Rx $a '^-nonewline$') { $k++; continue }
            if ($a.StartsWith('-')) { return $null }
            if ($null -eq $path) { $path = $a } elseif ($null -eq $val) { $val = $a } else { return $null }
            $k++
        }
        if ($null -eq $path -or $null -eq $val) { return $null }
        if (-not (Test-R1Lit $path)) { return $null }
        if (-not (Test-R1TextOk $val)) { return $null }
        return 'text-write'
    }

    # 唯讀指令與文字輸出指令（echo／printf／cat 帶字面暫存路徑的重導向＝text-write）
    if ($script:R1WlRoSet.ContainsKey($c0)) {
        $textCmd = ($c0 -eq 'echo' -or $c0 -eq 'printf')
        $argsOk = $true
        for ($j = 1; $j -lt $n; $j++) {
            $a = [string]$w[$j]
            if ($textCmd) {
                if (-not ((Test-R1Flag $a) -or (Test-R1TextOk $a))) { $argsOk = $false; break }
            } else {
                if (-not ((Test-R1Flag $a) -or (Test-R1PathAny $a) -or (Test-R1Inert $a))) { $argsOk = $false; break }
            }
        }
        if ($argsOk) {
            if (($textCmd -or $c0 -eq 'cat') -and $outs -gt 0) {
                if ($InPipe) { return $null }
                return 'text-write'
            }
            return ('ro:' + $c0)
        }
    }
    if ($c0 -eq 'test' -and $n -eq 3 -and $outs -eq 0 -and (Test-R1Rx ([string]$w[1]) '^-[a-z]$') -and (Test-R1PathAny ([string]$w[2]))) { return 'ro:test' }
    if ($c0 -eq '[' -and $n -eq 4 -and $outs -eq 0 -and [string]$w[3] -eq ']' -and (Test-R1Rx ([string]$w[1]) '^-[a-z]$') -and (Test-R1PathAny ([string]$w[2]))) { return 'ro:test' }

    # PowerShell 唯讀管線階段（形狀②）
    if ($script:R1WlPsSet.ContainsKey($c0)) {
        if (Test-R1PsReadOnly (($w | ForEach-Object { [string]$_ }) -join ' ')) { return 'ps-ro' }
    }
    return $null
}

function Get-R1HeredocCat {
    # 整段指令就是 cat >(>) 字面路徑 <<'TAG' 本文 TAG（兩種寫法順序）；本文是資料不是指令，但本文內不得有等於 TAG 的行
    # （bash 在第一個 TAG 行結束 heredoc，之後的行會被執行）
    param([string]$Raw)
    $patA = '^\s*cat\s+>>?\s*(?<t>"[^"\r\n]*"|''[^''\r\n]*''|[^\s"''<>|;&]+)\s*<<\s*(?<q>[''"])(?<tag>[A-Za-z_]\w*)\k<q>[ \t]*\r?\n(?<body>[\s\S]*?)\r?\n\k<tag>[ \t]*(?:\r?\n)?\s*$'
    $patB = '^\s*cat\s+<<\s*(?<q>[''"])(?<tag>[A-Za-z_]\w*)\k<q>\s*>>?\s*(?<t>"[^"\r\n]*"|''[^''\r\n]*''|[^\s"''<>|;&]+)[ \t]*\r?\n(?<body>[\s\S]*?)\r?\n\k<tag>[ \t]*(?:\r?\n)?\s*$'
    foreach ($pat in @($patA, $patB)) {
        $m = (Get-GuardRx $pat).Match($Raw)
        if (-not $m.Success) { continue }
        $tag = [string]$m.Groups['tag'].Value
        $body = [string]$m.Groups['body'].Value
        if (-not (Test-R1Lit ([string]$m.Groups['t'].Value))) { return $null }
        foreach ($ln in $body.Split([char]10)) {
            if ($ln.TrimEnd() -eq $tag) { return $null }
        }
        if (Test-R1Rx $body $script:R1WlCodeLikeRx) { return $null }
        return 'text-write'
    }
    return $null
}

function Convert-R1HereStrings {
    # PowerShell here-string 指派（$msg = @" … "@）：本文是說明文字時換成單純字串，其餘照原樣留給後面拒絕
    param([string]$Raw)
    $ev = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        $body = [string]$m.Groups[3].Value
        if ([string]$m.Groups[2].Value -eq '"' -and ($body.Contains('$(') -or $body.Contains('${') -or $body.Contains('`'))) { return $m.Value }
        if (Test-R1Rx $body $script:R1WlCodeLikeRx) { return $m.Value }
        return ([string]$m.Groups[1].Value + "'x'")
    }
    return (Get-GuardRx '(\$[A-Za-z_]\w*\s*=\s*)@(["''])\r?\n([\s\S]*?)\r?\n\2@').Replace($Raw, $ev)
}

function Test-R1RawOk {
    # 原始字串層的通用拒絕：控制字元、$'／$"、反斜線接引號／空白／行尾（跳脫歧義）、
    # 引號外與雙引號內的反引號與 ^（單引號內是字面，不拒絕）
    param([string]$Raw)
    if (Test-R1Rx $Raw '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]') { return $false }
    if (Test-R1Rx $Raw '\$[''"]') { return $false }
    if (Test-R1Rx $Raw '\\(?:["''\s]|$)') { return $false }
    foreach ($m in $script:R1RxQuoted.Matches($Raw)) {
        $v = [string]$m.Value
        if ($v.StartsWith('"') -and ($v.Contains('`') -or $v.Contains('^'))) { return $false }
    }
    $unq = $script:R1RxQuoted.Replace($Raw, '')
    if ($unq.Contains('`') -or $unq.Contains('^')) { return $false }
    return $true
}

function Get-R1KnownMisfire {
    # 整段指令完全吻合某個已知誤擋形狀 → 回形狀名；否則 $null（維持舊版 deny）。任何例外或逾時 → $null（fail-closed）
    param([string]$Raw)
    try {
        if ([string]::IsNullOrEmpty($Raw) -or $Raw.Length -gt $script:R1WlMaxLen) { return $null }
        if (Test-R1Rx $Raw '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]') { return $null }
        $hd = Get-R1HeredocCat $Raw
        if ($null -ne $hd) { return $hd }
        if (-not (Test-R1RawOk $Raw)) { return $null }
        $text = Convert-R1HereStrings $Raw
        $stmts = Split-R1Statements $text
        if ($null -eq $stmts) { return $null }
        $shapes = New-Object System.Collections.Generic.List[string]
        foreach ($stages in $stmts) {
            $ns = $stages.Count
            for ($k = 0; $k -lt $ns; $k++) {
                $sh = Get-R1StageShape ([string]$stages[$k]) ($ns -gt 1) ($k -eq $ns - 1)
                if ($null -eq $sh) { return $null }
                if ($sh -eq 'empty') { continue }
                if ($ns -gt 1 -and -not ($sh.StartsWith('ro:') -or $sh -eq 'ps-ro')) { return $null }
                if (-not $shapes.Contains($sh)) { [void]$shapes.Add($sh) }
            }
        }
        if ($shapes.Count -eq 0) { return $null }
        if ($shapes.Contains('wc-run') -and $shapes.Contains('text-write')) { return $null }
        return ($shapes -join '+')
    } catch {
        return $null
    }
}

# ──────────────────────────────────────────────────────────────
# Get-GuardVerdictSingle — 單層判定（不展開殼包裹）。
# 對外入口是檔尾的 Get-GuardVerdict（= 本函式 + 殼內層展開比較），呼叫端不受影響。

# ──────────────────────────────────────────────────────────────
function Get-GuardVerdictSingle {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Command
    )

    # P-2（M2）：互動直譯器規則排在其餘規則之後——Core 判 deny 以 Core 為準（保留 why 類別，
    # guard-bash 靠它計 D5、不回顯含終止動詞的原文）；Core 不是 deny 才輪到 ii（deny 勝 ask／allow）。
    # ii 吃原始字串（Get-IiSegments 自己處理換行與 heredoc），不受 Core 內 A1 正規化影響。
    $coreVerdict = Get-GuardVerdictSingleCore -Command $Command
    if ($null -ne $coreVerdict -and $coreVerdict.decision -eq 'deny') { return $coreVerdict }
    $iiVerdict = Get-InteractiveInterpreterVerdict $Command
    if ($null -ne $iiVerdict) { return $iiVerdict }
    return $coreVerdict
}

function Get-GuardVerdictSingleCore {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Command
    )

    $cmd = $Command

    # A1（2026-07-11）：換行/CR 正規化成分隔符——防「echo hi<換行>rm -rf /」這類換行切段繞過
    # （categorical fix：讓換行後的段落照常被逐段錨定檢查）。已知取捨：heredoc/字串字面內的
    # 危險指令「文字」會被誤判 DENY（低頻可接受，非 bug）。
    $cmd = $cmd -replace '[\r\n]+', ' ; '

    # cmd 正規化 1/4（2026-07-25）：caret 剝除——cmd.exe 逃逸字元，讓 `de^l`/`rmdi^r` 這類
    # 逐字元插入 ^ 的動詞混淆繞法露出真正動詞。全域套用；112 案回歸語料中無 ^ 出現，
    # 對既有判定零影響（唯一取捨同 A1：字面內容含 ^ 的低頻情境，可接受）。
    $cmd = $cmd -replace '\^', ''

    # cmd 正規化 2/4（2026-07-25）：黏連旗標拆開——cmd 允許 `/s/q` 黏寫，會讓遞迴旗標 /s
    # 逃過分類器的 `(^|\s)/s(\s|$)` 偵測。插空白 /s/q -> /s /q（只影響刪除分類器餵入；
    # 112 語料無黏連旗標，零影響）。
    $cmd = $cmd -replace '(/[a-zA-Z])(?=/)', '$1 '

    # ──────────────────────────────────────────────────────
    # 2) 以 ; && || | 及單一 & 切段，逐段檢查刪除指令
    # （2026-07-24：補單一 & 繞法——`echo hi & rm -rf /` 在 bash（背景符）與 cmd（串接符）下都會執行，
    #  原 splitter 漏切單 &，使 echo 前綴把整段當非刪除放行。&(?!&) 只切單 &、不誤切 &&；
    #  denyPatterns 對整串 $cmd 比對故不受影響，本切段只餵刪除分類器。）
    # ──────────────────────────────────────────────────────
    # 2026-10-08（審查 A2-2）：原本兩側帶 \s*，在 Windows PowerShell 5.1（.NET Framework，Antigravity
    # adapter 走這條）對長空白是平方級——63 KB 空白要 555 秒才進第一條規則（pwsh 7 有自動原子化才
    # 沒事）。改成純分隔符；各消費端（刪除分類器、verb-anywhere、Get-WfCommandWord）本來就會 Trim。
    $segments = [regex]::Split($cmd, '(?:;|&&|\|\||\||&(?!&))')
    # 2026-10-10（階段 1 審查 blocker）：刪除分類器的 ask **不再當場 return**，改存成 $pendingAsk，等下方
    # denyPatterns（終止類／R1）與 verb-anywhere 都跑完、確定沒有 deny 才回傳。原寫法先回 ask，讓
    # 「遞迴刪除某暫存目錄 ; 終止指令」或「遞迴刪除登記目錄本身」整串降成 ask——而 ask 在背景子 agent
    # 內正是擋不住的那一級（spec §1）。第 601 行舊註解「denyPatterns 對整串比對故不受影響」描述的是
    # 比對範圍，不是回傳順序；順序才是洞。deny 級分類維持當場 return。
    $pendingAsk = $null
    foreach ($seg in $segments) {
        $cls = Get-DeleteClassification $seg
        if ($cls -eq 'deny') { return @{ decision = 'deny'; why = "遞迴刪除根目錄／家目錄／整個目前目錄（$($seg.Trim())）" } }
        if ($cls -eq 'ask' -and $null -eq $pendingAsk) { $pendingAsk = @{ decision = 'ask';  why = "遞迴刪除檔案／目錄（$($seg.Trim())）" } }
        # 'allow'（安全目標）與 $null（非刪除）都繼續往下檢查其他樣式
    }

    # 2026-10-02（webfetch-preapproval spec §2「自我核准的縫」；2026-10-02 修補簡報
    # R-M1 修正）：claude-guard-webfetch 目錄（WebFetch 預放行檔＋既有 session dedup
    # state 共用）只准 guard-mcp.ps1 本身與使用者在終端親手執行的
    # .governance/bin/preapprove-webfetch.ps1 碰——這兩者都不經過本 hook（guard-core
    # 只管 Bash/PowerShell 工具呼叫）。agent 殼裡沒有合法理由寫入或代跑該腳本。
    #
    # 【R-M1 修正前的洞】原版兩條規則分別是「指令任何位置含讀取動詞才放行，否則
    # 一律 deny」與「指令字面含 preapprove-webfetch.ps1 就一律 deny」。實測這兩條
    # 誤殺大量日常治理指令：`git add/commit/diff …preapprove-webfetch.ps1`、
    # `Get-Content .../preapprove-webfetch.ps1`（讀原始碼）、
    # `rg -n claude-guard-webfetch .governance`、
    # `Select-String -Path $env:TEMP/claude-guard-webfetch/...`、
    # `Get-Content …\x.txt 2>$null`（`>` 被當成寫入動詞）、`(Get-Item …).Length`
    # （Get-Item 不在讀取動詞白名單）全部被誤擋。
    #
    # 【修法】兩條規則改成只認「形狀」，不是「含有字面字串就處置」：
    #   - 腳本名規則只擋「呼叫形狀」：指令字面含 preapprove-webfetch 這個子字串
    #     **且**該處位於呼叫位置（段首或殼分隔符之後緊接 pwsh/powershell、呼叫
    #     運算子 & 後接空白、dot-source 的 . 後接空白或路徑分隔符，或指令含
    #     -File 旗標）。只是「提到」這個檔名（git add/commit/diff、Get-Content
    #     讀原始碼、rg/Select-String 搜尋）不構成呼叫形狀，放行。
    #   - 目錄規則只擋「寫入形狀」：明確的寫入動詞／API（Set-Content、Out-File、
    #     Add-Content、New-Item、Copy-Item／copy／cp、Move-Item、Rename-Item、
    #     Clear-Content、Set-ItemProperty、mklink、Tee-Object／tee、touch、
    #     python 的 open(、[IO.File]::Write*、(Get-Item …).LastWriteTime=），
    #     或重導向的**目標**本身含這個目錄字面（`2>$null` 這類 stderr 丟棄不算
    #     寫入——目標是 `$null`，不含目錄字面，天然就不會比對到）。沒有寫入
    #     形狀＝放行，即使指令字面提到這個目錄（讀取／列舉／搜尋／查屬性都是
    #     合法診斷用途）。
    #
    # 【F3，已知限制，明文記錄，不是沒寫好】字串比對結構上擋不住「執行期才組出
    # 字面字串」的繞法：變數/字串拼接（$a+$b、Join-Path 拼目錄名、bash
    # `$a-$b`）、萬用字元（`?`／`*` 取代字元讓字面不連續）、base64 等編碼、
    # Get-ChildItem 萬用字元取腳本物件後再呼叫。這些攻擊在這一層**不會出現**
    # 「claude-guard-webfetch」或「preapprove-webfetch」這兩個連續子字串，沒有
    # 東西可比對——這是這一層（Bash/PowerShell 工具呼叫的靜態字面比對）設計射程
    # 的邊界，不是規則寫漏。真正的防線在
    # .governance/bin/preapprove-webfetch.ps1 本身的互動式閘門（F5：非 TTY 或
    # 輸入/輸出被重導一律拒絕且不寫檔）——agent 殼呼叫腳本時 stdin/stdout 一定是
    # 重導的，就算字面比對被繞過，腳本自己仍會拒絕執行。已固化進
    # guard-cases.jsonl 的 webfetch-preapprove-bypass-* 案例裡，字面抓不到的那些
    # expect 標為 pass 並在 note 寫明此限制，不留假紅燈也不假裝擋得住。
    #
    # 【F3 措辭修正，2026-10-03 修補簡報 fix-3】上一段「真正的防線在 F5」只對
    # 「繞過這一層、但最終仍跑進 preapprove-webfetch.ps1 本體」的案例（腳本名
    # 拆字串拼接／bash glob／Get-ChildItem 取物件再呼叫）成立——這些繞法會
    # 真的執行到那支腳本，F5 互動式閘門攔得住。但另外四條直接把寫入動作對準
    # claude-guard-webfetch 目錄字面的繞法（目錄名拼接、bash 變數拼接、萬用
    # 字元、base64 編碼路徑）根本不經過那支腳本，F5 對它們沒有意義——這四條
    # 「直接寫入該目錄沒有結構性防線（同帳號程序本就能寫），此層只是摩擦＋
    # 稽核」，殘餘風險由 never-dedup 安全網與 12 小時上限兜底。另外，F5 本身的
    # 測試逃生口（GUARD_PREAPPROVE_TEST_MODE）已限制為非預設目錄且帶 testmode
    # 標記（F9／F12：2026-10-03 fix-3b 補上 reparse point／8.3 短名的路徑層
    # 檢查，以及 guard-mcp.ps1 讀檔時的內容層標記兜底——review-3 實測一個名字
    # 無害的 junction 就能讓 F9 的純字串比對通過、卻把檔案實際寫進真實預設
    # 目錄，詳見 preapprove-webfetch.ps1 的 F12 註解），否則該逃生口本身也會
    # 是一條能被 agent 殼（繞過這一層字串比對後）觸發的旁路。逐條措辭見
    # guard-cases.jsonl 與 .governance/specs/2026-10-02-webfetch-preapproval.md
    # 「2026-10-03 fix-3／fix-3b」段。
    #
    # 【F13，同輪 review-3b 補】覆寫目錄葉名含萬用字元字元類（[ ] * ?）的繞法——
    # 路徑層由 preapprove-webfetch.ps1 的 Test-SafeTestStateDir 直接拒收該字元類，
    # 寫入層所有可用 -LiteralPath 的 cmdlet 已全部改用；這兩層同樣都在腳本本體
    # 內，不經過本 hook，與上面 F12 同理不是這一層的射程。
    # 【2026-10-08 v2】上面兩條規則改由 Test-WfScriptInvoke／Test-WfDirWrite 判定：維持整串語意
    # （10-07 曾改成逐片段，攻擊後證實丟掉約 960 條舊擋寫法而改回），只修 `&&` 被當成呼叫運算子、
    # 補直接寫路徑呼叫／-FilePath／啟動器字樣等舊版漏擋、重導向判定改線性。理由與已知誤殺見那兩個
    # 函式上方的說明區塊與 .governance/specs/2026-10-02-webfetch-preapproval.md §7。
    if (Test-WfScriptInvoke -Command $cmd -Segments $segments) {
        return @{ decision = 'deny'; why = 'preapprove-webfetch.ps1 只准使用者在終端親手執行，agent 殼裡沒有合法理由代跑該腳本（會自我核准 WebFetch 預放行清單）' }
    }
    if (Test-WfDirWrite -Command $cmd -Segments $segments) {
        return @{ decision = 'deny'; why = 'claude-guard-webfetch 目錄（WebFetch 預放行檔）偵測到寫入形狀（寫入動詞／API 或重導向目標落在此目錄），只准使用者在終端親手執行 .governance/bin/preapprove-webfetch.ps1 寫入' }
    }

    # ──────────────────────────────────────────────────────
    # 3) DENY 樣式：災難級、不可逆
    # ──────────────────────────────────────────────────────
    $denyPatterns = @(
        @{ rx = 'git\s+push\b[^;&|]*(--force(?!-with-lease)\b|\s-f\b)'; why = 'git push --force / -f（覆蓋遠端歷史；如有需要請改 --force-with-lease 並經使用者確認）' },
        @{ rx = 'git\s+push\b[^;&|]*\s\+\S+';       why = 'git push refspec 強推（+branch 等同 --force）' },
        @{ rx = '\bDROP\s+(TABLE|DATABASE|SCHEMA)\b'; why = 'SQL DROP（破壞性結構操作）' },
        @{ rx = '\bTRUNCATE\s+TABLE\b';             why = 'SQL TRUNCATE（清空資料表）' },
        @{ rx = '\bmkfs(\.|\s)';                    why = '格式化檔案系統' },
        @{ rx = '\bdd\s+[^;&|]*of=/dev/';           why = 'dd 直接寫入磁碟裝置' },
        @{ rx = 'format-volume|clear-disk|initialize-disk'; why = 'PowerShell 磁碟格式化／清除' },
        # 2026-07-26（Antigravity adapter 對等化）：以下三條原本只存在於 .agents/antigravity-guard.ps1
        # 的自含 deny 清單。把該檔改成薄 shim 之前必須先補進 core，否則這些指令會從「現行 deny」
        # 退化成「完全放行」（實測 pass，見交接紀錄）。補進 core 而非 shim ＝ 三家 adapter 共同受益。
        #
        # (1) legacy `format <碟>:`（cmd 的格式化指令；core 原本只認 format-volume/clear-disk）。
        #     **必須錨定段首**：不錨定會誤殺 `dotnet format C:\repo\x.sln`（實測該字串含 "format C:"）。
        #     `[A-Za-z]:\\?(\s|$)` 要求磁碟代號就是整個目標——後面接路徑（C:\repo\…）即不命中。
        @{ rx = '(^|[;&|])\s*format(\.com)?\s+(/\S+\s+)*[A-Za-z]:\\?(\s|$)'; why = 'legacy format <磁碟>:（格式化整顆磁碟）' },
        # (2) 重導直接寫入區塊裝置（core 原本只認 `dd … of=/dev/`，一般 `> /dev/sda` 完全放行）。
        #     只列真實區塊裝置名，故 `> /dev/null`／`/dev/stdout`／`/dev/tty` 不受影響。
        @{ rx = '>>?\s*/dev/(sd[a-z]|hd[a-z]|vd[a-z]|xvd[a-z]|nvme\d|mmcblk\d|disk\d)'; why = '重導直接寫入區塊裝置（毀磁碟）' },
        # (3) Windows 原生裸磁碟路徑（`of=\\.\PhysicalDrive0`）——posix `/dev/` 在 Windows 的對應寫法。
        @{ rx = '\bdd\b[^;&|]*of=\\\\[.?]\\physicaldrive'; why = 'dd 直接寫入 Windows 實體磁碟（\\.\PhysicalDriveN）' },
        @{ rx = ':\(\)\s*\{\s*:\s*\|\s*:';          why = 'fork bomb' },
        # 機密外洩（2026-07-11 依社群研究補；deny 級連 --dangerously-skip-permissions 都擋得住）：
        # 把機密檔上傳到網路——幾乎無正當日常用途
        # 2026-10-07（session 3be9ade0）：原寫法 `A[^;&|]*B[^;&|]*C` 在 A、B 重複出現時是立方級
        # （`curl -T` 重複 2000 次、16 KB 就超過 150 秒），又排在本陣列最後，逾時放行會連帶後面的
        # 詢問級規則一起失效。改成「片段起點＋原子群組取第一次出現」：同一片段內「先 A、再 B、再 C」
        # 存不存在，取第一個 A、它之後第一個 B 就判得出來（最早的選擇留給後面最多空間），語意不變、
        # 線性。-F 那一支原本是 `-F\s+[^;&|]*@` 再接 C，拆成獨立一條。耗時由 test-guard-perf.ps1 釘住。
        @{ rx = '(?:^|[;&|])(?>[^;&|]*?(?:curl|wget|iwr|invoke-webrequest)\b)(?>[^;&|]*?(?:-T\s|--upload-file|-d\s*@|--data(?:-binary|-raw|-urlencode)?[= ]@))[^;&|]*(?:\.env|\.pem|\.key|id_rsa|id_ed25519|credentials|\.pfx|secrets?\.(?:json|ya?ml))'; why = '把機密檔（.env/私鑰/憑證）上傳到網路' },
        @{ rx = '(?:^|[;&|])(?>[^;&|]*?(?:curl|wget|iwr|invoke-webrequest)\b)(?>[^;&|]*?-F\s)(?>[^;&|]*?@)[^;&|]*(?:\.env|\.pem|\.key|id_rsa|id_ed25519|credentials|\.pfx|secrets?\.(?:json|ya?ml))'; why = '把機密檔（.env/私鑰/憑證）上傳到網路' },
        # ──────────────────────────────────────────────────────
        # 2026-10-10（spec .governance/specs/2026-10-10-termination-guard-redesign.md v0.3，使用者裁定）：
        # 程序終止類**從 ask 改 deny，無豁免**。理由：2026-10-02 一手觀測——workflow 背景子 agent 的
        # 終止指令被兩份 hook 回 ask 後 93 秒執行、逐字稿無核准紀錄；ask 在背景子 agent 內不是硬關卡。
        # 使用者 10-02／10-10 裁定：終止類不靠確認框，擋下並在對話裡問。
        # 「只是提到」（commit 訊息、grep、文件）不做解析式豁免（兩輪紅隊：豁免＝執行原語黑名單，漏一個
        # 就放行、引號語意依殼不同），改道：Grep／Read 工具、`git commit -F 檔`、`add-guard-case -CommandFile`。
        # 09-20 版本的三條 ask（終止動詞／WMI·CIM·.Kill()／-EncodedCommand）就是下面前三條，原文照搬。
        # guard-bash 的 Deny 對這一類會印改道說明、不回顯指令原文，並做 D5 計數（同一 agent_id 第二次撞到就寫 taint）。
        @{ rx = '(^|[\s;&|(){`"''/\\=:])(taskkill|tskill|pkill|killall|stop-process|spps)(\.exe)?(?![\w.-])'; why = '程序終止指令（2026-09-19 事故；2026-10-10 起 deny 無豁免）：只准用 with-child.mjs 收自己登記的 PID；按名稱／篩選／埠／迴圈／變數殺一律擋下，要動別的程序在對話裡問使用者' },
        @{ rx = '(?:^|[;&|])(?>[^;&|]*?\bwmic(?:\.exe)?\b)(?>[^;&|]*?\b(?:win32_)?process\b)[^;&|]*\b(?:delete|call\s+terminate)\b|(?:^|[;&|])(?>[^;&|]*?\b(?:invoke-cimmethod|invoke-wmimethod)\b)[^;&|]*\bterminate\b|\.(kill|terminate|closemainwindow)\s*\('; why = '程序終止（WMI／CIM Terminate、.Kill()／.CloseMainWindow()；2026-10-10 起 deny）：只准用 with-child.mjs 收自己登記的 PID' },
        # 旗標拼法（2026-10-10 本機實測 scratchpad probe-enc-prefix.ps1，pwsh 7 與 5.1 各 19 種）：encodedcommand 的**任何前綴**
        # （-e／-en／-enco／…／-encodedcom）都會執行，`-ec` 是獨立別名，前綴可用 `-`、`/`、`--`（5.1 不吃 `--`）。
        # 寫成明列前綴而不是 e[a-z]*，避免吃到 -ExecutionPolicy／-ep／-Encoding／-env。
        # （同日第一版用巢狀可選群組，括號少一個 → .NET 拒絕編譯 → Test-GuardRx 的 fail-closed 把**每一條**指令判 deny；
        #  被 test-core-cmd／parity／perf 正控制同時抓到。改寫成明列，並以 scratchpad validate-rx.ps1 逐條編譯驗過。）
        @{ rx = '\b(powershell|pwsh)(\.exe)?\b[^;&|]*\s[-/]{1,2}(ec|e|en|enc|enco|encod|encode|encoded|encodedc|encodedco|encodedcom|encodedcomm|encodedcomma|encodedcomman|encodedcommand)\b'; why = '程序終止類同級：PowerShell -EncodedCommand（base64 指令，內容不可靜態判定；2026-10-10 起 deny，近 30 天 13 筆 ask 改走明碼或 -File）' },
        # 裸 `kill`：只抓「kill 後接訊號／PID／具名參數的形狀」，不抓英文句子裡的 kill、`kill -l`、`kill -0`（只探測存活）、
        # `kill %1`（job spec）、`docker|podman [container] kill`（容器非宿主程序）。2026-10-10 攻擊語料 variant-3：for 迴圈內 kill -9 $p 現況放行。
        # 訊號名列舉而不用 -[A-Z]+：比對是不分大小寫的，泛寫會把 `kill -l` 也吃進去（攻擊案 term-v03-barekill-signame 抓到 -KILL 無 SIG 前綴漏掉）。
        # 階段 1 審查（major）補：PowerShell 別名 kill＝Stop-Process 的 -Name／-Id／-ProcessName／-InputObject；bash 的 "$p"、${p}、$(pgrep …)、
        # 反引號、`-n N`、`-s` 黏著訊號、`--` 後接 PID；管線末端或 xargs 末端只放 kill；`% Kill`／`ForEach-Object [-MemberName] Kill`。
        @{ rx = '(^|[\s;&|(){`"''/\\=:])(?<!(docker|podman)(\s+container)?\s+)kill(\.exe)?\s+(-[1-9][0-9]*\b|-s\s*\S+|-n\s*[0-9]+\b|--\s+\S|-(SIG)?(KILL|TERM|HUP|INT|QUIT|STOP|CONT|USR1|USR2|ABRT|SEGV|ALRM|PIPE)\b|-(name|id|processname|inputobject)\b|["'']?\$[\w{(]|`|[0-9]+\b)|(\|\s*|\bxargs\s+(-\S+\s+)*)kill(\.exe)?\s*($|[;&|)])|(^|[\s;&|(){])(%|foreach-object)\s+(-membername\s+)?kill\b'; why = '程序終止指令（裸 kill／PowerShell kill 別名接訊號／PID／具名參數／管線；2026-10-10 起 deny）：只准用 with-child.mjs 收自己登記的 PID' },
        # 偵錯埠啟動瀏覽器（2026-11-08 規格 .governance/specs/2026-11-08-remote-debugging-guard.md v1.0，使用者 2026-11-07／11-08 四項定案）：
        # 【事故】2026-10-09 22:15 kb-bot M1 Task 13 子代理經 with-child 在 claude.exe 底下啟動 headless Chrome＋--remote-debugging-port，
        # 2 秒後 Defender 行為偵測判 Behavior:Win32/LummaStealer.CER!MTB、處置是終止 claude.exe 主程序（整個 session 被殺）；10-10 又犯一次
        # （Defender 當次沒出手，屬機率性）。替代做法：Chrome CLI --headless=new --screenshot=… 不開偵錯埠、專屬 --user-data-dir；互動用同源外框頁。
        # 【判定】同一片段（以 ; & | 切開；換行已在核心第一步正規化成 ` ; `）內同時出現①瀏覽器執行檔名（chrome／chromium／msedge／brave，可帶 .exe；
        # chrome 涵蓋 chrome-headless-shell 與 google-chrome(-stable)、chromium 涵蓋 chromium-browser，chromedriver／msedgewebview2 因字詞邊界不命中）、
        # ②前綴 --／-／／ 的 remote-debugging-port，不限先後。比對不分大小寫（Test-GuardRx 預設）。deny、無豁免。
        # 【使用者定案】「只是提到」（commit 訊息、rg）也擋、不做解析式豁免（改道 Grep／Read 工具或 git commit -F 檔案）；
        # --remote-debugging-pipe 先不擋、只觀察（是否觸發 Defender 未實測）；Electron 類（code、msedgewebview2）放行；node --inspect 放行。
        # 【殘餘風險（規格 §3，守門擋不到，明文）】①程式內部啟動 Chrome＋偵錯埠：指令列只看到 npm test（已知：invest-hub test/helpers/cdp.mjs，
        #   交接卡已加警告）；②呼叫內含偵錯埠的腳本：指令列只看到 pwsh -File（已知：media2notes launch-course-chrome.ps1，9222 埠，交接卡已加警告）；
        #   ③執行期組字（變數拼接、萬用字元、base64）：與終止類、webfetch 規則同一邊界（F3），只靠規則；
        #   ④函式庫自帶旗標（Playwright 等）：旗標在函式庫內部，Playwright 預設走 pipe【推測，本機未找到安裝檔可查】，只靠規則。
        #   旗標前綴 -、/ 與大小寫變體 Chrome 是否真的接受：未實測【推測】（實測＝用偵錯埠啟動 Chrome＝事故形狀，不做），規則一律涵蓋（保守）。
        # 【why 類別】開頭固定「以偵錯埠啟動瀏覽器」：guard-bash／antigravity-guard 靠它不回顯指令原文、改印改道說明；不含「程序終止」「with-child 登記目錄」
        # 「WITH_CHILD_DIR」字樣，所以不計 D5、不蓋掉上面三類既有 deny 的 why 類別（它們在陣列前面、先命中先回傳）。
        # 【續行接回（總審 F4 M1，2026-11-09）】A1 把換行換成「 ; 」，行尾反斜線（bash）或反引號（PowerShell）續行的長指令，瀏覽器名與旗標會被切到不同片段而整串放行
        # （2026-10-09 事故原形拆成三行即 pass）。片段字元類改成「非 ; & | 的字元，或緊接在『反斜線／反引號＋空白』之後的那個 ;」（(?<=[\\`] ); 只吃 A1 產生的續行分隔符），
        # 兩個 lookahead 共用。殘餘：續行後的下一行其實是獨立指令的情形不會誤擋（只有行尾接續符才接回）；核心其他規則的續行缺口（如 git push --force 降成 ask）不在本規則範圍。
        # 【比對起點不含被接回的分號（總審 F4 第二輪 V1，2026-11-09）】被接回的續行分號只准出現在 lookahead 的字元類裡、不當比對起點（起點為 ^、不被續行接回的 ;、&、|）；
        # 否則每個被接回的分號都成了新起點、每個起點都掃到片段結尾＝二次方，600 行續行的無害 heredoc 會撞 Test-GuardRx 的 500 ms 上限、逾時當命中而誤 deny。
        # 耗時由 test-guard-perf.ps1 的續行 300／600 行案例釘住（還原成只有 [;&|] 起點的 5f14b36 版時 600 行案例紅）。
        # （規則本體 2026-11-18 起移到本陣列最後、R1／R1b 與跨 session 兩條之後，理由與 B2 變數形狀見該處註解。）
        # R1：with-child 登記目錄＋寫入動詞同時出現 → deny（偽造登記；2026-10-10 攻擊語料 registry-1～6 現況零規則全放行）。
        # 階段 1 審查（major／minor）後的形狀：①兩個目錄字面 session-state 與 with-child **各自**出現即可（擋 cd 進 session-state 再對
        # with-child/ 相對路徑寫入）；②寫入動詞集合與 Test-WfDirWriteWhole 的 verbRx 對齊再加刪除／改名／sed -i／writeFileSync；
        # ③重導向排除 stderr 丟棄形狀（2>&1、2>$null、>/dev/null、>nul），唯讀列目錄帶 2>&1 不再被當寫入（minor-4）。
        # 殘餘（明文）：直譯器執行期組路徑寫檔、萬用字元／變數拼出目錄名、8.3 短名——字面比對層看不到，與 webfetch 目錄規則 F3 同一邊界。
        @{ rx = '^(?=[\s\S]*\bsession-state\b)(?=[\s\S]*\bwith-child\b)(?=[\s\S]*((?<![0-9])>>?(?!\s*["'']?(\$null|/dev/null|nul\b|&[0-9]))|\b(set-content|sc|out-file|add-content|ac|new-item|ni|copy-item|cpi|copy|cp|move-item|mi|mv|move|rename-item|rni|ren|rename|clear-content|clc|set-itemproperty|mklink|tee|tee-object|touch|robocopy|xcopy|rm|del|erase|remove-item|ri|rmdir|rd|unlink|truncate|install)\b|\bsed\s+-[a-z]*i|\[(system\.)?io\.file\]::\w+|\b(writefile|appendfile|copyfile|renamefile|createwritestream|unlink|rename|rm)(sync)?\s*\(|\bopen\s*\(|\.lastwritetime(utc)?\s*=))'; why = '寫入 with-child 登記目錄（偽造／竄改程序登記；2026-10-10 起 deny）：登記只能由 with-child run 或使用者親手 adopt 建立' },
        # R1b（階段 1 審查 major-3）：with-child.mjs 接受 %TEMP% 底下任何 WITH_CHILD_DIR（測試注入用），而 %TEMP% 是 agent 可寫的——
        # 在殼層設定這個變數再 stop，等於自備一個不受 R1 字面保護的登記目錄。agent 殼裡沒有合法理由設定它（測試套件在行程內設、不經指令行）。
        @{ rx = '\bWITH_CHILD_DIR\s*=|\$env:WITH_CHILD_DIR\s*=|setenvironmentvariable\s*\([^)]*WITH_CHILD_DIR|\b(set|setx|export|env)\s+WITH_CHILD_DIR\b'; why = '設定 WITH_CHILD_DIR（自備 with-child 登記目錄＝繞過 R1 登記保護；2026-10-10 起 deny）：登記目錄固定在 session-state/with-child，測試注入只准在測試行程內' }
        # 2026-10-10（D8 審查 finding：--cross-session 與冒名環境變數沒有機械閘門）：with-child.mjs stop 只終止
        # 「本 session 登記」的程序，跨 session 要 --cross-session；呼叫者身分來自 CLAUDE_CODE_SESSION_ID。
        # 若 agent 被拒一次後能自己加旗標、或設／清環境變數冒名重試，整道 session 比對形同虛設且全程不經過使用者。
        # 所以這兩條在 agent 殼裡直接 deny：跨 session 終止、改寫身分變數都只准使用者在自己的終端機親手做。
        # 形狀＝「with-child(.mjs) 之後緊接 stop 子命令」（stop 在 with-child 前面的 grep／commit 訊息不算）
        # ＋整串任何位置出現旗標字樣（容許 --cross-"session" 這類引號／符號拆字；整串比對才抓得到
        # `F=--cross-session; … stop 1 $F` 與 `&&` 串接）。依使用者偏好「擋下＋對話說明」，不彈確認框。
        # 殘餘風險（字串層結構性）：旗標或變數名用變數拼接／base64／寫成腳本檔再執行會漏；agent 仍可直接讀登記 JSON。
        # 這層只是增加摩擦，配合 cross-session-audit.log 事後可追查；真正的邊界是使用者在對話裡的同意。
        @{ rx = '^(?=[\s\S]*with-child(?:\.mjs)?[''"]?\s+[''"]?stop(?![\w-]))(?=[\s\S]*cross[^a-z0-9;&|]{0,8}session)'; why = 'with-child.mjs stop 帶 --cross-session（跨 session 終止他人登記的程序）：agent 不得自行加旗標。請在對話裡列出 PID、擁有者 session 與理由，由使用者在自己的終端機親手執行' },
        @{ rx = '^(?=[\s\S]*with-child(?:\.mjs)?[''"]?\s+[''"]?stop(?![\w-]))(?=[\s\S]*claude_code_session_id)'; why = 'with-child.mjs stop 與 CLAUDE_CODE_SESSION_ID 出現在同一串指令（設定／清除／抄寫身分變數冒名繞過 session 比對）：agent 不得改寫呼叫者身分。被拒請在對話裡列出 PID、擁有者 session 與理由，由使用者在自己的終端機親手執行' },
        # 偵錯埠啟動瀏覽器（規則說明、事故與殘餘風險見上方「偵錯埠啟動瀏覽器」註解塊；規格 2026-11-08-remote-debugging-guard.md）。
        # 【位置：陣列最後（2026-11-18 next-batch B1，總審 F4③）】原本排在 R1 前面。偵錯埠規則的 why 不含「程序終止｜with-child 登記目錄｜WITH_CHILD_DIR」，
        #   guard-bash 的 Deny 靠 why 類別決定要不要計 D5；混合指令（寫 with-child 登記目錄＋偵錯埠啟動瀏覽器）先命中本規則就不計 D5，
        #   子代理可反覆偽造登記而不寫 taint。移到 R1／R1b 之後＝混合指令先吃 R1 的 why、照常計 D5。
        #   殘餘：混合指令只顯示 R1 的理由、看不到偵錯埠改道說明（改掉登記目錄寫入重跑後才會看到偵錯埠那條；一輪重試收斂）。
        #   評估「R1 理由後附另命中偵錯埠規則一句」未做：why 字串是 guard-bash／antigravity-guard 判類別的鍵，附加句要同步動兩支轉接層與其測試，
        #   換到的只是少一輪重試。R1 白名單放行的形狀（說明文字含兩個登記字面）＋偵錯埠旗標：R1 的 hit 被白名單翻成 false、落到本規則 deny、仍不計 D5（測試 16d.6）。
        # 【B2 變數形狀（2026-11-18）】瀏覽器路徑放在變數（$chromePath、$env:CHROME_PATH、${msedgeExe}、bash 的 $CHROME_BIN）時，名字後面接識別字元，
        #   原本 \b 不成立而漏擋。第二個選擇支：瀏覽器名**緊接在** $、$env:、${、${env: 之後，後面允許接英數或底線；識別字裡含 webview2 或 driver 就排除
        #   （msedgewebview2、chromedriver 是 1617 行起註解的刻意放行，變數名 $msedgewebview2Path／$env:CHROMEDRIVER_PATH 同樣放行）。
        #   殘餘（已知）：變數名不含瀏覽器字樣（$exe）字面比對看不到；$script:／$global: 等範圍前綴下的變數名未涵蓋；與執行期組字同一邊界。
        @{ rx = '(?:^|(?<![\\`] );|[&|])(?=(?:[^;&|]|(?<=[\\`] );)*?(?:\b(?:chrome|chromium|msedge|brave)(?:\.exe)?\b|(?<=\$|\$env:|\$\{|\$\{env:)(?:chrome|chromium|msedge|brave)(?![A-Za-z0-9_]*(?:webview2|driver))))(?=(?:[^;&|]|(?<=[\\`] );)*?(?:^|[^\w-])(?:--|-|/)remote-debugging-port\b)'; why = '以偵錯埠啟動瀏覽器（2026-10-09 Defender 判竊密木馬並終止整個 claude.exe）：截圖改用 Chrome CLI --screenshot（--headless=new --screenshot=檔 --window-size=… 並帶專屬 --user-data-dir），互動用同源外框頁；說明見 memory defender-cmdline-ml-false-positive 第二型。只是要提到這些字：改用 Grep／Read 工具或 git commit -F 檔案' }
    )
    $script:R1WlShape = $null
    foreach ($p in $denyPatterns) {
        # R1（寫入 with-child 登記目錄）：舊版 rx 原文當 deny 底；命中後只有整段吻合已知誤擋形狀才放行（乙組 #3b，設計說明在 Get-R1KnownMisfire 上方）。
        $hit = Test-GuardRx $cmd $p.rx      # 逾時＝判斷不了＝當作命中（2c-B）
        if (($hit -eq $true) -and $p.why.StartsWith('寫入 with-child 登記目錄', [System.StringComparison]::Ordinal)) {
            $wlShape = Get-R1KnownMisfire $Command
            if ($null -ne $wlShape) { $script:R1WlShape = $wlShape; $hit = $false }
        }
        if ($hit) { return @{ decision = 'deny'; why = (Get-GuardRxWhy $hit $p.why) } }
    }

    # cmd 正規化 4/4（2026-07-25）：verb-anywhere——cmd 刪除家族(rmdir/rd/del/erase)含 /s 遞迴
    # 但動詞不在段首（如 `for /d %i in (...) do rd /s /q %i`，段首是 for，分類器錨定段首動詞會漏）。
    # 目標經迴圈/變數展開靜態不可判定，保守升 ask（deny 已於上方 denyPatterns 先行，故此處只補 ask）。
    # 段首即為刪除動詞者（如 `rd /s /q node_modules`）不在此列——那些已由 Get-DeleteClassification 正確處理。
    foreach ($seg in $segments) {
        $st = $seg.Trim()
        if ($st -inotmatch '^(rmdir|rd|del|erase)\b' `
                -and $st -imatch '\b(rmdir|rd|del|erase)\b' `
                -and $st -imatch '(^|\s)/s(\s|$)') {
            return @{ decision = 'ask'; why = "cmd 刪除家族含 /s 遞迴、動詞非段首（目標經迴圈/展開靜態不可判定）（$st）" }
        }
    }

    # 刪除分類器暫存的 ask 在此回傳（所有 deny 規則都已跑完；見上方 $pendingAsk 說明）
    if ($null -ne $pendingAsk) { return $pendingAsk }

    # ──────────────────────────────────────────────────────
    # 4) ASK 樣式：使用者「先問」清單 → 強制確認框
    # ──────────────────────────────────────────────────────

    # SQL 整表刪除：DELETE FROM 無 WHERE（2026-07-11 紅隊實測穿透後補）
    $hit = Test-GuardRx $cmd '\bDELETE\s+FROM\b'
    if ($hit -and -not (Test-GuardRxExcluded $cmd '\bWHERE\b')) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit 'DELETE FROM 無 WHERE 條件（整表刪除）') }
    }

    # 機密讀取/傾印（2026-07-11 依社群研究補）：讀機密檔或傾印含 token 的環境變數。
    # 這些有正當除錯用途（故用 ask 不用 deny），但輸出可能進 log/被截圖外流，先問。
    # .env.example / .sample / .template / .pub 是公開範本，豁免。
    $hit = Test-GuardRx $cmd '(^|[\s;&|])(cat|type|bat|less|more|head|tail|get-content|gc)\b[^;&|]*\.env\b'
    if ($hit -and -not (Test-GuardRxExcluded $cmd '\.env\.(example|sample|template)\b')) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '讀取 .env（可能含 token／金鑰，輸出恐外流）') }
    }
    # 2026-07-26 裁決：補 auth.json（各家 CLI 的 OAuth token 慣用檔名，如 ~/.codex/auth.json），
    # **維持 ask 不升 deny**——同組機密（.env／私鑰／credentials）都是 ask，只升一條會造成
    # 「同類風險兩種處置」的內部不一致，那正是 policy 分岔的起點。deny 的摩擦成本也被低估：
    # deny 是硬擋、連 --dangerously-skip-permissions 都繞不過，除錯時只能改 hook，而「養成改
    # hook 的習慣」比偶爾多按一次確認危險得多。
    # 註：`\bauth\.json` 的 \b 不會誤命中 oauth.json（o 與 a 之間無詞界）。
    # 2026-10-07：原寫法的 `credentials[^;&|]*\.json` 讓整條在讀取動詞與 credentials 都重複時成為立方級；
    # 拆成兩條「片段起點＋原子群組取第一次出現」（語意不變、線性），見上方 curl 上傳規則的說明。
    $hit = Test-GuardRx $cmd '(?:^|[;&|])(?>[^;&|]*?(?<=^|[\s;&|])(?:cat|type|bat|get-content|gc)\b)[^;&|]*(?:id_rsa|id_ed25519|id_ecdsa|\.pem\b|\.pfx\b|\.p12\b|(?<!\.pub)\.key\b|\bauth\.json|secrets?\.(?:json|ya?ml|toml))'
    if (-not $hit) { $hit = Test-GuardRx $cmd '(?:^|[;&|])(?>[^;&|]*?(?<=^|[\s;&|])(?:cat|type|bat|get-content|gc)\b)(?>[^;&|]*?credentials)[^;&|]*\.json' }
    if ($hit -and -not (Test-GuardRxExcluded $cmd '\.(pub|example|sample|template)\b')) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '讀取私鑰／憑證／機密檔（輸出恐外流）') }
    }
    # 2026-12-03（待裁決 2026-11-21 L2 條後續 (a)(b)）：MCP 設定檔——桌面版 claude_desktop_config.json、
    # 使用者層 ~/.claude.json、專案 .mcp.json——的 mcpServers.*.env 常放明文 token（11-21 實例：派工腿讀桌面版設定檔，
    # NOTION_TOKEN 進了工具輸出）。Read／Grep 工具由 guard-read-secrets 管，這裡管指令：讀檔動詞
    # （cat／type／bat／less／more／head／tail／Get-Content／gc）、**帶檔名直接搜**的動詞
    # （grep／egrep／fgrep／rg／Select-String／sls／findstr）、文字處理動詞（jq／yq／sed／awk／nl／od／xxd／strings／
    # tac／sort／cut／base64／Format-Hex），以及 `python -m json.tool`、`node -p／-e`。
    # 檔名比對的設計：
    #   - 桌面版要求名稱後面接到 `.json`（同一個 token 內）→ 只拿 `claude_desktop_config` 當搜尋字串不問；
    #     `config` 後緊接字母數字（configurator）不中；容忍 `.json.bak-日期` 這類備份尾巴。
    #   - `.claude.json`／`.mcp.json` 前面不能是字母數字或連字號（`my.claude.json` 不中）、`json` 後不能接字母數字
    #     （`.mcp.jsonc` 不中）。跳脫過的搜尋樣式 `\.claude\.json` 因為中間夾反斜線而不中。
    #   - 範本（.example／.sample／.template）的排除只看**緊接在檔名後面**的副檔名（字元限 `[\w.-]`）。
    #     審查腿第 1 輪（Fable）：原本掃到整個 token 結尾，`.mcp.json,x.example`（PowerShell 路徑陣列）、
    #     `.mcp.json{,.example}`（bash 大括號）、`.mcp.json\a.example\..`（收合後是本體）都被當範本放行。
    #   - 審查腿第 2 輪 P12／P13：比照 Read 守門容忍中綴（`.claude.backup.json`、`".mcp (1).json"`，中綴最多 40 字、
    #     不跨斜線）與 `.json` 後接數字（`.mcp.json2`）；`json` 後接字母（`.mcp.jsonc`）仍不中。
    # 判定由幾條互補的偵測組成，任一命中就問（都只會多問、不會讓別條放行）：
    #   (b)＋(d) 程序式（審查腿第 2 輪 P1／P2／P5 改寫，見 Test-McpProcRead）：先把引號**內容**換成等長空白，
    #       在剩下的文字裡找動詞——前面是開頭、空白、`; & | ( { ` = !` 都算（`$x = Get-Content …`、`if …; then cat`、
    #       `VAR=1 cat`、`sudo -u x cat`、`! cat` 都收得到），引號裡的英文單字不算（commit 訊息、echo 字串、
    #       JSON 字面的 "type" 不誤殺）——再回原字串的同一段找檔名；以及管線 `… 檔名 … | … | xargs <動詞>` 與
    #       `… 檔名 … | ForEach-Object { gc $_ }`。對兩份文字各跑一次：整條（A1 換行轉成的 ` ; ` 之後）、
    #       以及**逐行各自處理引號**後再串起來（前一行註解的單個撇號不會和下一行的引號配成一對；行尾 `\` 與反引號續行先接回）。
    #   (c) 殼包裹：`-c`、`/c`、`/k`、`-Command`、`iex`、`Invoke-Expression` 後面那個引號字串的內容，當成一條指令再判一次。
    #   R1–R4 正規式（第 1 輪版本保留）：對原字串與「引號內 ;&| 換成空白」的版本各比一次。原字串那一份專收
    #       「引號沒配對、換掉後把好幾段黏成一段」（`echo it's; cat .mcp.json`）。R3 收 find 的 `-exec <動詞>`；
    #       R4 收引號包住、含空白的執行檔路徑（`& "C:\Program Files\…\cat.exe" 檔名`，程序式那邊引號內容被換掉了看不到）。
    #   - 動詞後面緊接 `>`（寫檔）或 `<<`（heredoc）不算讀檔；但 `>&2`、`>/dev/stderr` 照算（內容仍進工具輸出）。
    # 刻意多問（接受的誤殺，測試釘住）：
    #   - 把檔名本身當搜尋字串（`grep -rn ".mcp.json" docs/`）：分辨不出樣式與檔名。要搜這個字串請寫成 `\.mcp\.json`。
    #   - heredoc 內文某一行以動詞字開頭、整條指令又出現檔名；R1 原字串那一份會把 commit 訊息裡「; more …」當成動詞。
    # 線性：各段以分隔字元為界、量詞不巢狀；程序式的動詞比對上限 500 次、正規式由 Test-GuardRx 的逾時接住，都往保守方向。
    # 誠實邊界：`[IO.File]::ReadAllText`、`python open()` 這類程式內讀檔、變數間接（先把路徑存變數再讀）、
    # 萬用字元（`.claude.jso?`、`*.json`）、引號或跳脫拆字（`.mcp.js""on`）、先 `cp` 成別名再讀、`git show HEAD:.mcp.json`、
    # `< 檔名 cat`（重導向寫在動詞前）、`$(< 檔名)`、`tr`／`diff`／`fc` 等清單外動詞、8.3 短檔名都不在射程內。
    $mcpCfgName = '(?:claude_desktop_config(?![a-z0-9])(?![\w.-]*\.(?:example|sample|template)(?![\w-]))[^''"`;&|,{}<>]{0,60}?\.json' +
                  '|(?<![\w-])\.(?:claude|mcp)(?![\w.-]*\.(?:example|sample|template)(?![\w-]))(?:[ ._-][^''"`;&|,{}<>\\/]{0,40}?)?\.json(?![a-z]))'
    $mcpVerb = '(?:cat|type|bat|less|more|head|tail|get-content|gc|grep|egrep|fgrep|rg|select-string|sls|findstr|jq|yq|sed|awk|nl|od|xxd|strings|tac|sort|cut|base64|format-hex|fhx)'
    $mcpExe = '["'']?(?:[\w.~:$-]*[\\/])*'
    $mcpR1 = '(?:^|[;&|(`{])\s*(?:(?:sudo|nice|time|env(?:\s+\w+=\S*)*|xargs(?:\s+-\S+)*)\s+)*' + $mcpExe +
             '(?:' + $mcpVerb + '(?:\.exe)?\b["'']?(?!\s*(?:>(?!\s*&|\s*/dev/std)|<<))|(?:python[0-9.]*|py)(?:\.exe)?\s+-m\s+json\.tool\b|node(?:\.exe)?\s+-(?:[pe]+|-eval|-print)\b)' +
             '[^;&|]*?' + $mcpCfgName
    $mcpR2 = '(?:^|[;&|])[^;&|]*?' + $mcpCfgName + '[^;&|]*\|\s*(?:xargs(?:\s+-\S+)*\s+' + $mcpExe + $mcpVerb + '\b|(?:get-content|gc|select-string|sls)\b)'
    $mcpR3 = '(?:^|[;&|])(?=[^;&|]*\s-exec(?:dir)?\s+' + $mcpExe + $mcpVerb + '\b)(?=[^;&|]*?' + $mcpCfgName + ')'
    $mcpR4 = '(?:^|[;&|(=])\s*&?\s*["''][^"'']*[\\/]' + $mcpVerb + '(?:\.exe)?["''][^;&|]*?' + $mcpCfgName
    $cmdQ = $null
    try { $cmdQ = [regex]::new('"[^"]*"|''[^'']*''', 'None', [TimeSpan]::FromMilliseconds(500)).Replace($cmd, [System.Text.RegularExpressions.MatchEvaluator] { param($m) $m.Value -replace '[;&|]', ' ' }) } catch { $cmdQ = $null }
    $hitRx = $false
    if ($null -eq $cmdQ) { $hitRx = 'timeout' } else { foreach ($t in @($cmd, $cmdQ)) { foreach ($r in @($mcpR1, $mcpR2, $mcpR3, $mcpR4)) { $h = Test-GuardRx $t $r; if ($h) { $hitRx = $h; break } }; if ($hitRx) { break } } }
    # 程序式 (b)＋(d) 與殼包裹 (c)
    $hitProc = $false; $hitWrap = $false
    try {
        $mcpVerbRx = Get-GuardRx ('(?<=^|[\s;&|(`{=!])(?:(?:[\w.~:$-]*[\\/])*' + $mcpVerb + '(?:\.exe)?\b(?!\s*(?:>(?!\s*&|\s*/dev/std)|<<))' +
                                  '|(?:python[0-9.]*|py)(?:\.exe)?\s+-m\s+json\.tool\b|node(?:\.exe)?\s+-(?:[pe]+|-eval|-print)\b)')
        $mcpNameRx = Get-GuardRx $mcpCfgName
        $mcpReaderRx = Get-GuardRx ('(?:^|[\s{(])(?:xargs\b[^;&|]*?(?<=[\s{(])(?:[\w.~:$-]*[\\/])*' + $mcpVerb + '\b|(?:get-content|gc|select-string|sls)\b)')
        # 第一份：整條（A1 之後）
        $hitProc = Test-McpProcRead -Blanked (Get-McpQuoteBlanked $cmd) -Orig $cmd -VerbRx $mcpVerbRx -NameRx $mcpNameRx -ReaderRx $mcpReaderRx
        # 第二份：先接回續行，逐行各自處理引號，再以 ` ; ` 串起來（與 A1 同樣的分隔）
        if (-not $hitProc) {
            $origNl = $Command -replace '(?:\\|`)\r?\n', ' '
            $blankNl = Get-McpQuoteBlanked $origNl -NoNewlineCross
            $hitProc = Test-McpProcRead -Blanked ($blankNl -replace '\r?\n', ' ; ') -Orig ($origNl -replace '\r?\n', ' ; ') -VerbRx $mcpVerbRx -NameRx $mcpNameRx -ReaderRx $mcpReaderRx
        }
        # (c) 殼包裹內的引號字串當成一條指令再判
        $wrapRx = Get-GuardRx ('(?:(?<![\w-])-c|/c|/k|-command|\biex|\binvoke-expression)\s+("(?:[\\`].|[^"\\`])*"|' + "'(?:''|[^'])*')")
        foreach ($wm in $wrapRx.Matches($cmd)) { $inner = $wm.Groups[1].Value; $inner = $inner.Substring(1, $inner.Length - 2); if (Test-McpProcRead -Blanked (Get-McpQuoteBlanked $inner) -Orig $inner -VerbRx $mcpVerbRx -NameRx $mcpNameRx -ReaderRx $mcpReaderRx) { $hitWrap = $true; break } }   # [mut:mcpcfg-wrap]
    } catch { $hitProc = 'timeout' }
    $hit = $false; foreach ($hv in @($hitRx, $hitProc, $hitWrap)) { if ($hv) { $hit = $hv; break } }   # [mut:mcpcfg-rule]
    if ($hit) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '讀取或搜尋 MCP 設定檔（claude_desktop_config.json／.claude.json／.mcp.json；mcpServers 的 env 常含明文 token，輸出恐外流）') }
    }
    $hit = Test-GuardRx $cmd '\bprintenv\b|(get-childitem|gci|ls|dir)\s+env:|\benv\s*$'
    if ($hit) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '傾印全部環境變數（可能含 token／金鑰）') }
    }
    $hit = Test-GuardRx $cmd '(echo|write-output|write-host)\s+["'']?\$(\{)?(env:)?\w*(TOKEN|SECRET|KEY|PASSWORD|PASSWD|APIKEY|API_KEY|CREDENTIAL)'
    if ($hit) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit 'echo 含機密的環境變數（輸出恐外流）') }
    }

    # A2b（2026-07-11；2026-07-25 擴充 Windows 殼）：殼包裹破壞性指令 → ASK（保守：不遞迴
    # 解析內層引號，僅偵測「殼包裹旗標」與破壞性動詞共現。巢狀/base64/變數間接為已知殘留）。
    #
    # 2026-07-25 紅隊實測補洞：原規則的殼清單只有 posix（bash/sh/zsh/dash），**Windows 上最
    # 自然的兩個殼完全漏掉**，導致災難級指令直接穿透（實測 `cmd /c rm -rf /`、
    # `powershell -c "Remove-Item -Recurse -Force <家目錄>"` 皆為 pass 完全放行）。破壞性動詞
    # 清單同樣只有 posix 形式，補上 Windows 刪除家族與 Remove-Item。
    # 殘餘（明文保留，待裁決）：本規則刻意不遞迴展開內層，故 wrapper 仍會把 deny 級降為 ask
    # （`cmd /c rm -rf /` → ask 而非 deny）。要消除降級需遞迴展開後重判，屬設計語義變更。
    $a2bShell = '\b(ba|z|da)?sh\s+-[a-z]*c\b' +
                '|\bcmd(\.exe)?\s+(/[a-z0-9:]+\s+)*/[ck]\b' +
                '|\b(powershell|pwsh)(\.exe)?\s+(-\w+(\s+(?!-\w)\S+)?\s+)*-(c|command)\b'
    # 2026-10-07：旗標值加 (?!-\w)——原本 `-x` 既能當旗標也能當上一個旗標的值，pwsh 後接 N 個旗標
    # 而沒有 -c 時回溯是指數級（32 個旗標、104 字元就要 14 秒，約 40 個推估超過 hook 600 秒逾時）。
    # 形如 -x 的 token 只剩「旗標」一種解讀，改回線性；--x 與單獨 - 仍可當值（審查 A2-4：保留舊語意）。
    # Expand-ShellWrapper 同一處一併修。
    $a2bDestructive = '\brm\s+-[a-zA-Z]*[rf]|\brm\s+--(recursive|force)\b' +
                      '|\bmkfs(\.|\s)|\bdd\s+[^;&|]*of=/dev/|\bDROP\s+(TABLE|DATABASE|SCHEMA)\b|:\(\)\s*\{\s*:' +
                      '|\bremove-item\b[^;&|]*\s-(recurse|force)' +
                      '|\b(rmdir|rd|del|erase)\b[^;&|]*\s/s\b'
    $hit = Test-GuardRx $cmd $a2bShell
    if ($hit) { $hit = Join-GuardHit $hit (Test-GuardRx $cmd $a2bDestructive) }
    if ($hit) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '殼包裹（bash/sh/cmd/powershell -c）疑似破壞性指令（保守攔截，請確認內層安全）') }
    }

    # A3（2026-07-11）：讀機密 × 送網路 組合 → ASK（精確 curl 上傳已在 DENY 段；此處補
    # scp/rsync/python/node/--post-file/http.server 等非 curl 管道。排除 curl/wget 下載目標
    # `-o/-O/--output/>` 免誤殺「下載存成 .pem/.key」）。heuristic 故用 ASK 不用 DENY。
    # 2026-12-03：補三個 MCP 設定檔（同上方「讀取或搜尋 MCP 設定檔」規則的理由）。
    $a3secret   = '\.env\b|\.pem\b|(?<!\.pub)\.key\b|id_rsa|id_ed25519|credentials|\.pfx\b|secrets?\.(json|ya?ml)|claude_desktop_config|(?<![\w-])\.(?:claude|mcp)\.json(?![a-z0-9])'   # [mut:a3-mcpcfg]
    $a3send     = '\b(scp|rsync|nc|ncat|telnet)\b|--post-file|\bhttp\.server\b|-m\s+http\.server|\b(python[0-9.]*|node|php|ruby)\b[^;&|]*(requests|urllib|urlopen|http\b|fetch|socket|net/http)'
    $a3download = '\b(curl|wget)\b[^;&|]*(-o\b|-O\b|--output\b|>)'
    $hit = Test-GuardRx $cmd $a3secret
    if ($hit) { $hit = Join-GuardHit $hit (Test-GuardRx $cmd $a3send) }
    if ($hit -and -not (Test-GuardRxExcluded $cmd $a3download)) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '疑似把機密檔（.env/私鑰/憑證）送出網路（scp/rsync/python/wget --post-file 等）') }
    }

    # git restore：只有「純 --staged（不含 --worktree）」是安全的取消暫存
    $hit = Test-GuardRx $cmd 'git\s+restore\b'
    if ($hit) {
        $isStagedOnly = (Test-GuardRxExcluded $cmd '--staged') -and -not (Test-GuardRx $cmd '--worktree')
        if (-not $isStagedOnly) { return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit 'git restore（會丟棄工作區未提交的修改）') } }
    }

    $askPatterns = @(
        @{ rx = 'git\s+reset\s+[^;&|]*--hard';        why = 'git reset --hard（丟棄未提交的修改）' },
        @{ rx = 'git\s+checkout\s+(--\s|\.(\s|$))';   why = 'git checkout -- / .（丟棄工作區未提交的修改）' },
        @{ rx = 'git\s+clean\b[^;&|]*-[a-z]*[fdxX]';  why = 'git clean（刪除未追蹤檔案）' },
        # 2026-10-07：改成片段起點＋原子群組取第一次出現（原寫法立方級，語意不變）。注意 -imatch 不分
        # 大小寫，小寫 `git branch -d` 也會命中 \s-D\b 而被問（既有行為，偏保守，未改）。
        @{ rx = '(?:^|[;&|])(?>[^;&|]*?git\s+branch\b)(?:[^;&|]*\s-D\b|(?>[^;&|]*?--delete)[^;&|]*--force|(?>[^;&|]*?--force)[^;&|]*--delete)'; why = 'git branch -D（強制刪除分支）' },
        @{ rx = 'git\s+push\b';                       why = 'git push（推送到遠端屬對外發送，一次授權不等於永久授權）' },
        @{ rx = 'git\s+commit\b[^;&|]*--amend';       why = 'git commit --amend（若該 commit 已推送過，改寫歷史很危險）' },
        @{ rx = '--no-verify\b|--no-gpg-sign\b';      why = '跳過 hook／簽章等安全機制' },
        @{ rx = 'git\s+stash\s+(drop|clear)\b';       why = 'git stash drop/clear（丟棄暫存的修改）' },
        @{ rx = 'git\s+update-ref\s+-d|git\s+reflog\s+expire'; why = '刪除 git 參照／reflog（斷後路）' },
        @{ rx = '\bfind\b[^;&|]*\s-delete\b';         why = 'find -delete（批次刪除檔案）' },
        @{ rx = '\bxargs\b[^;&|]*\brm\b';             why = 'xargs rm（刪除目標來自管線，靜態不可見）' },
        @{ rx = '\bchmod\b[^;&|]*\s0?000\b';          why = 'chmod 000（移除所有權限，等同鎖死）' },
        @{ rx = '\b(mv|cp)\s+[^;&|>]*\s/dev/null\b';  why = '搬移/覆蓋經 /dev/null（毀檔）' },
        @{ rx = '\btruncate\b[^;&|]*-s\s*0\b';        why = 'truncate -s 0（清空檔案內容）' },
        # A4（2026-07-11）：保守毀檔式（語義明確就是清空，日常幾乎不用；不碰一般 > 免誤殺重導）
        @{ rx = '\bcp\s+/dev/null\s+\S';              why = 'cp /dev/null 覆蓋檔案（清空內容）' },
        @{ rx = '(^|[\s;&|]):\s*>\s*[^\s>]';          why = ':> 清空檔案內容' },
        # A5（2026-07-11）：供應鏈——執行遠端來源
        @{ rx = '\bnpx\s+[^;&|]*(https?://|github:)'; why = 'npx 執行遠端套件（供應鏈風險）' },
        @{ rx = '\bpip[0-9.]*\s+install\s+[^;&|]*(git\+|https?://)'; why = 'pip 從 URL/git 安裝（供應鏈風險）' },
        @{ rx = 'core\.hookspath';                    why = '設定 git core.hooksPath（可能劫持 git hooks）' },
        # 2026-07-26（Antigravity adapter 對等化）：原兩條的殼清單漏了 Windows 上最自然的
        # `| powershell` / `| pwsh`，iex 那條又只認 iwr/downloadstring 家族——實測
        # `curl … | powershell`、`curl … | pwsh`、`curl … | iex`、`iwr … | Invoke-Expression`
        # 四種全部 pass（零攔截）。antigravity-guard 自含清單原本擋得住，改薄 shim 前先補進 core。
        # 維持 ask 不升 deny：與同組供應鏈規則（`curl | sh`）同級處置，避免同類風險兩種處置。
        @{ rx = '(curl|wget|iwr|invoke-webrequest)\b[^;&|]*\|\s*((ba|z|da)?sh|pwsh|powershell)(\.exe)?\b'; why = '下載內容直接餵給 shell 執行（供應鏈風險）' },
        @{ rx = '(curl|wget|iwr|invoke-webrequest|downloadstring)\b[^;&|]*\|\s*(iex|invoke-expression)\b'; why = '下載內容直接 Invoke-Expression（供應鏈風險）' },
        # A2b 延伸（2026-07-11）：解碼器/產生器管道餵 shell（混淆執行）→ ASK
        @{ rx = '(base64\s+-d|base64\s+--decode|xxd\s+-r|printf\b)[^;&|]*\|\s*(ba|z|da)?sh\b'; why = 'base64/printf 等解碼產生後直接餵 shell 執行（混淆式供應鏈風險）' },
        # 2026-07-25：PowerShell -EncodedCommand（base64 payload）——內容靜態不可判定，展開層也看不進去。
        # 2026-10-10 起移到 denyPatterns（終止類同級，見該段註解）；此處不再重複。
        # 2026-07-31（settings.local 破口同批）：--settings 指定外部設定檔＝第四種設定載體，
        # 可載入未受 guard-write 保護、未進版控的 permissions/hooks/env。與 protectRx 三載體同壘。
        @{ rx = '\bclaude(\.exe|\.cmd)?\b[^;&|]*\s--settings\b'; why = 'claude --settings 指定外部設定檔（繞過版控 settings 的第四種載體，先確認來源）' },
        # 2026-09-20（09-19 taskkill //IM 事故後的最小備援；完整評估見 research-decisions/2026-09-20-taskkill-incident-prevention.md）：
        # 程序終止動詞**出現在指令任何位置**就攔。主防線是 settings 的 permissions.deny，但實測有兩個洞：Bash 規則分大小寫、
        # 帶迴圈變數的 for 本體不被分析。本規則對整串比對，迴圈／變數／殼包裹／全路徑／大小寫都看得到。
        # 09-20 版用 ask（怕鎖死提到這些字的治理工作，紅隊實測 14 條）；**2026-10-10 起兩條終止規則移到 denyPatterns**
        # （ask 在背景子 agent 內不是硬關卡的一手證據見 spec v0.3 §1；「提到」改道而非豁免）。此處不再重複。
        # 2026-10-03（setx-fix）前綴字元類補 `{` 與 `:`、2026-10-07 wmic 改原子群組、2026-10-08 補 win32_process 的註記隨規則一併搬到 deny 段。
        # 2026-10-03（setx-guard 補丁；規格權威見 .governance/specs/2026-10-03-persistent-env-guard.md）：
        # 持久環境變數／登錄檔 Environment 鍵寫入——與程序終止同級（AGENTS.md「機器狀態」規則，
        # 2026-09-19 事故後）：不得改永久環境變數、登錄檔。裁量權在使用者，故用 ask 不用 deny。
        #
        # 2026-10-03 setx-fix（第三輪，opus xhigh 與第二位 opus high 雙審查後的修補腿）：
        # 【效能】原版多條規則用 [\s\S]*? 跨段 lazy 掃描判定「A...之後某處出現 B」，在無匹配時
        # 逼引擎窮舉所有切點，32–160 KB 輸入會讓單條規則吃到 14–327 秒（實測），settings 沒設
        # hook timeout＝預設 600 秒，超長輸入可讓整支 guard-bash 連 deny 級規則一起 fail-open。
        # 本輪改法：①本區塊最前面加一道輸入長度保險（64 KB 門檔，排在 DENY 樣式與前面的
        # ask 檢查之後——只保護其後的規則不會被餵到那麼長還能跑完，不是整支 guard-core 的
        # 全部規則）；②SetEnvironmentVariable 改用「不跨括號／逗號的字元類＋一層巢狀括號」取代
        # [\s\S]*?，各參數段的切點是決定性的（遇到 , ( ) 就停），不會觸發回溯重試；③登錄檔
        # cmdlet／OpenSubKey 系列改成 ^(?=...)(?=...) 兩個獨立 lookahead 的「同時出現」判定
        # （已有 python winreg 規則先例），^ 錨點只讓引擎從位置 0 試一次，不會對每個起始位置
        # 重試整段掃描，故為 O(n)。reg add/delete/copy（外部行程）**不**放寬成同時出現——放寬會
        # 讓 `reg add 其他路徑; reg query HKCU\Environment` 這類無害指令被誤殺（N05/rn11 已證實）。
        # 改法是在原本的「同一段內」掃描中加一個否定前瞻：逐字元消耗時，若前方又出現另一個
        # `reg <subcommand>`（代表另一條獨立 reg 指令開始了）就停止消耗——這樣 caret 續行／
        # 換行轉 ; 的單一 reg add 仍可跨越人工插入的 ; 找到路徑（reg-guard-reg-caret-continuation
        # 迴歸案例），但兩條不同的 reg 指令之間不會互相洩漏。
        # 【SetEnvironmentVariable 閘門】改為「非 Process 即 ask」：錨點是識別字
        # setenvironmentvariable 本身（可選前置反斜線＋引號、可選 .Invoke），不再要求
        # [Environment]:: 前綴——型別參考用變數接、用括號包、用轉型字串呼叫都一樣命中，因為
        # 命中與否只看呼叫語法本身，不看前綴。找到呼叫後，第一、二個參數段（各可為一層巢狀
        # 括號、或完整引號字串——引號內的逗號/括號視為不透明整塊消耗，不會被誤判成參數分隔，
        # 這是 setenv-guard-comma-in-value-machine／-neg-two-args-comma 兩個既有迴歸案例的
        # 關鍵）確認是三參數呼叫，第三段用否定前瞻比對白名單——只有字面 Process／0／
        # [EnvironmentVariableTarget]::Process（允許前後空白／一層括號包覆、System. 前綴、
        # 大小寫不拘）算安全，其餘（變數、列舉轉整數、十六進位、引號內襯字、行內註解、反引號
        # 續行殘留、反引號跳脫雙引號殘留）一律不在白名單內→ask，不需要窮舉每種繞法的寫法，
        # 繞法只要不是那三種字面就自動落在「否則」。所有分隔符都用 [\s;]*（不是 \s*）：A1 把
        # 原本的換行轉成 「 ; 」，若只認 \s* 會在跨行呼叫時被插入的 ; 卡斷（已修復的迴歸：
        # setenv-guard-multiline-user／-neg-multiline-process、reg-guard-opensubkey-multiline）。
        # 【登錄檔 cmdlet】Set/New/Remove/Clear/Rename/Copy/Move-ItemProperty 與別名
        # sp/ni/rp/clp/rnp/cpp/mp、Set-Item／Remove-Item 與別名 si/ri/rm/del/erase 任一出現
        # ＋HKCU 系（HKCU:\、HKCU:/、Registry::HKEY_CURRENT_USER\、Registry::HKCU\ 皆算同一
        # 分隔字元類）／HKU\<SID>\Environment／HKEY_USERS\<SID>\Environment／HKLM Session
        # Manager\Environment 任一出現，指令任何位置皆可、不要求相鄰——涵蓋管線先取路徑再
        # Set-ItemProperty、路徑存變數、New-PSDrive 把 Environment 設成磁碟機根再用別名路徑寫
        # 入等「字面有出現、只是位置分散」的繞法。刻意不含裸 New-Item（只含 New-ItemProperty
        # 與別名 ni）：含了會讓「讀 Environment；New-Item 建全新檔案」這類無害指令被誤殺。
        # 【OpenSubKey／CreateSubKey】同樣改同時出現判定：'Environment' 當第二參數（含尾反
        # 斜線／正斜線變體）出現＋.SetValue(／.DeleteValue(／.DeleteSubKeyTree(／.DeleteSubKey(
        # 任一出現，不要求相鄰。另外 DeleteSubKeyTree／DeleteSubKey 也可能直接對 'Environment'
        # 呼叫（不經 OpenSubKey，例如 CurrentUser.DeleteSubKeyTree('Environment')），獨立補一條
        # 不需同時出現判定的直接呼叫規則。
        # 【新增涵蓋】regini（內容在外部 .ini 檔，靜態不可判定，比照 reg import/regedit /s 一律
        # ask）；StdRegProv CIM 方法（StdRegProv／寫入類方法名／environment 三者同時出現）；
        # reg add/delete/copy 與 Set-ItemProperty 系都補上 HKU\<SID>\Environment 變體。
        # 【已知限制（字串層結構性，與 webfetch spec F3 同性質，不留假紅燈）】
        #   - setx／cmdlet 名稱被 bash `\`（V02）或反引號（V01/rv02/rv14）拆成不連續子字串
        #     （se\etx、se`tx、Env`ironment）——這層會把字元拆開再由殼/引擎還原，字串比對
        #     看不到還原後的樣子；要修須加一道全域「剝反引號／反斜線」正規化，超出本次只動
        #     規則區塊的範圍，留作已知限制。
        #   - bash 空字串相接拆字（se''tx，V03）——同上，需要全域正規化才能收。
        #   - cmd 零長度子字串前綴（%ComSpec:~0,0%setx，V07）——cmd 變數展開在執行期才發生。
        #   - Get-Command 搭配萬用字元解析指令名（se?x／se?x.exe，V34／V34b）——哪個檔案會被
        #     萬用字元比對到是執行期才知道的，字串層看不到候選集合。
        #   - 路徑含 `..` 相對片段（HKCU:\Software\..\Environment，V22）或萬用字元
        #     （HKCU:\Environmen?，V23）——會命中 hkcu 開頭但中間不是純分隔字元，不在本輪
        #     HKCU 分隔字元類的射程；加萬用字元/相對路徑正規化風險大於效益，留作已知限制。
        #   - 執行期字串拼接組出函式名、型別、或登錄檔路徑的「子字串」本身不相鄰（例如先把
        #     hive 字串切兩半各自用 + 接起來才傳進 SetValue／iex 再拼出 setx）——字面上找不到
        #     完整關鍵字，結構性不可偵測；型別或成員改走 Reflection（GetMethod+Invoke）間接呼叫
        #     也屬此類（若仍直接寫出方法名字面如 .'SetEnvironmentVariable'(...) 或
        #     ([Environment])::SetEnvironmentVariable(...) 則本輪規則仍會命中，不算此限制）。
        @{ rx = '^[\s\S]{65536,}'; why = '指令字串超過 64 KB，靜態分析在此長度不可靠（2026-10-03 審查實測：舊版規則在 32–160 KB 輸入會耗時 14–327 秒，足以讓整支 guard-bash fail-open）：請拆成較短指令，或確認是否真的需要如此長的單一指令' },
        @{ rx = '(^|[\s;&|(){`"''/\\=:])setx(\.exe)?(?![\w.-])'; why = '持久環境變數／登錄檔 Environment 寫入（2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '\bsetenvironmentvariable[\s;]*\\?[''"]?[\s;]*(\.[\s;]*invoke)?[\s;]*\((?:\\?[''"][^''"]*\\?[''"]|\([^()]*\)|[^,()''"])*,(?:\\?[''"][^''"]*\\?[''"]|\([^()]*\)|[^,()''"])*,(?![\s;]*\(?[\s;]*\\?(?:0|process|[''"]process\\?[''"]|\[(?:system\.)?environmentvariabletarget\][\s;]*::[\s;]*process)\\?[\s;]*\)?[\s;]*\))'; why = '持久環境變數／登錄檔 Environment 寫入：SetEnvironmentVariable 三參數呼叫且第三參數非字面 Process／0／[EnvironmentVariableTarget]::Process（2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '^(?=[\s\S]*(?<![\w-])(set-itemproperty|new-itemproperty|remove-itemproperty|clear-itemproperty|rename-itemproperty|copy-itemproperty|move-itemproperty|sp|ni|rp|clp|rnp|cpp|mp|set-item|remove-item|si|ri|rm|del|erase)(?![\w-]))(?=[\s\S]*((hkcu|hkey_current_user)[:\\/]*environment\b|(hku|hkey_users)[:\\/]*[^\\/;&|()]{0,64}[\\/]environment\b|(hklm|hkey_local_machine)[:\\/]*system[\\/]+(currentcontrolset|controlset\d+)[\\/]+control[\\/]+session manager[\\/]+environment\b|session manager[\\/]+environment\b))'; why = '持久環境變數／登錄檔 Environment 寫入（登錄檔 cmdlet 與 Environment 鍵同時出現；2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '\breg(\.exe)?\s+(add|delete|copy)\b(?:(?!\breg(\.exe)?\s+\w)[^&|])*((hkcu|hkey_current_user)[\\/]+environment\b|(hku|hkey_users)[\\/]+[^\\/;&|()]{0,64}[\\/]+environment\b|session manager[\\/]+environment\b)'; why = '持久環境變數／登錄檔 Environment 寫入（2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '\breg(\.exe)?\s+(import|restore|load)\b|\bregedit(\.exe)?\b[^;&|]*(\s[/-]s\b|\.reg\b)|\bregini(\.exe)?\b'; why = '登錄檔匯入／regini（內容靜態不可判定、可寫入 Environment；2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '\[(microsoft\.win32\.)?registry\]::setvalue\s*\([^()]*environment'; why = '持久環境變數／登錄檔 Environment 寫入（2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '^(?=[\s\S]*(opensubkey|createsubkey)[\s;]*\([\s;]*[''"]environment[\\/]*[''"])(?=[\s\S]*\.[\s;]*(setvalue|deletevalue|deletesubkeytree|deletesubkey)[\s;]*\()'; why = '持久環境變數／登錄檔 Environment 寫入（OpenSubKey／CreateSubKey 與 SetValue／DeleteValue／DeleteSubKeyTree 同時出現；2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '\.[\s;]*(deletesubkeytree|deletesubkey)[\s;]*\([\s;]*[''"]environment[\\/]*[''"]'; why = '持久環境變數／登錄檔 Environment 寫入（直接呼叫 DeleteSubKeyTree／DeleteSubKey 的 Environment 鍵引數；2026-09-19 機器狀態規則）：只准使用者親手改' },
        # 2026-10-07：各支改成「片段起點（或整串起點）＋原子群組取第一次出現」（wmic environment 那支
        # 原寫法立方級、win32_environment 兩支平方級），語意不變、線性。
        @{ rx = '(?:^|[;&|])(?>[^;&|]*?\bwmic(?:\.exe)?\b)(?>[^;&|]*?\benvironment\b)[^;&|]*\b(?:create|set|delete)\b|(?:^|[;&|])(?>[^;&|]*?\b(?:new|set|remove)-ciminstance\b)[^;&|]*\bwin32_environment\b|(?:^|[;&|])(?>[^;&|]*?\bset-wmiinstance\b)[^;&|]*\bwin32_environment\b|^(?>[\s\S]*?\bwin32_environment\b)[\s\S]*\b(?:(?:set|remove)-ciminstance|remove-wmiobject|set-wmiinstance)\b|^(?>[\s\S]*?\bwin32_environment\b)[\s\S]*\.(?:put|delete)\s*\(|(?:^|[;&|])(?>[^;&|]*?\[wmiclass\])[^;&|]*\bwin32_environment\b'; why = '持久環境變數寫入（WMI／CIM Win32_Environment；2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '^(?=[\s\S]*\bstdregprov\b)(?=[\s\S]*\b(setstringvalue|setdwordvalue|setexpandedstringvalue|setmultistringvalue|setbinaryvalue|deletevalue|deletekey|createkey)\b)(?=[\s\S]*\benvironment\b)'; why = '持久環境變數／登錄檔 Environment 寫入（CIM StdRegProv 寫入類方法；2026-09-19 機器狀態規則）：只准使用者親手改' },
        @{ rx = '^(?=[\s\S]*winreg\b)(?=[\s\S]*environment)(?=[\s\S]*\b(setvalue(ex)?|deletevalue)\s*\()'; why = '持久環境變數／登錄檔 Environment 寫入（python winreg；2026-09-19 機器狀態規則）：只准使用者親手改' }
    )
    foreach ($p in $askPatterns) {
        $hit = Test-GuardRx $cmd $p.rx      # 逾時＝判斷不了＝當作命中（2c-B）
        if ($hit) { return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit $p.why) } }
    }

    # ──────────────────────────────────────────────────────
    # 2026-11-08（乙組 #8，使用者選 A＋ask）：環境變數前綴／賦值直接帶金鑰 → ask（不 deny）。
    # 問題：agent 打出「NAME=金鑰 指令」「export NAME=金鑰」「env NAME=金鑰 …」「$env:NAME='金鑰'」「set NAME=金鑰」時，
    # 金鑰在**送出那一刻**就已經進了對話逐字稿；確認框擋得住執行，收不回已經出現的字串。所以提示的重點是
    # 「視為外洩、考慮輪替、之後在自己的終端機設定」，而且提示文字本身**不回顯金鑰**（why 只寫規則說明）。
    # 為什麼放在 core 的 ask 區而不是 guard-secrets：guard-secrets 只在 git add／commit 才介入，而且只會 deny，形狀不合。
    # 放在 askPatterns 迴圈之後，所以超過 64 KB 的指令已經被該陣列第一條擋下，這裡不會被餵到病態長度。
    # 金鑰樣式與 .governance/hooks-git/pre-commit、guard-secrets.ps1 同一份前綴與長度門檻
    # （sk-ant-／sk-／gh?_／github_pat_／xox?-／AKIA／AIza／JWT／私鑰區塊）；另加 gsk_（Groq，gsk_ 後 52 個英數字元；
    # 這條不在 pre-commit／guard-secrets，是使用者核准的建議明文點名「sk-、AIza、gsk_ 等」，本工作區 llm-panel、threads-bot 都用 Groq）；sk- 另抄 pre-commit 的兩道過濾：
    # 值要含數字、全小寫且連字號多的英文網址 slug 不算。金鑰部分用 (?-i:) 區分大小寫
    # （全域比對不分大小寫，不加會讓 akia 開頭的普通字串被當成金鑰）。
    # 範圍（明文）：只抓「賦值位置」——名稱=金鑰（行首、空白、; | ( && 之後，名稱前可帶一個引號或跳脫引號）、
    # $env:名稱=金鑰、${env:名稱}=金鑰、SetEnvironmentVariable(…金鑰…)。bash -c／powershell -c／cmd /c 的內層因為整串比對一併涵蓋。
    # 殘餘：金鑰放在標頭／URL／--參數值（不是環境變數賦值）抓不到；沒有固定前綴的金鑰（Mistral、Z.ai 等）抓不到；
    # 執行期才組出來的字串抓不到。這與 guard-secrets 的樣式限制同一邊界。
    $envKeyCs = Get-GuardKeyCs      # 2026-11-09（F2）：樣式搬到 Get-GuardKeyCs，理由遮罩（Protect-GuardSecrets）共用同一份
    $envKeyQ  = '\\?["'']?'
    $envKeyAssignRx = '(?:^|[\s;|(]|&&)' + $envKeyQ + '[A-Za-z_][A-Za-z0-9_]*\+?=' + $envKeyQ + $envKeyCs +
                      '|\$\{?env:[^\s=;&|}]+\}?\s*=\s*' + $envKeyQ + $envKeyCs +
                      '|\bsetenvironmentvariable\s*\([^;&|)]{0,400}?' + $envKeyQ + $envKeyCs
    $hit = Test-GuardRx $cmd $envKeyAssignRx      # 逾時＝判斷不了＝當作命中（2c-B）
    if ($hit) {
        return @{ decision = 'ask'; why = (Get-GuardRxWhy $hit '指令把金鑰直接寫成環境變數前綴／賦值（NAME=金鑰、export、env、set、PowerShell 的 $env:）：金鑰在送出這一刻就已經留在對話逐字稿，請視為外洩並考慮輪替；之後請在自己的終端機設定環境變數，不要把金鑰貼進對話。（本提示刻意不回顯金鑰內容）') }
    }

    return @{ decision = 'pass'; why = '' }
}

# ──────────────────────────────────────────────────────────────
# 殼包裹展開（2026-07-25，紅隊實測後補）
#   `cmd /c <指令>`／`powershell -c "<指令>"`／`bash -c '<指令>'` 會讓內層指令不在段首，
#   使錨定段首動詞的分類器看不見它。A2b 原本只做「殼旗標 × 破壞性動詞共現 → ask」的
#   保守攔截，代價是 deny 級被降成 ask。此處剝除包裹前綴與外層引號、迴圈到穩定，
#   讓內層回到段首、走完整判定，再取「較嚴格者」為終判。
#
#   實測（127 案例 + 16 條日常指令）：只影響 7 條殼包裹攻擊案例（全為 ask→deny 加嚴），
#   日常合法指令 0 條被加嚴（`bash -c "rm -rf ./dist"` 等安全目標仍走內層 classifier 判 ask）。
#   已知殘留：base64 `-EncodedCommand`（改由上方 denyPatterns 一律 deny 兜底，2026-10-10；原為 askPatterns ask）、
#   變數間接（`$r=rm;$r -rf /`）——展開層看不進去，仍是殘留。
# ──────────────────────────────────────────────────────────────
function Expand-ShellWrapper {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Command)
    $c = $Command
    $prev = $null
    $depth = 0
    while ($c -ne $prev -and $depth -lt 10) {
        $depth++
        $prev = $c
        $c = $c.Trim()
        # 2026-10-07（2c-B）：三條改走帶逾時的取代；逾時＝內層看不到，回 $null 由 Get-GuardVerdict 保守回 ask。
        $c = Invoke-GuardRxReplace $c '^cmd(\.exe)?(\s+/[a-z0-9:]+)*\s+/[ck]\s+' ''
        if ($null -eq $c) { return $null }
        # 2026-10-07：旗標值加 (?!-\w)，理由同 A2b（原寫法指數級回溯）。
        $c = Invoke-GuardRxReplace $c '^(powershell|pwsh)(\.exe)?(\s+-\w+(\s+(?!-\w)\S+)?)*\s+-(c|command)\s+' ''
        if ($null -eq $c) { return $null }
        $c = Invoke-GuardRxReplace $c '^(bash|sh|zsh|dash)(\.exe)?(\s+-\w+)*\s+-c\s+' ''
        if ($null -eq $c) { return $null }
        if ($c -match '^"(.*)"$') { $c = $Matches[1] }
        elseif ($c -match "^'(.*)'$") { $c = $Matches[1] }
    }
    return $c
}

# ──────────────────────────────────────────────────────────────
# 並行分支漂移偵測（P0-2，2026-09-19）
#
# 【為什麼】2026-09-18 與 09-19 兩次實際發生：一個 Claude session 工作到一半，
# 另一個 session 把同一棵工作樹的 checkout 切到別的分支並留下未提交檔，
# 而**沒有任何機制通知前者**——它是在做終態查詢時才發現的。
# AGENTS.md 早有「序列交接」鐵則，缺的是**機制**不是規則；而違規者正是
# hooks 唯一完整的那一家（Claude Code），證明既有 hooks 射程不含此接縫。
# 依據：research-decisions/2026-09-18-cross-agent-handoff-fable-ruling-and-plan.md §A.6。
#
# 【為什麼是 ask 不是 deny】誤判成本不對稱：漏提醒＝可能互毀 git 狀態（可回復，
# 有 reflog）；誤擋＝打斷工作流並訓練人忽略守門（信任損耗不可回復）。
# 本層**永遠不回 deny**，由 test-branch-drift.ps1 §9 機械釘住。
#
# 【為什麼 fail-open】狀態檔缺失或損壞時放行並說明——這是**安全網不是閘門**
# （memory components-not-alternatives）。做成閘門會在狀態檔還沒建立的第一個
# session 就擋死所有 git 操作，那比沒有守門更糟。
#
# 這兩個都是**純函式**：零 I/O、所有輸入顯式傳入。真實的檔案讀取與 git 查詢
# 留在 shim，這樣判定層才測得動（memory fixture-tests-must-not-read-real-env）。
# ──────────────────────────────────────────────────────────────

function Test-IsTreeMutatingGit {
    <#
    .SYNOPSIS 這條指令會不會動到 git 工作樹？
    .DESCRIPTION
      認定方式：指令裡出現 git 可執行檔 token，且**在它之後**出現會動樹的動詞。
      先把折行與多重空白正規化，讓「多行折行」「多重空白」兩種繞法失效。
      刻意不解析 git 的全域旗標（-C <path>、--git-dir=、-c k=v）——因為旗標的
      值可能是裸路徑（`git -C C:\ws\repo checkout`），逐一枚舉旗標文法必漏。
      改成「動詞出現在 git 之後」這個較寬的條件：本層只產生 ask，寬一點的代價
      是偶爾多問一次，窄一點的代價是漏掉真正的漂移。
    #>
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Command)

    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }

    # 正規化：反引號折行、CRLF、多重空白 → 單一空白
    $c = $Command -replace '`\s*\r?\n', ' '
    $c = $c -replace '\r?\n', ' '
    $c = $c -replace '\s+', ' '

    $gitToken = '(^|[\s&|;(])git(\.exe)?(\s|$)'
    $m = [regex]::Match($c, $gitToken, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) { return $false }

    $after = $c.Substring($m.Index + $m.Length)
    $verbs = 'checkout|switch|reset|merge|rebase|stash|pull|commit|clean'
    return [bool][regex]::IsMatch($after, "(^|\s)($verbs)(\s|$)", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Test-IsBranchSwitchGit {
    <#
    .SYNOPSIS 這條指令是不是「切分支」？（checkout / switch）
    .DESCRIPTION
      比 Test-IsTreeMutatingGit 窄：只認 checkout／switch，因為只有它們會改變
      `rev-parse --abbrev-ref HEAD`。給 PostToolUse 用——**你自己切的分支不該讓你
      在下一條 git 指令被問一次**（Fable delta §5 #1-i：舊版狀態檔只在 SessionStart 寫，
      自己 `git checkout -b` 之後必觸發一次假 ask；E2E-4 用 checkout -b 模擬「別人切走」，
      等於同時證明了這個假陽性）。
      正規化與 Test-IsTreeMutatingGit 一致（折行／多重空白／git 之後才算動詞）。
    #>
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Command)

    if ([string]::IsNullOrWhiteSpace($Command)) { return $false }
    $c = $Command -replace '`\s*\r?\n', ' '
    $c = $c -replace '\r?\n', ' '
    $c = $c -replace '\s+', ' '

    $m = [regex]::Match($c, '(^|[\s&|;(])git(\.exe)?(\s|$)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if (-not $m.Success) { return $false }
    $after = $c.Substring($m.Index + $m.Length)
    return [bool][regex]::IsMatch($after, '(^|\s)(checkout|switch)(\s|$)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Test-BranchDrift {
    <#
    .SYNOPSIS 分支有沒有在上次記錄之後被換掉？
    .DESCRIPTION
      ⚠️ **本層不知道是誰切的**（2026-09-20 更正）。狀態檔以 cwd 為鍵、所有 session 共用，
      後開的 session 其 SessionStart 會覆寫基準。所以真實語意是
      「**自上次有人記錄或基準化以來**，分支變了沒」，不是「自我開場以來」。
      這個語意夠用（09-18／09-19 兩案都抓得到），但訊息不得多說——舊版寫
      「而你這個 session 沒有切過」是工具**無從得知**的斷言，且自己 `git checkout -b`
      之後必觸發一次假 ask。
    .PARAMETER Recorded       上次記錄／基準化時的分支（來自 session-state json）
    .PARAMETER Current        現在實際的分支（來自 git rev-parse --abbrev-ref HEAD）
    .PARAMETER Pending        上一次已就「切到哪個分支」提示過使用者的目標分支。
                              等於 Current ＝ 使用者看過提示後選擇繼續 → 這次放行並由 I/O 層基準化。
    .PARAMETER RecordedBy     寫下該筆記錄的 session id
    .PARAMETER SelfSession    我是誰
    .PARAMETER StateAvailable 狀態檔可讀且可解析嗎（false 一律 fail-open）
    .OUTPUTS @{ decision = 'pass'|'ask'; why = '...' }  —— 永遠不回 deny
    #>
    param(
        [AllowEmptyString()] [string]$Recorded = '',
        [AllowEmptyString()] [string]$Current = '',
        [AllowEmptyString()] [string]$Pending = '',
        [AllowEmptyString()] [string]$RecordedBy = '',
        [AllowEmptyString()] [string]$SelfSession = '',
        [bool]$StateAvailable = $false
    )

    if (-not $StateAvailable) {
        return @{
            decision = 'pass'
            why      = '無法判定分支漂移：狀態檔缺失或損壞 → fail-open 放行（安全網不是閘門）'
        }
    }
    if ([string]::IsNullOrWhiteSpace($Recorded) -or [string]::IsNullOrWhiteSpace($Current)) {
        return @{
            decision = 'pass'
            why      = '無法判定分支漂移：開場記錄或目前分支為空 → fail-open 放行'
        }
    }
    if ($Recorded -eq $Current) {
        return @{ decision = 'pass'; why = "分支與上次記錄一致（$Current）" }
    }

    # 顯示上限，避免 1000 字元的分支名把 ask 訊息灌爆
    $shown = if ($Current.Length -gt 60) { $Current.Substring(0, 60) + '…' } else { $Current }

    # 【已提示過且使用者選擇繼續】上一次就這個目標分支問過了，這次放行。
    # 舊版在「發問的當下」就基準化，使用者答「否」完全沒有後果（下一條指令照樣 pass）——
    # 答否等於沒答。改成 pending：只有在使用者看過提示、且**仍在同一個分支上**再下一條
    # 指令時才基準化。答否後切回原分支會再被問一次，那是正確的。
    if (-not [string]::IsNullOrWhiteSpace($Pending) -and $Pending -eq $Current) {
        return @{
            decision = 'pass'
            why      = "分支漂移（$Recorded → $shown）已於上一次提示，你選擇繼續 → 重新基準化，不重複發問"
        }
    }

    $by = if ([string]::IsNullOrWhiteSpace($RecordedBy)) { '' } else { "（上次記錄者 $RecordedBy）" }
    return @{
        decision = 'ask'
        why      = "分支已從 $Recorded 變成 $shown$by——自上次記錄或基準化以來有人切過分支。" +
                   '本層不知道是誰切的：可能是另一個 session 在同一棵工作樹上動作，也可能是你自己剛切。' +
                   '⚠️ 你在原分支上改過但未提交的檔會跟著切到新分支。' +
                   '若不是你切的，繼續前請先確認對方是否收工（AGENTS.md「多 agent 並行的鐵則：序列交接」）。'
    }
}

# ── 以上為純函式（可單測）；以下為有 I/O 的外層，shim 呼叫這一層 ──

function Get-CwdStateKey {
    <#
    .SYNOPSIS 把工作目錄轉成穩定的檔名鍵（同一棵樹共用一個狀態檔）
    .DESCRIPTION
      刻意不用 Get-FileHash：pwsh 7 spawn 出來的 powershell 5.1 子行程會繼承
      PSModulePath 而找不到該 cmdlet（memory 已記，watch-credentials.ps1 同坑）。
      直接用 .NET 的 SHA256 類別。
    #>
    param([Parameter(Mandatory)] [AllowEmptyString()] [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return 'unknown' }
    $norm = $Path.TrimEnd([char]92, [char]47).ToLowerInvariant()
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $h = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($norm))
        return (($h | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 16)
    }
    finally { $sha.Dispose() }
}

function Get-BranchDriftVerdict {
    <#
    .SYNOPSIS Test-BranchDrift 的 I/O 外層：讀狀態檔、查 git，再交給純函式判定
    .DESCRIPTION
      **全程 fail-open**：任何一步取不到就回 pass。這是安全網不是閘門。

      【提示一次 → 使用者繼續才基準化】（2026-09-20 改，Fable delta 裁決 §5 #2）
      偵測到漂移時**只記 pending_drift、不動 branch**；使用者看過提示、仍在同一個分支上
      再下一條指令時，才把 branch 更新成現況。舊版在發問的當下就基準化，使用者答「否」
      之後下一條指令照樣 pass——**答否等於沒答**。
      理由：本層的目的是「讓你知道」，不是「每次都擋」。若不重新基準化，
      同一次漂移會在後續每一條 git 指令重複發問，使用者三次之後就會學會無視它
      ——那比沒有守門更糟（信任損耗不可回復）。對方若再切一次，你會再被通知一次。
    #>
    param(
        [AllowEmptyString()] [string]$Command = '',
        [AllowEmptyString()] [string]$StateDir = ''
    )
    try {
        $cwd = (Get-Location).Path
        if ([string]::IsNullOrWhiteSpace($StateDir)) {
            $StateDir = Join-Path $HOME (Join-Path '.claude' 'session-state')
        }
        $f = Join-Path $StateDir ((Get-CwdStateKey -Path $cwd) + '.json')
        if (-not (Test-Path -LiteralPath $f)) {
            return (Test-BranchDrift -StateAvailable $false)
        }

        $j = $null
        try { $j = [IO.File]::ReadAllText($f) | ConvertFrom-Json }
        catch { return (Test-BranchDrift -StateAvailable $false) }
        if ($null -eq $j -or [string]::IsNullOrWhiteSpace("$($j.branch)")) {
            return (Test-BranchDrift -StateAvailable $false)
        }

        $cur = ''
        try { $cur = "$(& git -C $cwd rev-parse --abbrev-ref HEAD 2>$null | Select-Object -First 1)".Trim() }
        catch { $cur = '' }
        if ([string]::IsNullOrWhiteSpace($cur)) {
            return (Test-BranchDrift -StateAvailable $false)
        }

        $pendingPrev = "$($j.pending_drift)"
        $v = Test-BranchDrift -Recorded "$($j.branch)" -Current $cur -Pending $pendingPrev `
            -RecordedBy "$($j.session_id)" -SelfSession "$env:CLAUDE_CODE_SESSION_ID" -StateAvailable $true

        # 狀態檔的兩種更新（都不影響判定；寫失敗只是降噪失效）：
        #  (1) ask → 只記 pending_drift，**不動 branch**。基準線要留著，
        #      否則使用者答「否」之後下一條指令照樣 pass ＝ 答否沒有任何後果。
        #  (2) 已提示過且使用者仍在同分支下指令（＝看過、選擇繼續）→ 這時才真正基準化。
        $needWrite = $false
        $newBranch = "$($j.branch)"
        $newPending = $pendingPrev
        if ($v.decision -eq 'ask') {
            $needWrite = $true; $newPending = $cur
        }
        elseif ($pendingPrev -and $pendingPrev -eq $cur) {
            $needWrite = $true; $newBranch = $cur; $newPending = ''
        }

        if ($needWrite) {
            # 重新基準化（見上方說明）。寫失敗不影響判定——這一步純粹是降噪。
            #
            # ⚠️ 踩過的坑（2026-09-19，E2E 抓到）：原本寫成 `$j.branch = $cur` 再
            # `$j.rebaselined_at = ...`。ConvertFrom-Json 回的是 PSCustomObject，
            # 對**不存在的屬性**用 `.` 指派會拋錯，而下面這個 catch 把它連同
            # branch 的更新一起吞掉 → 重新基準化從未生效、同一次漂移每條指令都重問。
            # 純函式測試抓不到（它不碰 I/O），是端到端重演才現形。
            # 修法：不去改 PSCustomObject，直接用讀到的值重建一個 ordered hashtable。
            try {
                $out = [ordered]@{
                    cwd            = "$($j.cwd)"
                    branch         = $newBranch
                    head           = "$($j.head)"
                    session_id     = "$($j.session_id)"
                    started        = "$($j.started)"
                    pending_drift  = $newPending
                    rebaselined_at = (Get-Date).ToUniversalTime().ToString('o')
                }
                [IO.File]::WriteAllText($f, ($out | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
            }
            catch { }
        }
        return $v
    }
    catch {
        return @{ decision = 'pass'; why = "分支漂移偵測本身出錯 → fail-open 放行：$($_.Exception.Message)" }
    }
}

function Write-SessionBranchState {
    <#
    .SYNOPSIS 由 SessionStart hook 呼叫：把本 session 開場看到的分支記下來
    .OUTPUTS 成功回**分支名**（非空字串）、失敗回空字串。
      ⚠️ 2026-09-20 從 $true/$false 改成 branch/''：呼叫端要把它印出來
      （Fable delta §5 #3——原本 pass 路徑完全靜音，hook 若沒生效沒有任何訊號，
      保護會靜默消失）。`[bool]` 語意不變（非空字串為真、'' 為假），既有斷言照舊成立。
    .DESCRIPTION
      放在 $HOME 不放 repo——寫進 repo 會製造髒工作樹，而髒工作樹正是這套機制
      要偵測的東西之一。全程 fail-open，寫不成就算了（下次 git 指令會走
      StateAvailable=$false 的放行路徑）。
    #>
    param(
        [AllowEmptyString()] [string]$Cwd = '',
        [AllowEmptyString()] [string]$StateDir = ''
    )
    try {
        if ([string]::IsNullOrWhiteSpace($Cwd)) { $Cwd = (Get-Location).Path }
        if (-not (Test-Path -LiteralPath (Join-Path $Cwd '.git'))) { return '' }

        $br = ''
        try { $br = "$(& git -C $Cwd rev-parse --abbrev-ref HEAD 2>$null | Select-Object -First 1)".Trim() } catch { }
        if ([string]::IsNullOrWhiteSpace($br)) { return '' }
        $head = ''
        try { $head = "$(& git -C $Cwd rev-parse --short HEAD 2>$null | Select-Object -First 1)".Trim() } catch { }

        if ([string]::IsNullOrWhiteSpace($StateDir)) {
            $StateDir = Join-Path $HOME (Join-Path '.claude' 'session-state')
        }
        if (-not (Test-Path -LiteralPath $StateDir)) {
            $null = New-Item -ItemType Directory -Path $StateDir -Force
        }
        $payload = [ordered]@{
            cwd        = $Cwd
            branch     = $br
            head       = $head
            session_id = "$env:CLAUDE_CODE_SESSION_ID"
            started    = (Get-Date).ToUniversalTime().ToString('o')
        }
        $f = Join-Path $StateDir ((Get-CwdStateKey -Path $Cwd) + '.json')
        [IO.File]::WriteAllText($f, ($payload | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
        return $br
    }
    catch { return '' }
}

# ──────────────────────────────────────────────────────────────
# Get-GuardVerdict — 對外唯一入口（介面不變）。純判定，不 exit、不輸出 JSON。
#   = 單層判定 + 殼內層展開判定，取較嚴格者。
# ──────────────────────────────────────────────────────────────
function Get-GuardVerdict {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Command,
        [int]$Depth = 0
    )
    # 2026-11-09（F2）：判定本體在 Get-GuardVerdictUnmasked（遞迴只在裡面走、不重複遮罩）；
    # 這個對外入口只多一件事——why 裡的金鑰換成固定遮罩字樣（Protect-GuardSecrets）。decision 與 why 的類別開頭不動。
    $v = Get-GuardVerdictUnmasked -Command $Command -Depth $Depth
    if ($null -ne $v -and $v -is [hashtable] -and $v.ContainsKey('why')) { $v['why'] = Protect-GuardSecrets "$($v['why'])" }
    return $v
}

function Get-GuardVerdictUnmasked {
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Command,
        [int]$Depth = 0
    )
    $verdict = Get-GuardVerdictSingle -Command $Command
    if ($verdict.decision -eq 'deny') { return $verdict }   # 已最嚴格，短路

    # 空字串守衛：`cmd /c ""` 展開後為空——不遞迴（空指令無可判定），直接回單層結果。
    $inner = Expand-ShellWrapper -Command $Command
    if ($null -eq $inner) {
        # 殼包裹展開逾時（2026-10-07，2c-B）：內層無法靜態判定＝判斷不了，至少回 ask
        if ($verdict.decision -eq 'ask') { return $verdict }
        return @{ decision = 'ask'; why = '殼包裹展開逾時（指令過長或結構病態，內層無法靜態判定），請確認內容' }
    }
    if ([string]::IsNullOrWhiteSpace($inner)) { return $verdict }
    if ($inner -eq $Command.Trim()) { return $verdict }     # 沒有殼包裹
    if ($Depth -ge 3) { return $verdict }                   # 深度保險（Expand 已迴圈到穩定）

    $rank = @{ 'pass' = 0; 'ask' = 1; 'deny' = 2 }
    $innerVerdict = Get-GuardVerdictUnmasked -Command $inner -Depth ($Depth + 1)
    if ($rank[$innerVerdict.decision] -gt $rank[$verdict.decision]) {
        return @{ decision = $innerVerdict.decision; why = "殼包裹內層：$($innerVerdict.why)" }
    }
    return $verdict
}
