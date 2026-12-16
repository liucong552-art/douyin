# Windows PowerShell 5.1 / PowerShell 7，使用 Windows 自带的 OpenSSH。
[CmdletBinding()]
param(
    [string] $MediaPath,
    [switch] $SaveCopy,
    [switch] $LibraryOnly
)

$ErrorActionPreference = 'Stop'

function ConvertFrom-VideoSshCommand {
    param([string] $Line)

    # Treat the pasted command as data. Never run it or pass arbitrary SSH flags on.
    if (!$Line -or $Line.Length -gt 4096 -or $Line -match '[\x00-\x08\x0a-\x1f;|&<>]') {
        throw '请粘贴一行 SSH 登录命令。'
    }
    $tokens = @()
    $rest = $Line.Trim()
    while ($rest.Length) {
        if ($rest -notmatch '^("[^"]*"|''[^'']*''|[^\s"'']+)(?:\s+|$)') {
            throw '引号不匹配。带空格的密钥路径请用双引号括起来。'
        }
        $word = $Matches[1]
        $rest = $rest.Substring($Matches[0].Length)
        if ($word.StartsWith('"') -or $word.StartsWith("'")) {
            $word = $word.Substring(1, $word.Length - 2)
        }
        $tokens += $word
    }
    $i = 0
    if ($tokens[0] -match '^ssh(?:\.exe)?$') { $i++ }
    $port = $null
    $key = $null
    $server = $null
    while ($i -lt $tokens.Count) {
        $word = $tokens[$i++]
        if ($word -cmatch '^-(i|p)(.*)$') {
            $flag = $Matches[1]
            $value = $Matches[2]
            if (!$value -and $i -lt $tokens.Count) { $value = $tokens[$i++] }
            if (!$value) { throw "选项 -$flag 缺少值。" }
            if ($flag -ceq 'p') {
                if ($port -or $value -notmatch '^[0-9]{1,5}$' -or [int]$value -lt 1 -or [int]$value -gt 65535) {
                    throw '请只写一个端口，范围为 1 到 65535。'
                }
                $port = [string][int]$value
            } else {
                if ($key) { throw '请只指定一个 -i 密钥路径。' }
                if ($value -match '^(?:\$env:USERPROFILE|\$\{env:USERPROFILE\}|%USERPROFILE%|\$HOME|~)[\\/]+(.+)$') {
                    $value = [IO.Path]::Combine($env:USERPROFILE, $Matches[1])
                }
                if ($value -match '[\x00-\x1f$*?"|<>]' -or $value -match '^[\\/]' -or $value.StartsWith('-')) {
                    throw '请指定本机的密钥文件路径。'
                }
                if ($value -notmatch '^[a-zA-Z]:[\\/]') {
                    $value = [IO.Path]::Combine($PWD.ProviderPath, $value)
                }
                $key = [IO.Path]::GetFullPath($value)
            }
        } elseif (!$server -and $word -match '^[a-zA-Z0-9_][a-zA-Z0-9_.-]*@[a-zA-Z0-9][a-zA-Z0-9.-]*$') {
            $server = $word
        } else {
            throw '仅支持 SSH 的 -i、-p 和 用户名@主机，不支持额外命令或其他选项。'
        }
    }
    if (!$server) { throw '缺少 用户名@服务器，例如 ubuntu@192.0.2.10。' }
    if (!$port) { $port = '22' }
    [pscustomobject]@{ Server = $server; Port = $port; Key = $key }
}

function Get-VideoUploadPlan {
    param([string[]] $Paths, [string] $Root, [string] $Folder)

    if ($Root -notmatch '^/[^"\\\x00-\x1f*?\[\]]+$' -or $Root -match '(^|/)\.\.?(/|$)' -or
        $Folder -notmatch '^upload_[a-zA-Z0-9_]+$') {
        throw '请使用服务器上的绝对目录，例如 /data/cloud/media。'
    }
    $seen = @{}
    $commands = @('progress', ('cd "{0}"' -f $Root), "mkdir $Folder", "cd $Folder")
    $sizes = @(foreach ($path in $Paths) {
        $file = Get-Item -LiteralPath $path
        if ($file.PSIsContainer -or !$file.Length -or $file.FullName -match '["\x00-\x1f]') {
            throw "文件为空或路径无效。请检查 $path"
        }
        if ($seen.ContainsKey($file.Name)) { throw '本批视频有同名文件，请分批上传。' }
        $seen[$file.Name] = $true
        $local = $file.FullName.Replace('\', '/')
        $commands += ('put "{0}" "{1}.part"' -f $local, $seen.Count)
        $commands += ('rename "{0}.part" "./{1}"' -f $seen.Count, $file.Name)
        $file.Length
    })
    if (!$sizes.Count) { throw '未选择文件。' }
    [pscustomobject]@{
        Commands = [string[]]$commands
        Sizes = [long[]]$sizes
        Destination = "$Root/$Folder"
    }
}

function Get-VideoSftpOptions {
    param($Connection, [string] $Batch)
    $options = @('-P', $Connection.Port, '-oBatchMode=no', '-oStrictHostKeyChecking=ask',
                 '-oForwardAgent=no', '-oConnectTimeout=20', '-oServerAliveInterval=30')
    if ($Connection.Key) { $options += @('-i', $Connection.Key, '-oIdentitiesOnly=yes') }
    $options + @('-b', $Batch, '-N', $Connection.Server)
}


# 进度由本批 SFTP 进程的写入量估算，退出码为 0 才报告完成。
function Show-VideoUploadProgress {
    param([int]$ParentId,[string]$BatchPath,[long[]]$Sizes,[hashtable]$State)
    $ErrorActionPreference='Stop'
    $proc=$null
    $form=$null
    function Read-UploadCount([int]$TransferPID) {
        $q=[System.Management.ManagementObject]::new("Win32_Process.Handle='$TransferPID'")
        try { $q.Get(); return [long]$q['WriteTransferCount'] } finally { $q.Dispose() }
    }
    try {
        $lookup=[System.Management.ManagementObjectSearcher]::new("SELECT ProcessId,CommandLine FROM Win32_Process WHERE ParentProcessId=$ParentId AND Name='sftp.exe'")
        try {
            while(!$State.Done -and !$proc) {
                $results=$lookup.Get()
                try {
                    foreach($item in $results) {
                        if(([string]$item.CommandLine).IndexOf($BatchPath,[StringComparison]::OrdinalIgnoreCase) -lt 0){continue}
                        $TransferPID=[int]$item.ProcessId
                        $proc=[Diagnostics.Process]::GetProcessById($TransferPID)
                        $null=$proc.Handle
                        break
                    }
                } finally { $results.Dispose() }
                if(!$proc){ [Threading.Thread]::Sleep(250) }
            }
        } finally { $lookup.Dispose() }
        if(!$proc -or $proc.ProcessName -ne 'sftp'){return}
        # 首批视频字节发出后才显示进度，避免遮住密码提示。
        while(!$State.Done -and !$proc.HasExited -and (Read-UploadCount $TransferPID) -lt 65536) {
            [Threading.Thread]::Sleep(350)
        }
        if($State.Done -or $proc.HasExited){return}
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        [Windows.Forms.Application]::EnableVisualStyles()
        $total=[long]0
        foreach($b in $Sizes){ $total+=$b }
        if ($total -lt 1) {throw 'Missing sizes'}
        $form=New-Object Windows.Forms.Form
        $form.Text='视频上传进度'
        $form.ClientSize=New-Object Drawing.Size(472,202)
        $form.FormBorderStyle='FixedSingle'
        $form.MaximizeBox=$false
        $form.StartPosition='Manual'
        $area=[Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $form.Location=New-Object Drawing.Point(($area.Right-$form.Width-22),($area.Bottom-$form.Height-22))
        $form.BackColor=[Drawing.Color]::White
        $form.Font=New-Object Drawing.Font('Microsoft YaHei UI',10)
        function New-TransferLabel([int]$X,[int]$Y,[int]$W,[int]$H,[string]$Text) {
            $label=New-Object Windows.Forms.Label
            $label.SetBounds($X,$Y,$W,$H)
            $label.Text=$Text
            $label.ForeColor=[Drawing.Color]::FromArgb(33,49,69)
            $label.TextAlign='MiddleLeft'
            $form.Controls.Add($label)
            $label
        }
        $heading=New-TransferLabel 20 13 280 35 '正在读取本机传输进度'
        $heading.Font=New-Object Drawing.Font('Microsoft YaHei UI',12,[Drawing.FontStyle]::Bold)
        $pct=New-TransferLabel 300 11 150 37 ''
        $pct.TextAlign='MiddleRight'
        $pct.Font=New-Object Drawing.Font('Segoe UI',17,[Drawing.FontStyle]::Bold)
        $pct.ForeColor=[Drawing.Color]::FromArgb(12,111,109)
        $bar=New-Object Windows.Forms.ProgressBar
        $bar.SetBounds(23,60,426,14)
        $bar.Maximum=1000
        $form.Controls.Add($bar)
        $volume=New-TransferLabel 20 82 435 26 ''
        $speed=New-TransferLabel 20 111 435 27 ''
        $tip=New-TransferLabel 20 157 440 30 '估算值。关闭此窗口不影响上传，请保留原 PowerShell 窗口。'
        $tip.ForeColor=[Drawing.Color]::FromArgb(95,108,124)
        $tip.Font=New-Object Drawing.Font('Microsoft YaHei UI',9)
        $sw=[Diagnostics.Stopwatch]::StartNew()
        $prevBytes=0L
        $form.Show()
        $form.TopMost=$true
        $form.TopMost=$false
        $next=0.0
        $recent=[Collections.Generic.Queue[object]]::new()
        $lastMove=0.0

        while ($form.Visible) {
            [Windows.Forms.Application]::DoEvents()
            if(!$form.Visible){break}
            if($State.Done -or $proc.HasExited) {
                $rc=if($State.Done){$State.ExitCode}else{$proc.ExitCode}
                if ($rc -eq 0) {
                    $heading.Text='上传完成'
                    $pct.Text='100%'
                    $bar.Value=1000
                    $volume.Text=('已完成 {0} 个视频，共 {1:N1} MiB' -f $Sizes.Count,($total/1MB))
                    $speed.Text='SFTP 已确认本批传输成功。'
                    $tip.Text='本窗口即将关闭，结果也会显示在原窗口。'
                } else {
                    $heading.Text='上传已停止'
                    $speed.Text='请查看原 PowerShell 窗口中的错误。'
                    $tip.Text='未确认上传完成，退出码 '+$rc
                }
                $form.Refresh()

                $until=$sw.Elapsed.TotalSeconds+1.6
                while($form.Visible -and $sw.Elapsed.TotalSeconds -lt $until) {
                    [Windows.Forms.Application]::DoEvents()
                    [Threading.Thread]::Sleep(60)
                }
                break
            }
            if($sw.Elapsed.TotalSeconds -ge $next) {
                try { $bytes=Read-UploadCount $TransferPID }
                catch { if($proc.HasExited){continue}; throw }
                $now=$sw.Elapsed.TotalSeconds
                $next=$now+0.92
                if($bytes -gt $prevBytes){ $lastMove=$now }
                $prevBytes=$bytes
                $recent.Enqueue(@($now,$bytes))
                while($recent.Count -gt 9){ $null=$recent.Dequeue() }
                $first=$recent.Peek()
                if($recent.Count -gt 1){
                    $rate=($bytes-$first[1])/($now-$first[0])
                    if($now-$lastMove -gt 6) { $speed.Text='等待传输继续，已停留 '+[int]($now-$lastMove)+' 秒' }
                    elseif($rate -gt 1024){
                        $left=[timespan]::FromSeconds([math]::Max(0.0,($total-$bytes)/$rate))
                        $speed.Text=('{0:N2} MiB/s      预计剩余 {1:00}:{2:00}:{3:00}' -f ($rate/1MB),[math]::Floor($left.TotalHours),$left.Minutes,$left.Seconds)
                    }else{ $speed.Text='等待传输继续…' }
                }else{ $speed.Text='正在计算速度…' }
                $permil=[int][math]::Min(999.0,[math]::Floor(1000.0*$bytes/$total))
                $pct.Text=('{0:N1}%' -f ($permil/10))
                $bar.Value=$permil
                $num=1
                $offset=0L
                while($num -lt $Sizes.Count -and $bytes -ge $offset+$Sizes[$num-1]){$offset+=$Sizes[$num-1];$num++}
                $heading.Text="正在上传第 $num / $($Sizes.Count) 个视频"
                $volume.Text=('累计发送约 {0:N1} / {1:N1} MiB' -f ([math]::Min([double]$bytes,[double]$total)/1MB),($total/1MB))
                if($permil -ge 999){$speed.Text='正在等待服务器确认…'}



            }
            [Threading.Thread]::Sleep(70)
        }
    } catch {
        if(!$State.Done -and (!$proc -or !$proc.HasExited)){$State.DisplayError=$_.Exception.Message}
    } finally {
        if($form){$form.Dispose()}
        if($proc){$proc.Dispose()}
    }
}

function Send-VideoBatch {
    param([string] $Sftp, $Connection, $Plan)

    $batch = [IO.Path]::GetTempFileName()
    $state = [hashtable]::Synchronized(@{ Done = $false; ExitCode = -1 })
    $watch = $space = $async = $null
    $entered = $creating = $sending = $false
    try {
        [IO.File]::WriteAllLines($batch, $Plan.Commands, [Text.UTF8Encoding]::new($false))
        $options = @(Get-VideoSftpOptions $Connection $batch)
        Write-Host "上传目标 $($Connection.Server)  $($Plan.Destination)" -ForegroundColor Cyan
        try {
            $space = [runspacefactory]::CreateRunspace()
            $space.ApartmentState = 'STA'
            $space.ThreadOptions = 'ReuseThread'
            $space.Open()
            $watch = [powershell]::Create()
            $watch.Runspace = $space
            $body = (Get-Command Show-VideoUploadProgress -CommandType Function).Definition
            $null = $watch.AddScript($body).AddArgument($PID).AddArgument($batch).AddArgument($Plan.Sizes).AddArgument($state)
            $async = $watch.BeginInvoke()
        } catch {
            Write-Warning '无法启动进度窗口，上传仍会继续。'
        }

        # In batch mode OpenSSH echoes each command before running it and stops on error.
        # A missing root is the only error for which a different directory may be tried.
        & $Sftp @options | ForEach-Object {
            if ($_ -match '^sftp>\s+cd\s') { $entered = $true }
            if ($_ -match '^sftp>\s+mkdir\s') { $creating = $true }
            if ($_ -match '^sftp>\s+put\s') { $sending = $true }
            Write-Host $_
        }
        $state.ExitCode = $LASTEXITCODE
        if ($state.ExitCode -eq 0) { return $true }
        if ($sending) {
            throw "传输中断。请检查 $($Plan.Destination)，已完成的文件保留，未完成的文件以 .part 结尾。"
        }
        if ($creating) { throw '创建或进入新文件夹失败。请确认账号有写入权限及服务器有可用空间。' }
        if (!$entered -or $state.ExitCode -eq 255) { throw '连接中断或认证失败，请核对上面的 OpenSSH 提示。' }
        return $false
    } finally {
        $state.Done = $true
        if ($async) {
            try {
                if ($async.AsyncWaitHandle.WaitOne(3500)) { $null = $watch.EndInvoke($async) }
                else { $watch.Stop() }
            } catch { $state.DisplayError = $_.Exception.Message }
        }
        if ($watch) { $watch.Dispose() }
        if ($space) { $space.Dispose() }
        if ($state.DisplayError) { Write-Warning "未能持续显示进度。$($state.DisplayError)" }
        Remove-Item -LiteralPath $batch -ErrorAction SilentlyContinue
    }
}

function Start-VideoUpload {
    param([string] $Directory)
    $sftp = Join-Path $env:WINDIR 'System32\OpenSSH\sftp.exe'
    if (![IO.File]::Exists($sftp)) { throw '请先在 Windows 可选功能中安装 OpenSSH 客户端。' }

    Write-Host '请粘贴 SSH 登录命令，例如 ssh -i $env:USERPROFILE\.ssh\id_ed25519 -p 22 ubuntu@192.0.2.10'
    do {
        $line = Read-Host 'SSH 命令（留空取消）'
        if ([string]::IsNullOrWhiteSpace($line)) { return }
        $connection = $null
        try {
            $parsed = ConvertFrom-VideoSshCommand $line
            if ($parsed.Key -and ![IO.File]::Exists($parsed.Key)) {
                throw "未找到密钥文件 $($parsed.Key)，请检查 -i 后面的路径。"
            }
            $connection = $parsed
        } catch { Write-Warning $_.Exception.Message }
    } until ($connection)

    Add-Type -AssemblyName System.Windows.Forms
    $picker = New-Object System.Windows.Forms.OpenFileDialog
    $picker.Title = "选择后上传到 $($connection.Server)  端口 $($connection.Port)（可多选）"
    $picker.Filter = '视频|*.mp4;*.mkv;*.mts;*.m2ts;*.ts;*.mov;*.avi;*.wmv;*.flv;*.m4v;*.webm;*.mpg;*.mpeg;*.rmvb;*.3gp;*.vob;*.mxf;*.asf;*.ogv;*.f4v;*.divx;*.3g2;*.m1v;*.m2v;*.rm'
    $picker.Multiselect = $true
    $picker.RestoreDirectory = $true
    try {
        if ($picker.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { return }
        $paths = @($picker.FileNames)
    } finally { $picker.Dispose() }
    if (!$paths.Count) { return }

    $folder = 'upload_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '_' + [guid]::NewGuid().ToString('N').Substring(0,8)
    $roots = @('/opt/cloud-video/data/media', '/data/cloud/media')
    if ($Directory) { $roots = @($Directory.TrimEnd('/')) }
    Write-Host "已选 $($paths.Count) 个视频。首次连接请核对主机指纹，密码或私钥口令只在 OpenSSH 提示中输入。"
    foreach ($root in $roots) {
        $plan = Get-VideoUploadPlan $paths $root $folder
        if (Send-VideoBatch $sftp $connection $plan) {
            Write-Host "上传成功！共 $($paths.Count) 个视频，服务器目录 $($plan.Destination)" -ForegroundColor Green
            return
        }
        Write-Warning "无法进入 $root，尚未发送文件。"
        if ($root -ne $roots[-1]) { Write-Host '正在尝试另一种部署目录，OpenSSH 可能再次询问口令。' }
    }
    throw '没有找到可进入的媒体目录。请核对服务器上 Jellyfin 的挂载路径，用 -MediaPath 指定实际目录。'
}

if ($LibraryOnly) { return }
if ($SaveCopy) {
    # Only the source is saved. Connection details are collected after saving.
    $source = $MyInvocation.MyCommand.Definition
    if ($MyInvocation.MyCommand.Path) { $source = [IO.File]::ReadAllText($MyInvocation.MyCommand.Path) }
    $bytes = [Text.Encoding]::UTF8.GetBytes($source)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $tag = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').Substring(0,12) }
    finally { $sha.Dispose() }
    $local = Join-Path $env:LOCALAPPDATA 'DouyinUpload'
    if ([IO.Directory]::Exists('D:\') -and [IO.DriveInfo]::new('D').DriveType -eq 'Fixed') {
        $local = 'D:\DouyinUpload'
    }
    try {
        $null = [IO.Directory]::CreateDirectory($local)
        $copy = Join-Path $local "Upload-Video-$tag.ps1"
        if (![IO.File]::Exists($copy)) {
            $stream = [IO.File]::Open($copy, 'CreateNew', 'Write', 'None')
            try {
                $bom = [Text.Encoding]::UTF8.GetPreamble()
                $stream.Write($bom,0,$bom.Length)
                $stream.Write($bytes,0,$bytes.Length)
            } finally { $stream.Dispose() }
        }
        if ([IO.File]::ReadAllText($copy) -cne $source) { throw '文件已被更改，请先移走旧文件。' }
        Write-Host "脚本已保存在 $copy" -ForegroundColor Cyan
    } catch {
        Write-Warning "无法保存本地副本，本次仍可运行。$($_.Exception.Message)"
    }
}
Start-VideoUpload $MediaPath
