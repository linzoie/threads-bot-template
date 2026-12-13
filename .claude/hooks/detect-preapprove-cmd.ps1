#!/usr/bin/env pwsh
# ============================================================
# detect-preapprove-cmd.ps1  —  Stop hook：給使用者貼的預放行指令缺必填參數
#
# ⚠️ 【只在 code/ 工作區根目錄接線】（2026-11-23 使用者裁定「1+2」）
#   本檔放範本、隨 sync 散佈到各子專案，但**範本 settings.json 刻意不接它**，只有
#   code/.claude/settings.json 接。子專案裡有這支檔 ≠ 子專案受保護。
#   要讓子專案也生效：範本 settings.json 的 Stop 加一段接線，再跑 sync（使用者裁定的升級路）。
#
# 【要治什麼】2026-11-15、11-20、11-23 三次：叫使用者在終端機跑
#   preapprove-webfetch.ps1，卻漏了必填的 -Hosts，使用者貼上後腳本回「需要 -Hosts」。
#   文字規則（全域 CLAUDE.md 會上網的腿那條）已補完整指令（L2 提案 A）；本檔是提案 C 的機械後盾。
#
# 【判定】訊息裡每一處 preapprove-webfetch.ps1，若是「指令形狀」就檢查參數：
#   指令形狀＝同一行檔名之前出現 pwsh／powershell（含 .exe），或路徑緊接在 & 呼叫運算子之後，
#            或該行在路徑之前只有提示字元／開頭反引號、且路徑含斜線（PowerShell 直接呼叫）。
#            markdown 連結、散文裡只提檔名都不算。程式碼區塊**照看**（指令通常就寫在裡面）。
#   參數合格＝有 -Clear（含唯一縮寫 -C…），或 -Hosts（含唯一縮寫 -Hos…、冒號寫法）帶實際的值，
#            或第一個位置參數（腳本 param 沒有 CmdletBinding，第一個位置值綁到 -Hosts）。
#   不合格＝沒有上述任何一種、值是空的／佔位字 <…>／下一個參數，或用了有歧義的 -H／-Ho。
#   行尾「空白＋反引號」視為 PowerShell 續行，先接成一行再判斷；行內程式碼的收尾反引號截斷參數。
#   刻意不接受 -Preset：提案 B 沒做，腳本沒有這個參數，帶了也會失敗。
#
# 【fail-safe：不確定一律放行】讀不到 stdin、不是 JSON、沒有訊息、regex 逾時或任何例外 → exit 0。
#   stop_hook_active 為真（本輪已被任何 Stop hook 擋過）→ exit 0，避免無限迴圈。
#   代價：被擋過的那一輪，其他 Stop hook 也一起放行（它們都有同一個 stop_hook_active 判斷）。
#
# 【誠實邊界——本檔抓不到什麼】（不得從註解移除，否則就是假裝抓得到）
#   1. 只用散文叫使用者「去跑預放行腳本」，沒寫成指令形狀
#   2. 寫在工具呼叫之間、被收成 thinking 的文字（last_assistant_message 只有最後一則）
#   3. -Hosts 的網站清單漏了某個網站（只驗有沒有值，不驗清單對不對）
#   4. 子專案資料夾開的對話、code/ 以外的資料夾、Codex／Antigravity（都沒接線）
#   5. Stop hook 在回覆寫完後才跑：錯的那則通常已顯示在使用者畫面上，本檔只保證更正緊接出現
#   6. 同一行指令後面直接接散文（不在行內程式碼裡）：散文第一個詞會被當成位置參數＝網站值而放行
#   7. 省略 .ps1 副檔名的呼叫（.\preapprove-webfetch -Hours 6）
# → 這是降低發生率的機械後盾，不是防線。
# ============================================================
$ErrorActionPreference = 'SilentlyContinue'

# stdin is read as raw bytes and decoded as UTF-8 (same helper as detect-unread-claim.ps1: the console
# input code page 950 would corrupt non-ASCII text). The byte read only happens when stdin is redirected.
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
# Output leaves as UTF-8 on the raw handles when redirected (the real hook case).
function Initialize-HookUtf8Output {
    try {
        if ([Console]::IsOutputRedirected) { $w = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), (New-Object System.Text.UTF8Encoding $false)); $w.AutoFlush = $true; [Console]::SetOut($w) }
        if ([Console]::IsErrorRedirected) { $w = New-Object System.IO.StreamWriter([Console]::OpenStandardError(), (New-Object System.Text.UTF8Encoding $false)); $w.AutoFlush = $true; [Console]::SetError($w) }
    } catch { }
}

function New-PcRx([string]$Pattern) {
    return [regex]::new($Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(300))
}

# 回傳不合格的那幾行（原文節錄）；空陣列＝全部合格或沒有指令形狀。
function Find-PcIncompleteLines {
    param([string]$Text)
    $rxCont = New-PcRx '[ \t]`[ \t]*\n'
    $rxName = New-PcRx 'preapprove-webfetch\.ps1'
    # 前導字元含 \ 與 /：pwsh 寫成完整路徑（C:\Program Files\PowerShell\7\pwsh.exe）也要認得（攻擊輪 B19／B21）
    $rxInvoker = New-PcRx '(?:^|[\s`''"(&;|\\/])(?:pwsh|powershell)(?:\.exe)?(?=[\s''"]|$)'
    $rxCall = New-PcRx '&\s*[''"]?$'
    $rxPrompt = New-PcRx '^\s*(?:>\s*)?(?:PS [^>]*>\s*)?`*\s*$'
    $rxClear = New-PcRx '(?:^|\s)-c(?:l(?:e(?:a(?:r)?)?)?)?(?::\S*)?(?=\s|$)'
    $rxAmbig = New-PcRx '(?:^|\s)-ho?(?=[\s:]|$)'
    $rxHosts = New-PcRx '(?:^|\s)-hos(?:t(?:s)?)?(?:\:(?<v>\S*)|\s+(?<v>\S+)|(?<v>)\s*$|(?<v>)(?=\s))'
    $rxHours = New-PcRx '(?:^|\s)-hou(?:r(?:s)?)?(?:\:\S*|\s+\S+)?'
    $boundary = " `t'`"``([]"

    # 單獨的 CR 也當換行（攻擊輪 B20：只用 CR 時整則變一行，後面的散文會被當成參數值）
    $norm = $rxCont.Replace((($Text -replace "`r`n", "`n") -replace "`r", "`n"), ' ')
    $bad = @()
    foreach ($line in ($norm -split "`n")) {
        $ms = $rxName.Matches($line)
        for ($i = 0; $i -lt $ms.Count; $i++) {
            $m = $ms[$i]
            $s = $m.Index
            while ($s -gt 0 -and $boundary.IndexOf($line[$s - 1]) -lt 0) { $s-- }
            $prefix = $line.Substring(0, $s)
            $token = $line.Substring($s, $m.Index + $m.Length - $s)
            $isCmd = $rxInvoker.IsMatch($prefix) -or $rxCall.IsMatch($prefix) -or
                ($rxPrompt.IsMatch($prefix) -and ($token.Contains('\') -or $token.Contains('/')))
            if (-not $isCmd) { continue }

            $end = if ($i + 1 -lt $ms.Count) { $ms[$i + 1].Index } else { $line.Length }
            $rest = $line.Substring($m.Index + $m.Length, $end - ($m.Index + $m.Length))
            $tick = $rest.IndexOf('`')
            if ($tick -ge 0) { $rest = $rest.Substring(0, $tick) }
            $rest = ' ' + $rest.TrimStart([char[]]@('"', "'")) + ' '
            # PowerShell 把 en dash／em dash／horizontal bar 當參數前綴（攻擊輪 B18：–Hours 6 曾被當成網站值放行）
            $rest = $rest -replace '[–—―]', '-'

            $ok = $false
            if ($rxAmbig.IsMatch($rest)) { $ok = $false }
            elseif ($rxClear.IsMatch($rest)) { $ok = $true }
            else {
                $hm = $rxHosts.Match($rest)
                $v = $null
                if ($hm.Success) { $v = $hm.Groups['v'].Value }
                else {
                    $leftover = $rxHours.Replace($rest, ' ').Trim()
                    if ($leftover) { $v = ($leftover -split '\s+')[0] }
                }
                if ($null -ne $v) {
                    $vt = $v.Trim()
                    $ok = -not ([string]::IsNullOrEmpty($vt) -or $vt.StartsWith('-') -or $vt.StartsWith('<') -or
                        $vt -eq '""' -or $vt -eq "''")
                }
            }
            if (-not $ok) {
                $excerpt = $line.Trim()
                if ($excerpt.Length -gt 200) { $excerpt = $excerpt.Substring(0, 200) + '…' }
                if ($bad -notcontains $excerpt) { $bad += $excerpt }
            }
        }
    }
    return $bad
}

Initialize-HookUtf8Output
$badLines = @()
try {
    $raw = Read-StdinUtf8
    if (-not $raw) { exit 0 }
    try { $data = $raw | ConvertFrom-Json } catch { exit 0 }
    if ($data.stop_hook_active) { exit 0 }
    $msg = "$($data.last_assistant_message)"
    if ([string]::IsNullOrWhiteSpace($msg)) { exit 0 }
    if ($msg.IndexOf('preapprove-webfetch', [StringComparison]::OrdinalIgnoreCase) -lt 0) { exit 0 }
    $badLines = @(Find-PcIncompleteLines $msg)
} catch { exit 0 }
if ($badLines.Count -eq 0) { exit 0 }

$lines = @(
    '[preapprove-cmd] 這則回覆裡給使用者跑的 preapprove-webfetch.ps1 指令缺必填的 -Hosts 值（或用了佔位字、有歧義的縮寫），使用者貼上會失敗（腳本回「需要 -Hosts」）。',
    '有問題的行：'
)
foreach ($b in ($badLines | Select-Object -First 3)) { $lines += "  $b" }
$lines += @(
    '',
    '請立刻補一則更正：',
    '  1. 第一行寫「上一則的預放行指令作廢，請用下面這行」。',
    '  2. 結尾重貼完整、可一鍵複製的指令，-Hosts 換成這次真正要放行的網站（不可留佔位字；清除用 -Clear）：',
    '     pwsh C:\Users\Linzoie\Documents\Claude\Projects\code\.governance\bin\preapprove-webfetch.ps1 -Hours 6 -Hosts 網站1,網站2',
    '  3. 更正只補指令，不夾帶其他改動或宣稱（本輪被擋後，其他 Stop hook 都會放行一輪）。',
    '',
    '（若這只是在引用舊指令，例如覆盤，說明一句即可繼續——下一輪不會再擋（stop_hook_active）。）'
)
[Console]::Error.WriteLine(($lines -join "`n"))
exit 2
