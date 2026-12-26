[CmdletBinding()]
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$InputPath)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$appTitle = 'MKV 字幕擷取'

function Show-Error([string]$msg) {
    [System.Windows.Forms.MessageBox]::Show($msg, $appTitle, 'OK', 'Error') | Out-Null
}
function Show-Info([string]$msg) {
    [System.Windows.Forms.MessageBox]::Show($msg, $appTitle, 'OK', 'Information') | Out-Null
}
function Ask-Overwrite([string]$msg) {
    return [string][System.Windows.Forms.MessageBox]::Show($msg, $appTitle, 'YesNoCancel', 'Warning')
}

try {
    if (-not ('MkvSub.MkvFile' -as [type])) {
        Add-Type -Path (Join-Path $PSScriptRoot 'MkvSubExtract.cs')
    }
} catch {
    Show-Error ("程式元件載入失敗：`n" + $_.Exception.Message)
    exit 1
}

# Draw at the real screen resolution (otherwise Windows stretches the window and
# the text is blurry), and scale all pixel sizes ourselves. Must run before any window.
[void][MkvSub.Dpi]::SetProcessDPIAware()
$g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
$script:dpiScale = $g.DpiX / 96
$g.Dispose()
function Get-Px([double]$n) { return [int][Math]::Round($n * $script:dpiScale) }

# key (full path) -> @{ Path; Key; Mkv; Group; Rows }
$script:videos = [ordered]@{}
# column index -> HashSet of excluded cell values
$script:filters = @{}
$script:busy = $false
$script:closeAfter = $false
$script:curIndex = 0
$script:curTotal = 1
$script:curName = ''

$formatNames = @{
    'srt'    = 'SRT 文字'
    'ass'    = 'ASS 文字（含特效樣式）'
    'ssa'    = 'SSA 文字'
    'vtt'    = 'WebVTT 文字'
    'sup'    = 'PGS 圖片（藍光）'
    'vobsub' = 'VobSub 圖片（DVD）'
}
$problemNames = @{
    'codec'       = '不支援的格式'
    'encrypted'   = '已加密，無法取出'
    'compression' = '不支援的壓縮方式'
}
$colOutput = 6
$colResult = 7

# ---------------------------------------------------------------- UI
$font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10)

$form = New-Object System.Windows.Forms.Form
$form.Text = $appTitle
$form.AutoScaleMode = 'None'
$form.ClientSize = New-Object System.Drawing.Size((Get-Px 964), (Get-Px 581))
$form.MinimumSize = New-Object System.Drawing.Size((Get-Px 820), (Get-Px 480))
$form.StartPosition = 'CenterScreen'
$form.Font = $font

function New-Ctl($type, $x, $y, $w, $h, $anchor) {
    $c = New-Object "System.Windows.Forms.$type"
    $c.Location = New-Object System.Drawing.Point((Get-Px $x), (Get-Px $y))
    $c.Size = New-Object System.Drawing.Size((Get-Px $w), (Get-Px $h))
    $c.Anchor = $anchor
    $form.Controls.Add($c)
    return $c
}

$btnAdd = New-Ctl Button 12 10 110 32 'Top,Left'
$btnAdd.Text = '加入影片…'
$btnAddDir = New-Ctl Button 128 10 125 32 'Top,Left'
$btnAddDir.Text = '加入資料夾…'
$btnRemove = New-Ctl Button 259 10 130 32 'Top,Left'
$btnRemove.Text = '移除選取影片'
$btnClear = New-Ctl Button 395 10 80 32 'Top,Left'
$btnClear.Text = '清空'

$hint = New-Ctl Label 12 48 942 22 'Top,Left,Right'
$hint.Text = '可以一次選多部影片，或把多個 .mkv、整個資料夾（含子資料夾）拖進這個視窗。'
$hint.ForeColor = [System.Drawing.Color]::DimGray

$list = New-Ctl ListView 12 74 942 330 'Top,Left,Right,Bottom'
$list.View = 'Details'
$list.CheckBoxes = $true
$list.FullRowSelect = $true
$list.GridLines = $true
$list.HideSelection = $false
$list.ShowGroups = $true
$columnTitles = @('軌道', '格式', '語言', '名稱', '預設', '強制', '輸出檔名', '結果')
$columnWidths = @(65, 175, 85, 165, 65, 65, 225, 95)
$filterColumnCount = 6   # the first 6 columns can be filtered
for ($i = 0; $i -lt $columnTitles.Count; $i++) {
    [void]$list.Columns.Add($columnTitles[$i], (Get-Px $columnWidths[$i]))
}

$lblQuick = New-Ctl Label 12 418 80 24 'Bottom,Left'
$lblQuick.Text = '快速勾選：'
$btnAll = New-Ctl Button 95 412 70 32 'Bottom,Left'
$btnAll.Text = '全選'
$btnNone = New-Ctl Button 171 412 80 32 'Bottom,Left'
$btnNone.Text = '全不選'
$btnClearFilter = New-Ctl Button 257 412 100 32 'Bottom,Left'
$btnClearFilter.Text = '清除篩選'
$btnClearFilter.Enabled = $false
$lblFilter = New-Ctl Label 365 418 589 24 'Bottom,Left,Right'
$lblFilter.Text = '點欄位標題可篩選。全選、全不選和取出，都只作用在顯示中的字幕。'
$lblFilter.ForeColor = [System.Drawing.Color]::DimGray

$rbBeside = New-Ctl RadioButton 12 452 150 26 'Bottom,Left'
$rbBeside.Text = '存在各影片旁邊'
$rbBeside.Checked = $true
$rbFolder = New-Ctl RadioButton 170 452 105 26 'Bottom,Left'
$rbFolder.Text = '全部存到：'
$txtOut = New-Ctl TextBox 278 452 560 26 'Bottom,Left,Right'
$txtOut.Enabled = $false
$btnOut = New-Ctl Button 844 450 110 30 'Bottom,Right'
$btnOut.Text = '選擇…'
$btnOut.Enabled = $false

$progress = New-Ctl ProgressBar 12 490 942 20 'Bottom,Left,Right'
$progress.Maximum = 1000

$status = New-Ctl Label 12 514 942 24 'Bottom,Left,Right'
$status.Text = '請加入 .mkv 影片'

$btnFolder = New-Ctl Button 12 540 140 32 'Bottom,Left'
$btnFolder.Text = '開啟輸出資料夾'
$btnGo = New-Ctl Button 728 540 120 32 'Bottom,Right'
$btnGo.Text = '取出字幕'
$btnGo.Enabled = $false
$btnStop = New-Ctl Button 854 540 100 32 'Bottom,Right'
$btnStop.Text = '停止'
$btnStop.Enabled = $false

# ---------------------------------------------------------------- helpers
function Get-SafeName([string]$s) {
    foreach ($c in [System.IO.Path]::GetInvalidFileNameChars()) { $s = $s.Replace([string]$c, '_') }
    return $s.Trim()
}

function Get-RootError($err) {
    $ex = $err.Exception
    while ($ex.InnerException) { $ex = $ex.InnerException }
    return $ex
}

function Get-Exts($t) {
    if ($t.Kind -eq 'vobsub') { return @('.idx', '.sub') }
    return @('.' + $t.Kind)
}

function Get-OutDir($v) {
    if ($rbFolder.Checked) { return $txtOut.Text.Trim() }
    return [System.IO.Path]::GetDirectoryName($v.Path)
}

function Get-TrackStem([string]$stem, $t) {
    $n = $stem + '.' + (Get-SafeName $t.Lang)
    if ($t.IsForced) { $n += '.forced' }
    return $n
}

function Format-Capped($items, [int]$max) {
    $arr = @($items)
    if ($arr.Count -le $max) { return ($arr -join "`n") }
    return ((@($arr[0..($max - 1)]) -join "`n") + "`n…還有 $($arr.Count - $max) 項")
}

# Assign each extractable track a unique output name (without extension)
function Update-OutputNames {
    $used = @{}
    foreach ($v in @($script:videos.Values)) {
        $dir = Get-OutDir $v
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($v.Path)
        $counts = @{}
        foreach ($r in $v.Rows) {
            $t = $r.Tag.Track
            if ($t.Problem -or -not $r.Tag.Shown) { continue }
            $k = (Get-TrackStem $stem $t) + '|' + $t.Kind
            $counts[$k] = 1 + [int]$counts[$k]
        }
        foreach ($r in $v.Rows) {
            $t = $r.Tag.Track
            if ($t.Problem) { $r.SubItems[$colOutput].Text = '—'; continue }
            if (-not $r.Tag.Shown) { continue }
            $n = Get-TrackStem $stem $t
            if ($counts[$n + '|' + $t.Kind] -gt 1) { $n += '.track' + $t.Number }
            $candidate = $n
            $i = 2
            while ($used.ContainsKey($dir + '\' + $candidate + '|' + $t.Kind)) {
                $candidate = $n + '.' + $i
                $i++
            }
            $used[$dir + '\' + $candidate + '|' + $t.Kind] = 1
            $r.Tag.Base = $candidate
            $r.SubItems[$colOutput].Text = $candidate + (@(Get-Exts $t) -join ' + ')
        }
    }
}

function Update-Buttons {
    $btnGo.Enabled = (-not $script:busy) -and ($list.CheckedItems.Count -gt 0)
    $btnClearFilter.Enabled = (-not $script:busy) -and ($script:filters.Count -gt 0)
}

function Update-Summary {
    $tracks = 0
    foreach ($v in @($script:videos.Values)) { $tracks += $v.Rows.Count }
    if ($script:videos.Count -eq 0) { $status.Text = '請加入 .mkv 影片' }
    elseif ($script:filters.Count -gt 0) { $status.Text = "目前共 $($script:videos.Count) 部影片、$tracks 個字幕軌，篩選後顯示 $($list.Items.Count) 個。" }
    else { $status.Text = "目前共 $($script:videos.Count) 部影片、$tracks 個字幕軌。" }
}

# ---------------------------------------------------------------- column filters (Excel style)
function Update-FilterHeaders {
    for ($i = 0; $i -lt $filterColumnCount; $i++) {
        $mark = if ($script:filters.ContainsKey($i)) { ' ▼' } else { ' ▽' }
        $list.Columns[$i].Text = $columnTitles[$i] + $mark
    }
}

function Test-RowShown($r) {
    foreach ($c in @($script:filters.Keys)) {
        if ($script:filters[$c].Contains($r.SubItems[$c].Text)) { return $false }
    }
    return $true
}

function Apply-Filters {
    $list.BeginUpdate()
    foreach ($v in @($script:videos.Values)) {
        foreach ($r in $v.Rows) { if ($r.ListView) { $r.Tag.WasChecked = $r.Checked } }
    }
    $list.Items.Clear()
    foreach ($v in @($script:videos.Values)) {
        foreach ($r in $v.Rows) {
            $r.Tag.Shown = Test-RowShown $r
            if ($r.Tag.Shown) {
                [void]$list.Items.Add($r)
                $r.Group = $v.Group
                $r.Checked = [bool]$r.Tag.WasChecked
            }
        }
    }
    Update-OutputNames
    $list.EndUpdate()
    Update-FilterHeaders
    Update-Buttons
    Update-Summary
}

function Clear-Filters {
    if ($script:busy) { return }
    $script:filters.Clear()
    Apply-Filters
}

# Distinct values of a column (value -> row count), among rows that pass the OTHER columns' filters
function Get-FilterValues([int]$col) {
    $values = New-Object 'System.Collections.Generic.Dictionary[string,int]'
    foreach ($v in @($script:videos.Values)) {
        foreach ($r in $v.Rows) {
            $passes = $true
            foreach ($c in @($script:filters.Keys)) {
                if ($c -ne $col -and $script:filters[$c].Contains($r.SubItems[$c].Text)) { $passes = $false; break }
            }
            if (-not $passes) { continue }
            $text = $r.SubItems[$col].Text
            if ($values.ContainsKey($text)) { $values[$text] = $values[$text] + 1 } else { $values[$text] = 1 }
        }
    }
    return , $values
}

# $state: value -> keep. Values not in $state (hidden by other filters) keep their old setting.
function Set-ColumnFilter([int]$col, $state) {
    $excluded = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($script:filters.ContainsKey($col)) {
        foreach ($old in $script:filters[$col]) { if (-not $state.ContainsKey($old)) { [void]$excluded.Add($old) } }
    }
    foreach ($k in @($state.Keys)) { if (-not $state[$k]) { [void]$excluded.Add($k) } }
    if ($excluded.Count -eq 0) { [void]$script:filters.Remove($col) } else { $script:filters[$col] = $excluded }
    Apply-Filters
}

function Update-FilterOk {
    $any = $false
    foreach ($k in @($script:fltState.Keys)) { if ($script:fltState[$k]) { $any = $true; break } }
    $script:fltOk.Enabled = $any
}

function Update-FilterList {
    $script:fltLoading = $true
    $script:fltList.BeginUpdate()
    $script:fltList.Items.Clear()
    $q = $script:fltSearch.Text.Trim()
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($k in $script:fltOrder) {
        $label = if ($k -eq '') { '(空白)' } else { $k }
        if ($q -and $label.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $keys.Add($k)
        [void]$script:fltList.Items.Add("$label  ($($script:fltCounts[$k]))", [bool]$script:fltState[$k])
    }
    $script:fltList.EndUpdate()
    $script:fltKeys = $keys
    $script:fltLoading = $false
    Update-FilterOk
}

function Set-ListedFilterValues([bool]$keep) {
    foreach ($k in $script:fltKeys) { $script:fltState[$k] = $keep }
    Update-FilterList
}

function Show-Filter([int]$col) {
    if ($script:busy -or $col -ge $filterColumnCount -or $script:videos.Count -eq 0) { return }
    $values = Get-FilterValues $col
    if ($values.Count -eq 0) { return }

    $names = @($values.Keys)
    if (@($names | Where-Object { $_ -notmatch '^\d+$' }).Count -eq 0) { $script:fltOrder = @($names | Sort-Object { [int]$_ }) }
    else { $script:fltOrder = @($names | Sort-Object) }
    $script:fltCounts = $values
    $script:fltState = New-Object 'System.Collections.Generic.Dictionary[string,bool]'
    foreach ($k in $names) {
        $script:fltState[$k] = -not ($script:filters.ContainsKey($col) -and $script:filters[$col].Contains($k))
    }

    $f = New-Object System.Windows.Forms.Form
    $f.Text = '篩選：' + $columnTitles[$col]
    $f.FormBorderStyle = 'FixedToolWindow'
    $f.StartPosition = 'Manual'
    $f.AutoScaleMode = 'None'
    $f.ClientSize = New-Object System.Drawing.Size((Get-Px 290), (Get-Px 370))
    $f.ShowInTaskbar = $false
    $f.Font = $font
    $script:fltForm = $f

    $search = New-Object System.Windows.Forms.TextBox
    $search.SetBounds((Get-Px 10), (Get-Px 10), (Get-Px 270), (Get-Px 26))
    $f.Controls.Add($search)
    $script:fltSearch = $search

    $tip = New-Object System.Windows.Forms.Label
    $tip.SetBounds((Get-Px 10), (Get-Px 38), (Get-Px 270), (Get-Px 22))
    $tip.Text = '上方可搜尋，下列按鈕只影響搜尋結果'
    $tip.ForeColor = [System.Drawing.Color]::DimGray
    $f.Controls.Add($tip)

    $all = New-Object System.Windows.Forms.Button
    $all.SetBounds((Get-Px 10), (Get-Px 62), (Get-Px 80), (Get-Px 30))
    $all.Text = '全選'
    $f.Controls.Add($all)
    $script:fltAll = $all

    $none = New-Object System.Windows.Forms.Button
    $none.SetBounds((Get-Px 96), (Get-Px 62), (Get-Px 80), (Get-Px 30))
    $none.Text = '全不選'
    $f.Controls.Add($none)
    $script:fltNone = $none

    $clb = New-Object System.Windows.Forms.CheckedListBox
    $clb.SetBounds((Get-Px 10), (Get-Px 98), (Get-Px 270), (Get-Px 226))
    $clb.CheckOnClick = $true
    $clb.IntegralHeight = $false
    $f.Controls.Add($clb)
    $script:fltList = $clb

    $ok = New-Object System.Windows.Forms.Button
    $ok.SetBounds((Get-Px 114), (Get-Px 332), (Get-Px 80), (Get-Px 30))
    $ok.Text = '確定'
    $ok.DialogResult = 'OK'
    $f.Controls.Add($ok)
    $f.AcceptButton = $ok
    $script:fltOk = $ok

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.SetBounds((Get-Px 200), (Get-Px 332), (Get-Px 80), (Get-Px 30))
    $cancel.Text = '取消'
    $cancel.DialogResult = 'Cancel'
    $f.Controls.Add($cancel)
    $f.CancelButton = $cancel

    $search.Add_TextChanged({ Update-FilterList })
    $all.Add_Click({ Set-ListedFilterValues $true })
    $none.Add_Click({ Set-ListedFilterValues $false })
    $clb.Add_ItemCheck({
        param($s, $e)
        if ($script:fltLoading) { return }
        $script:fltState[$script:fltKeys[$e.Index]] = ([string]$e.NewValue -eq 'Checked')
        Update-FilterOk
    })

    Update-FilterList

    $x = 0
    for ($i = 0; $i -lt $col; $i++) { $x += $list.Columns[$i].Width }
    $pt = $list.PointToScreen((New-Object System.Drawing.Point($x, (Get-Px 26))))
    $area = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea
    $f.Left = [Math]::Max($area.Left, [Math]::Min($pt.X, $area.Right - $f.Width))
    $f.Top = [Math]::Max($area.Top, [Math]::Min($pt.Y, $area.Bottom - $f.Height))

    $result = $f.ShowDialog($form)
    $f.Dispose()
    if ([string]$result -eq 'OK') { Set-ColumnFilter $col $script:fltState }
}

function Add-Row($v, $t) {
    $fmt = $formatNames[$t.Kind]
    if (-not $fmt) { $fmt = $t.Codec }
    if ($t.Problem) { $fmt = $problemNames[$t.Problem] + ' (' + $t.Codec + ')' }
    $item = New-Object System.Windows.Forms.ListViewItem([string]$t.Number, $v.Group)
    [void]$item.SubItems.Add($fmt)
    [void]$item.SubItems.Add($t.Lang)
    [void]$item.SubItems.Add($t.Name)
    [void]$item.SubItems.Add($(if ($t.IsDefault) { '是' } else { '' }))
    [void]$item.SubItems.Add($(if ($t.IsForced) { '是' } else { '' }))
    [void]$item.SubItems.Add('')
    [void]$item.SubItems.Add('')
    $item.Tag = @{ Track = $t; Video = $v; Base = ''; Shown = $true; WasChecked = (-not $t.Problem) }
    if ($t.Problem) { $item.ForeColor = [System.Drawing.Color]::Gray }
    [void]$list.Items.Add($item)
    [void]$v.Rows.Add($item)
    if (-not $t.Problem) { $item.Checked = $true }
}

function Add-Videos([string[]]$paths) {
    if ($script:busy -or -not $paths) { return }
    $script:busy = $true
    Update-Buttons
    $status.Text = '正在尋找影片…'
    [System.Windows.Forms.Application]::DoEvents()

    $files = New-Object System.Collections.Generic.List[string]
    $notMkv = 0
    foreach ($p in $paths) {
        if (Test-Path -LiteralPath $p -PathType Container) {
            foreach ($f in @(Get-ChildItem -LiteralPath $p -Recurse -File -Filter '*.mkv' -ErrorAction SilentlyContinue)) {
                $files.Add($f.FullName)
            }
        } elseif ([System.IO.Path]::GetExtension($p) -match '^\.(mkv|mka|mks)$') {
            $files.Add($p)
        } else {
            $notMkv++
        }
    }

    $added = 0
    $duplicates = 0
    $bad = New-Object System.Collections.Generic.List[string]
    $noSubs = New-Object System.Collections.Generic.List[string]
    $list.BeginUpdate()
    try {
        for ($i = 0; $i -lt $files.Count; $i++) {
            $path = [System.IO.Path]::GetFullPath($files[$i])
            $name = [System.IO.Path]::GetFileName($path)
            $key = $path.ToLowerInvariant()
            $progress.Value = [int](1000 * ($i + 1) / $files.Count)
            $status.Text = "正在讀取影片資訊 $($i + 1)/$($files.Count)：$name"
            [System.Windows.Forms.Application]::DoEvents()
            if ($script:videos.Contains($key)) { $duplicates++; continue }
            try {
                $mkv = [MkvSub.MkvFile]::Open($path)
            } catch {
                $ex = Get-RootError $_
                if ($ex.Message -match 'NOT_MKV') { $bad.Add("$name（不是有效的 MKV）") }
                elseif ($ex.Message -match 'NO_TRACKS') { $bad.Add("$name（找不到軌道資訊，檔案可能損毀）") }
                else { $bad.Add("$name（$($ex.Message)）") }
                continue
            }
            $subs = $mkv.SubtitleTracks
            if ($subs.Count -eq 0) { $noSubs.Add($name); continue }
            $group = New-Object System.Windows.Forms.ListViewGroup("$name（$($subs.Count) 個字幕軌）")
            [void]$list.Groups.Add($group)
            $v = @{ Path = $path; Key = $key; Mkv = $mkv; Group = $group
                    Rows = New-Object System.Collections.ArrayList }
            $script:videos[$key] = $v
            foreach ($t in $subs) { Add-Row $v $t }
            $added++
        }
        Update-OutputNames
    } finally {
        $list.EndUpdate()
        $script:busy = $false
    }
    if ($script:filters.Count -gt 0) { Apply-Filters }
    Update-Buttons
    $progress.Value = 0
    Update-Summary

    $notes = @()
    if ($bad.Count -gt 0) { $notes += "無法讀取 $($bad.Count) 個檔案：`n" + (Format-Capped $bad 10) }
    if ($noSubs.Count -gt 0) { $notes += "沒有字幕軌，未加入 $($noSubs.Count) 部：`n" + (Format-Capped $noSubs 10) }
    if ($duplicates -gt 0) { $notes += "已經在清單裡，略過 $duplicates 部。" }
    if ($notMkv -gt 0) { $notes += "不是 MKV 檔案，略過 $notMkv 個。" }
    if ($added -eq 0 -and $notes.Count -eq 0) { $notes += '沒有找到 .mkv 影片。' }
    if ($notes.Count -gt 0) { Show-Info ("已加入 $added 部影片。`n`n" + ($notes -join "`n`n")) }
}

function Remove-Video($v) {
    foreach ($r in $v.Rows) { if ($r.ListView) { $list.Items.Remove($r) } }
    $list.Groups.Remove($v.Group)
    $script:videos.Remove($v.Key)
}

function Remove-SelectedVideos {
    if ($script:busy) { return }
    $keys = @{}
    foreach ($r in $list.SelectedItems) { $keys[$r.Tag.Video.Key] = $r.Tag.Video }
    if ($keys.Count -eq 0) { $status.Text = '請先點選要移除的影片底下任一列。'; return }
    $list.BeginUpdate()
    foreach ($v in @($keys.Values)) { Remove-Video $v }
    Update-OutputNames
    $list.EndUpdate()
    Update-Buttons
    Update-Summary
}

function Clear-Videos {
    if ($script:busy) { return }
    $list.BeginUpdate()
    $list.Items.Clear()
    $list.Groups.Clear()
    $list.EndUpdate()
    $script:videos.Clear()
    $script:filters.Clear()
    Update-FilterHeaders
    Update-Buttons
    $progress.Value = 0
    Update-Summary
}

function Set-AllChecks([scriptblock]$want) {
    foreach ($v in @($script:videos.Values)) {
        foreach ($r in $v.Rows) { if ($r.Tag.Shown) { $r.Checked = [bool](& $want $r.Tag.Track) } }
    }
}

function Set-Busy([bool]$b) {
    $script:busy = $b
    foreach ($c in @($btnAdd, $btnAddDir, $btnRemove, $btnClear, $btnAll, $btnNone, $rbBeside, $rbFolder)) {
        $c.Enabled = -not $b
    }
    $txtOut.Enabled = (-not $b) -and $rbFolder.Checked
    $btnOut.Enabled = (-not $b) -and $rbFolder.Checked
    $btnStop.Enabled = $b
    Update-Buttons
}

function Start-Extract {
    if ($script:busy) { return }
    if ($rbFolder.Checked) {
        $single = $txtOut.Text.Trim()
        if (-not $single) { Show-Error '請先選擇輸出資料夾。'; return }
        if (-not (Test-Path -LiteralPath $single)) {
            try { New-Item -ItemType Directory -Path $single -Force -ErrorAction Stop | Out-Null }
            catch { Show-Error "無法建立輸出資料夾：$single"; return }
        }
    }
    Update-OutputNames

    # find output files that already exist
    $existingRows = @{}
    $existingNames = New-Object System.Collections.Generic.List[string]
    foreach ($v in @($script:videos.Values)) {
        $dir = Get-OutDir $v
        foreach ($r in $v.Rows) {
            if (-not $r.Tag.Shown -or -not $r.Checked) { continue }
            foreach ($e in (Get-Exts $r.Tag.Track)) {
                $f = [System.IO.Path]::Combine($dir, $r.Tag.Base + $e)
                if (Test-Path -LiteralPath $f) {
                    $existingRows[$r.Tag.Video.Key + '|' + $r.Tag.Track.Number] = $true
                    $existingNames.Add([System.IO.Path]::GetFileName($f))
                }
            }
        }
    }
    $skipExisting = $false
    if ($existingNames.Count -gt 0) {
        $answer = Ask-Overwrite ("有 $($existingNames.Count) 個字幕檔已經存在：`n`n" + (Format-Capped $existingNames 12) +
            "`n`n按「是」覆蓋，按「否」略過這些字幕，按「取消」不做任何事。")
        if ($answer -eq 'Cancel') { return }
        $skipExisting = ($answer -eq 'No')
    }

    # build the work list
    $jobs = New-Object System.Collections.ArrayList
    $skipped = 0
    foreach ($v in @($script:videos.Values)) {
        $rows = New-Object System.Collections.ArrayList
        foreach ($r in $v.Rows) {
            $r.SubItems[$colResult].Text = ''
            if (-not $r.Tag.Shown -or -not $r.Checked) { continue }
            if ($skipExisting -and $existingRows.ContainsKey($v.Key + '|' + $r.Tag.Track.Number)) {
                $r.SubItems[$colResult].Text = '已略過'
                $skipped++
                continue
            }
            [void]$rows.Add($r)
        }
        if ($rows.Count -gt 0) { [void]$jobs.Add(@{ Video = $v; Rows = $rows }) }
    }
    if ($jobs.Count -eq 0) { $status.Text = '沒有需要取出的字幕。'; return }

    Set-Busy $true
    [MkvSub.Extractor]::Cancel = $false
    $progress.Value = 0
    $script:curTotal = $jobs.Count
    $cb = [Action[double]] {
        param($p)
        $overall = ($script:curIndex + $p) / $script:curTotal
        $progress.Value = [Math]::Min(1000, [int]($overall * 1000))
        $status.Text = "第 $($script:curIndex + 1)/$($script:curTotal) 部（$([Math]::Floor($p * 100))%）：$($script:curName)"
        [System.Windows.Forms.Application]::DoEvents()
    }

    $doneTracks = 0
    $doneVideos = 0
    $failures = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $cancelled = $false

    try {
        for ($i = 0; $i -lt $jobs.Count; $i++) {
            if ([MkvSub.Extractor]::Cancel) { $cancelled = $true; break }
            $job = $jobs[$i]
            $v = $job.Video
            $name = [System.IO.Path]::GetFileName($v.Path)
            $script:curIndex = $i
            $script:curName = $name
            $dir = Get-OutDir $v

            $writers = New-Object 'System.Collections.Generic.List[MkvSub.SubWriter]'
            try {
                foreach ($r in $job.Rows) {
                    $writers.Add([MkvSub.SubWriter]::Create($r.Tag.Track, [System.IO.Path]::Combine($dir, $r.Tag.Base)))
                }
            } catch {
                foreach ($w in $writers) { $w.Abort() }
                foreach ($r in $job.Rows) { $r.SubItems[$colResult].Text = '失敗' }
                $failures.Add("$name（無法建立輸出檔：$((Get-RootError $_).Message)）")
                continue
            }

            try {
                $warn = [MkvSub.Extractor]::Run($v.Mkv, $writers.ToArray(), $cb)
                $mark = ''
                if ($warn -match 'LACED') { $warnings.Add("$name：部分字幕封包格式不支援，已略過"); $mark = '⚠ ' }
                if ($warn -match 'TRUNCATED') { $warnings.Add("$name：檔案結尾可能損毀，字幕可能不完整"); $mark = '⚠ ' }
                for ($j = 0; $j -lt $writers.Count; $j++) {
                    $job.Rows[$j].SubItems[$colResult].Text = $mark + '✓ ' + $writers[$j].Count + ' 句'
                }
                $doneTracks += $writers.Count
                $doneVideos++
            } catch {
                $ex = Get-RootError $_
                if ($ex -is [System.OperationCanceledException]) {
                    foreach ($r in $job.Rows) { $r.SubItems[$colResult].Text = '已停止' }
                    $cancelled = $true
                    break
                }
                foreach ($r in $job.Rows) { $r.SubItems[$colResult].Text = '失敗' }
                $failures.Add("$name（$($ex.Message)）")
            }
        }
    } finally {
        Set-Busy $false
    }

    if ($cancelled) {
        $progress.Value = 0
        $status.Text = "已停止。已完成 $doneVideos 部影片，正在處理的那部影片沒有產生字幕檔。"
    } else {
        $progress.Value = 1000
        $status.Text = "完成：$doneVideos 部影片，共取出 $doneTracks 個字幕軌。"
    }
    if ($script:closeAfter) { return }
    if ($cancelled) { return }

    $msg = "完成 $doneVideos 部影片，共取出 $doneTracks 個字幕軌。"
    if ($skipped -gt 0) { $msg += "`n略過已存在的字幕 $skipped 個。" }
    if ($failures.Count -gt 0) { $msg += "`n`n失敗 $($failures.Count) 部：`n" + (Format-Capped $failures 10) }
    if ($warnings.Count -gt 0) { $msg += "`n`n注意：`n" + (Format-Capped $warnings 10) }
    $msg += "`n`n每個字幕的結果都顯示在清單最右欄。"
    Show-Info $msg
}

# ---------------------------------------------------------------- events
$btnAdd.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Filter = 'MKV 影片 (*.mkv;*.mka;*.mks)|*.mkv;*.mka;*.mks|所有檔案 (*.*)|*.*'
    $dlg.Title = '選擇 MKV 影片（可多選）'
    $dlg.Multiselect = $true
    if ($dlg.ShowDialog($form) -eq 'OK') { Add-Videos $dlg.FileNames }
})

$btnAddDir.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '選擇資料夾，裡面（含子資料夾）所有 .mkv 都會加入'
    if ($dlg.ShowDialog($form) -eq 'OK') { Add-Videos @($dlg.SelectedPath) }
})

$btnRemove.Add_Click({ Remove-SelectedVideos })
$btnClear.Add_Click({ Clear-Videos })

$btnOut.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '選擇字幕的輸出資料夾'
    if ($txtOut.Text -and (Test-Path -LiteralPath $txtOut.Text)) { $dlg.SelectedPath = $txtOut.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtOut.Text = $dlg.SelectedPath }
})

$rbFolder.Add_CheckedChanged({
    $txtOut.Enabled = $rbFolder.Checked
    $btnOut.Enabled = $rbFolder.Checked
    Update-OutputNames
})

$btnFolder.Add_Click({
    $d = $null
    if ($rbFolder.Checked) { $d = $txtOut.Text.Trim() }
    elseif ($list.SelectedItems.Count -gt 0) { $d = Get-OutDir $list.SelectedItems[0].Tag.Video }
    elseif ($script:videos.Count -gt 0) { $d = Get-OutDir @($script:videos.Values)[0] }
    if ($d -and (Test-Path -LiteralPath $d)) { Start-Process explorer.exe -ArgumentList "`"$d`"" }
})

$btnAll.Add_Click({ Set-AllChecks { param($t) -not $t.Problem } })
$btnNone.Add_Click({ Set-AllChecks { param($t) $false } })
$btnClearFilter.Add_Click({ Clear-Filters })
$list.Add_ColumnClick({ param($s, $e) Show-Filter $e.Column })
$btnGo.Add_Click({ Start-Extract })
$btnStop.Add_Click({ [MkvSub.Extractor]::Cancel = $true; $status.Text = '正在停止…' })

$list.Add_ItemCheck({
    param($s, $e)
    if ($list.Items[$e.Index].Tag.Track.Problem) { $e.NewValue = 'Unchecked' }
})
$list.Add_ItemChecked({ Update-Buttons })

$dragEnter = {
    param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop) -and -not $script:busy) { $e.Effect = 'Copy' }
}
$dragDrop = {
    param($s, $e)
    $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    if ($files) { Add-Videos ([string[]]$files) }
}
foreach ($c in @($form, $list)) {
    $c.AllowDrop = $true
    $c.Add_DragEnter($dragEnter)
    $c.Add_DragDrop($dragDrop)
}

$form.Add_FormClosing({
    param($s, $e)
    if ($script:busy) {
        $r = [System.Windows.Forms.MessageBox]::Show('正在處理中，確定要停止並關閉嗎？', $appTitle, 'YesNo', 'Question')
        if ($r -eq 'Yes') { [MkvSub.Extractor]::Cancel = $true; $script:closeAfter = $true }
        $e.Cancel = $true   # let the running work unwind first
    }
})

$form.Add_Shown({
    $form.Activate()
    if ($InputPath) { Add-Videos $InputPath }
})

Update-FilterHeaders

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 300
$timer.Add_Tick({ if ($script:closeAfter -and -not $script:busy) { $timer.Stop(); $form.Close() } })
$timer.Start()

[void]$form.ShowDialog()
