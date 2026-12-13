# ============================================================
# lib-ending-selfcontained.ps1  —  「結尾訊息自足」檢查（被 detect-language-drift.ps1 dot-source；本檔不是 hook、不接線）
#
# 2026-12-04（prompt 2 B1，pending 2026-11-20 L2 提案 A；計畫 .governance/specs/2026-12-04-prompt2-b1-b2-bgleftover-plan.md）
#
# 【要治什麼】工具呼叫之間寫給使用者的話不可靠：逐字稿一手統計（近 40 份主逐字稿）5,573 個 thinking 區塊中 992 個非空，
#   內容是過場句的改寫版，甚至把事實寫反；8cdce6c2 L925 把改正後的指令存成 102 字摘要（不含指令本體），結尾 L947 只寫
#   「跑完上面的預放行指令後…」，使用者看不到改正版又貼了舊指令。⇒ 要使用者動手的內容必須完整出現在結尾。
#
# 【兩條規則】
#   R1（主防線）結尾指涉：last_assistant_message 去掉程式碼區塊、行內程式碼、> 引用、「」『』“” 引號內文字後，
#      依句號／問號／驚嘆號／分號／換行切句；同一句（去掉空白與零寬字元後）有「動詞」＋「指涉前文」＋「指令類名詞」
#      且各詞間距 <= 12 字，並且是祈使句（句中有 你／您／請／麻煩／記得，或句子以動詞開頭且不含 完成／已／了），
#      而結尾原文沒有程式碼區塊、也沒有命令形狀的行內碼 → 命中。
#   R2（輔助）中途要你執行：本回合主鏈非空 thinking 含「(你|您|請)…(執行|貼上|跑|…)」或「已補上…指令」，
#      且結尾沒有程式碼區塊／命令形狀行內碼 → 命中。是否擋由 $script:EscR2Mode（block／log）決定，依回放門檻設定。
#
# 【誠實邊界——抓不到什麼】（不得從註解移除）
#   1. 只認中文詞彙；其他講法（「剛那串」「照前文」）漏抓。
#   2. 改寫版 thinking 不一定保留指令字樣（完全改寫掉的 R2 抓不到）。
#   3. 結尾任何位置有程式碼區塊就放行，即使那段是無關的測試輸出。
#   4. 祈使判斷是詞彙啟發式：「你剛才貼的指令少了參數」這類談使用者動作的句子會誤擋一次（stop_hook_active 第二輪放行）。
#   5. 擋下時結尾已經顯示給使用者；效果是補一則，不是事前攔截。
#   6. thinking 來自 Get-TurnTexts，繼承它「子代理回報／跨 session 訊息不切回合」的已知問題（pending 2026-11-25 復發條）。
#   7. 作者攻擊（2026-12-04，13 種變形）實測漏抓、接受為已知限制：簡體字；動詞放在行內碼裡；三詞間距 > 12 字；
#      詞跨換行（以換行切句）；HTML 註解夾在詞中間；純英文（短句語言檢查也不一定擋）。依／按／用 三個單字動詞原本漏抓，已補進詞表。
#
# 【編碼】程式碼行純 ASCII：中文詞表放 base64（UTF-8 JSON），中文標點寫成 regex 的 \uXXXX。理由：hook 檔沒有 BOM，
#   Windows PowerShell 5.1 在碼頁 950 下會把 UTF-8 中文字面值讀成亂碼（先例 lib-lang-reminder.ps1）。
#   詞表原文（base64 解碼後應逐字相同，test-ending-selfcontained.ps1 會核對）：
#   verbs  貼上 照著 按照 依照 套用 執行 輸入 複製 跑 貼 照 依 按 用
#   refs   前一則 上一則 上面 上方 前面 上述 以上 前述 剛才 剛剛 稍早 先前
#   nouns  那一行 程式碼 指令 命令 步驟 腳本 那段 那行
#   imper  麻煩 記得 你 您 請      done  完成 已 了
#   r2who  你 您 請   r2verbs  貼上 執行 輸入 按下 複製 跑 貼   r2added  已補上   r2nouns  指令 命令
#
# 本檔只定義函式與常數：不 exit、不寫 stdout、不讀 stdin。
# ============================================================

$script:EscWordsB64 = 'eyJ2ZXJicyI6WyLosrzkuIoiLCLnhafokZciLCLmjInnhaciLCLkvp3nhaciLCLlpZfnlKgiLCLln7fooYwiLCLovLjlhaUiLCLopIfoo70iLCLot5EiLCLosrwiLCLnhaciLCLkvp0iLCLmjIkiLCLnlKgiXSwicmVmcyI6WyLliY3kuIDliYciLCLkuIrkuIDliYciLCLkuIrpnaIiLCLkuIrmlrkiLCLliY3pnaIiLCLkuIrov7AiLCLku6XkuIoiLCLliY3ov7AiLCLliZvmiY0iLCLliZvliZsiLCLnqI3ml6kiLCLlhYjliY0iXSwibm91bnMiOlsi6YKj5LiA6KGMIiwi56iL5byP56K8Iiwi5oyH5LukIiwi5ZG95LukIiwi5q2l6amfIiwi6IWz5pysIiwi6YKj5q61Iiwi6YKj6KGMIl0sImltcGVyIjpbIum6u+eFqSIsIuiomOW+lyIsIuS9oCIsIuaCqCIsIuiriyJdLCJkb25lIjpbIuWujOaIkCIsIuW3siIsIuS6hiJdLCJyMndobyI6WyLkvaAiLCLmgqgiLCLoq4siXSwicjJ2ZXJicyI6WyLosrzkuIoiLCLln7fooYwiLCLovLjlhaUiLCLmjInkuIsiLCLopIfoo70iLCLot5EiLCLosrwiXSwicjJhZGRlZCI6WyLlt7Loo5zkuIoiXSwicjJub3VucyI6WyLmjIfku6QiLCLlkb3ku6QiXX0='
# R2 block or log: decided by the replay gate (plan v0.2 section 2). Tests pin the expectation for each mode.
# 2026-12-04 replay (40 transcripts, 934 turns): R2 hit 4, at least 3 false positives -> log (R1 already covers the L925 case).
$script:EscR2Mode = 'log'
$script:EscMaxChars = 200000
$script:EscGap = 12
$script:EscCache = $null
# Non-ASCII punctuation built from code points (keeps this file pure ASCII; see header).
function EscCh([int[]]$cps) { return (-join ($cps | ForEach-Object { [char]$_ })) }
$script:EscStops = EscCh @(0x3002, 0xFF01, 0xFF1F)
$script:EscSplitRx = '[' + (EscCh @(0x3002, 0xFF01, 0xFF1F, 0xFF1B)) + '!?\r\n]+'
$script:EscSpaceRx = '[\s' + (EscCh @(0x3000, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF)) + ']+'
$script:EscZwRx = '[' + (EscCh @(0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF)) + ']+'
$script:EscBulletRx = '^[-*+#0-9.)' + (EscCh @(0xFF09, 0x3001)) + ']+'
$script:EscQuotePairs = @(@((EscCh @(0x300C)), (EscCh @(0x300D))), @((EscCh @(0x300E)), (EscCh @(0x300F))), @((EscCh @(0x201C)), (EscCh @(0x201D))))

function EscInit {
    if ($null -ne $script:EscCache) { return $script:EscCache }
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($script:EscWordsB64))
    $w = $json | ConvertFrom-Json
    $alt = { param($a) (@($a) | ForEach-Object { [regex]::Escape("$_") }) -join '|' }
    $c = @{
        Words = $w
        Verbs = @($w.verbs | ForEach-Object { "$_" })
        Verb  = New-Object regex ('(?:' + (& $alt $w.verbs) + ')')
        Ref   = New-Object regex ('(?:' + (& $alt $w.refs) + ')')
        Noun  = New-Object regex ('(?:' + (& $alt $w.nouns) + ')')
        Imper = New-Object regex ('(?:' + (& $alt $w.imper) + ')')
        Done  = New-Object regex ('(?:' + (& $alt $w.done) + ')')
        An    = (EscCh @(0x6309))
        AnSkip = New-Object regex ('\G(?:[A-Za-z]|' + (EscCh @(0x4E0B)) + '|' + (EscCh @(0x9375)) + '|' + (EscCh @(0x9215)) + ')')
        R2Noise = New-Object regex ('(?:' + (EscCh @(0x526A, 0x8CBC, 0x7C3F)) + '|' + (EscCh @(0x8CBC, 0x6587)) + ')')
        R2    = New-Object regex ('(?:' + (& $alt $w.r2who) + ')[^' + $script:EscStops + '\n]{0,20}(?:' + (& $alt $w.r2verbs) + ')|(?:' + (& $alt $w.r2added) + ')[^' + $script:EscStops + '\n]{0,8}(?:' + (& $alt $w.r2nouns) + ')')
    }
    $script:EscCache = $c
    return $c
}

# Does the raw ending carry a command body (fenced block, or command-shaped inline code)?
function EscHasCommandBody([string]$raw) {
    if ([string]::IsNullOrEmpty($raw)) { return $false }
    if ($raw.Length -gt $script:EscMaxChars) { $raw = $raw.Substring(0, $script:EscMaxChars) }
    if ($raw -match '(?m)^[ \t]*(```|~~~)') { return $true }
    foreach ($m in [regex]::Matches($raw, '`([^`\r\n]+)`')) {
        $x = $m.Groups[1].Value
        if ($x -match '^\s*(pwsh|powershell|node|git|npm|npx|pnpm|python3?|py|cd|curl|wrangler|claude)(\s|$)') { return $true }
        if ($x -match '^\s*\.{1,2}[\\/]') { return $true }
        if ($x -match '(?i)\.(ps1|mjs|cjs|js|py|cmd|bat|sh)\s+\S') { return $true }
    }
    return $false
}

# Remove parts that are not the speaker's own instruction: code, inline code, quotes, quoted text.
function EscStrip([string]$s) {
    $t = $s
    $t = [regex]::Replace($t, '(?s)```.*?(```|$)', ' ')
    $t = [regex]::Replace($t, '(?s)~~~.*?(~~~|$)', ' ')
    $t = [regex]::Replace($t, '`[^`]*`', ' ')
    $t = [regex]::Replace($t, '(?m)^[ \t]*>.*$', ' ')
    foreach ($q in $script:EscQuotePairs) { $t = [regex]::Replace($t, ([regex]::Escape($q[0]) + '[^' + $q[1] + ']*' + [regex]::Escape($q[1])), ' ') }
    # (quote pairs: corner brackets, white corner brackets, curly double quotes; built from code points above)
    # (no literal backslash-u escapes in this file: tool layers decode them into raw characters)
    return $t
}

function EscSnippet([string]$s) {
    $x = ($s -replace '\s+', ' ').Trim()
    if ($x.Length -gt 70) { $x = $x.Substring(0, 70) + '...' }
    return $x
}

# One normalized sentence: verb + ref + noun within the gap, in the orders seen in real endings.
function EscSentenceHit($c, [string]$s) {
    $refs = $c.Ref.Matches($s)
    if ($refs.Count -eq 0) { return $false }
    $nouns = @($c.Noun.Matches($s))
    $verbs = @($c.Verb.Matches($s))
    if ($nouns.Count -eq 0 -or $verbs.Count -eq 0) { return $false }
    $g = $script:EscGap
    foreach ($r in $refs) {
        $rEnd = $r.Index + $r.Length
        foreach ($n in $nouns) {
            if ($n.Index -lt $rEnd -or ($n.Index - $rEnd) -gt $g) { continue }
            $nEnd = $n.Index + $n.Length
            foreach ($v in $verbs) {
                $vEnd = $v.Index + $v.Length
                # 'an' (press) followed by a Latin letter or xia/jian/niu means pressing a key/button, not following steps (replay FP 863bc8ec)
                if ($v.Value -ceq $c.An -and $vEnd -lt $s.Length -and $c.AnSkip.IsMatch($s, $vEnd)) { continue }
                $before = ($vEnd -le $r.Index -and ($r.Index - $vEnd) -le $g)
                $between = ($v.Index -ge $rEnd -and $vEnd -le $n.Index)
                $after = ($v.Index -ge $nEnd -and ($v.Index - $nEnd) -le $g)
                if ($before -or $between -or $after) { return $true }
            }
        }
    }
    return $false
}

# R1: returns a snippet of the offending sentence, or $null.
function EscFindR1([string]$msg) {
    if ([string]::IsNullOrWhiteSpace($msg)) { return $null }
    if ($msg.Length -gt $script:EscMaxChars) { $msg = $msg.Substring(0, $script:EscMaxChars) }
    if (EscHasCommandBody $msg) { return $null }
    $c = EscInit
    foreach ($raw in [regex]::Split((EscStrip $msg), $script:EscSplitRx)) {
        $s = [regex]::Replace($raw, $script:EscSpaceRx, '')
        $s = [regex]::Replace($s, $script:EscBulletRx, '')
        if ($s.Length -lt 4) { continue }
        if (-not (EscSentenceHit $c $s)) { continue }
        if (-not $c.Imper.IsMatch($s)) {
            $startsVerb = $false
            foreach ($v in $c.Verbs) { if ($s.StartsWith($v, [StringComparison]::Ordinal)) { $startsVerb = $true; break } }
            if (-not $startsVerb) { continue }
            if ($c.Done.IsMatch($s)) { continue }
        }
        return (EscSnippet $raw)
    }
    return $null
}

# R2: returns a snippet of the first thinking block that asks the user to act, or $null.
function EscFindR2($thinks, [string]$msg) {
    if (EscHasCommandBody $msg) { return $null }
    $c = EscInit
    foreach ($t in @($thinks)) {
        if ([string]::IsNullOrWhiteSpace("$t")) { continue }
        $x = "$t"
        if ($x.Length -gt 20000) { $x = $x.Substring(0, 20000) }
        $x = [regex]::Replace($x, $script:EscZwRx, '')
        # clipboard / post contain the 'paste' character but are not instructions (replay FP 8a0d3c27)
        $x = $c.R2Noise.Replace($x, ' ')
        if ($c.R2.IsMatch($x)) { return (EscSnippet $x) }
    }
    return $null
}

# Outcome log for the log-only mode and for hit statistics. Records rule ids and lengths only, never message text.
function EscNoReparseUnderTemp([string]$full, [string]$tmpRoot) {
    $stop = $tmpRoot.TrimEnd('\', '/')
    $p = $full
    while ($p -and $p.StartsWith($stop, [StringComparison]::OrdinalIgnoreCase)) {
        if (Test-Path -LiteralPath $p) {
            try {
                if ((Get-Item -LiteralPath $p -Force -ErrorAction Stop).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
            } catch { return $false }
        }
        $parent = [IO.Path]::GetDirectoryName($p)
        if (-not $parent -or $parent -eq $p) { break }
        $p = $parent
    }
    return $true
}
function EscGovLog([string]$decision, [string]$why) {
    try {
        $dir = Join-Path $HOME '.claude\governance-logs'
        if ($env:GOVLOG_DIR) {
            try {
                $cand = [IO.Path]::GetFullPath($env:GOVLOG_DIR)
                $tr = [IO.Path]::GetFullPath(([IO.Path]::GetTempPath()))
                if ($cand.StartsWith($tr, [StringComparison]::OrdinalIgnoreCase) -and (EscNoReparseUnderTemp $cand $tr)) { $dir = $cand }
            } catch { }
        }
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $f = Join-Path $dir ('decisions-' + (Get-Date -Format 'yyyy-MM') + '.jsonl')
        $line = @{ ts = (Get-Date -Format 'o'); hook = 'detect-language-drift'; decision = $decision; why = $why } | ConvertTo-Json -Compress
        Add-Content -LiteralPath $f -Value $line -Encoding utf8
    } catch { }
}
