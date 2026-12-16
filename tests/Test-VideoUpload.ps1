# Offline checks. No private keys or SSH connections are used.
$ErrorActionPreference = 'Stop'
$source = Join-Path (Split-Path $PSScriptRoot) 'Upload-Video.ps1'
. $source -LibraryOnly

function Assert-VideoTest($Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

$first = ConvertFrom-VideoSshCommand 'ssh -i $env:USERPROFILE\\.ssh\id_example -p 22 root@192.0.2.10'
Assert-VideoTest ($first.Server -eq 'root@192.0.2.10') 'Incorrect server'
Assert-VideoTest ($first.Key -eq (Join-Path $env:USERPROFILE '.ssh\id_example')) 'USERPROFILE expansion'
$second = ConvertFrom-VideoSshCommand 'ssh -p 2200 -i "D:\key folder\id example" ubuntu@media.example.org'
Assert-VideoTest ($second.Key -eq 'D:\key folder\id example') 'Quoted path'
Assert-VideoTest ($second.Port -eq '2200') 'Non-standard port'
Assert-VideoTest ($second.Server -eq 'ubuntu@media.example.org') 'Second server'
$argsForSftp = @(Get-VideoSftpOptions $second 'test.tmp')
Assert-VideoTest ($argsForSftp[0] -ceq '-P' -and $argsForSftp[1] -eq '2200') 'SFTP port'
Assert-VideoTest ($argsForSftp[-1] -eq $second.Server -and $argsForSftp -contains $second.Key) 'SFTP target'
$plain = ConvertFrom-VideoSshCommand 'alice@198.51.100.2'
Assert-VideoTest ($plain.Port -eq '22' -and !$plain.Key) 'Optional identity and port'
Assert-VideoTest (@(Get-VideoSftpOptions $plain 'test.tmp') -notcontains '-i') 'Unexpected identity'
$homeKey = ConvertFrom-VideoSshCommand 'ssh.exe -p2222 -i ~/.ssh/id_example user@example.org'
Assert-VideoTest ($homeKey.Key -eq $first.Key -and $homeKey.Port -eq '2222') 'Home alias'
foreach ($bad in @(
    'ssh -i', 'ssh alice@example.org pwd', 'ssh -p 0 a@example.org',
    'ssh -p 65536 a@example.org', 'ssh -p 22 -p 23 a@example.org',
    'ssh -o foo a@example.org', 'ssh a@example.org; echo test',
    'ssh a@example.org b@example.org', 'ssh -i "unfinished',
    'ssh -i $(foo) a@example.org', 'ssh -i \\server\path a@example.org'
)) {
    $rejected = $false
    try { $null = ConvertFrom-VideoSshCommand $bad } catch { $rejected = $true }
    Assert-VideoTest $rejected "Unexpected command accepted: $bad"
}

$dir = Join-Path ([IO.Path]::GetTempPath()) ('video-upload-test-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($dir)
$file = Join-Path $dir '测试 [01] clip.mts'
try {
    [IO.File]::WriteAllText($file,'sample')
    $plan = Get-VideoUploadPlan @($file) '/opt/cloud-video/data/media' 'upload_test'
    Assert-VideoTest ($plan.Commands[1] -eq 'cd "/opt/cloud-video/data/media"') 'Wrong directory'
    Assert-VideoTest ($plan.Commands[4].EndsWith(' "1.part"')) 'Temporary file missing'
    Assert-VideoTest ($plan.Commands[5] -eq 'rename "1.part" "./测试 [01] clip.mts"') 'Rename target'
    Assert-VideoTest ($plan.Sizes[0] -eq 6) 'Incorrect file size'
    $rejected = $false
    try { $null = Get-VideoUploadPlan @($file, $file) '/data/cloud/media' 'upload_test' }
    catch { $rejected = $true }
    Assert-VideoTest $rejected 'Duplicate was accepted'
} finally {
    if ([IO.File]::Exists($file)) { Remove-Item -LiteralPath $file }
    if (![IO.Directory]::GetFileSystemEntries($dir).Length) { Remove-Item -LiteralPath $dir }
}
Write-Host 'Video upload offline checks passed.'
