#Requires -Version 5.1
param(
 [ValidateSet('Help','ListWindows','Status','Online','Offline','Check','Setup','SetMode','Configure','Start','UndoSetup')][string]$Action='Status',
 [string]$WindowsName, [ValidateSet('Snapshot','Persistent')][string]$Mode,
 [int]$Disk=-1, [int]$Part=-1, [string]$Iso,
 [string]$Root="$PSScriptRoot\vm-data", [ValidateRange(512,1048576)][int]$Memory=4096,
 [ValidateRange(1,256)][int]$Cpu=1, [ValidateSet('host','max')][string]$CpuModel='host',
 [switch]$Detailed, [switch]$Yes, [string]$SwtpmPath, [switch]$WithoutTpm,
 [ValidateRange(1,256)][int]$VRam=128, [ValidateSet("On","Off")][string]$Acceleration3D="Off",
 [ValidateSet("On","Off")][string]$HostIOCache="On", [ValidateSet("Default","None","Minimal","HyperV","KVM","Legacy")][string]$ParavirtProvider="HyperV",
 [ValidateSet("On","Off")][string]$NonRotational
)
$ErrorActionPreference='Stop'
$specified=@{}; foreach($k in $PSBoundParameters.Keys){$specified[$k]=$true}
$Root=[IO.Path]::GetFullPath($Root)
if($Action -eq 'Help') {
 Write-Host @'
VM-QEMU - Boot an existing Windows partition using QEMU + WHPX.
Usage: .\vm.ps1 [-Action <action>] [options]

ACTIONS
  Help         Show this help (administrator rights not required).
  ListWindows  List BCD Windows entries and registration status.
  Status       Show registered profiles; optionally filter by -WindowsName.
               This is the default action.
  Check        Check a profile or an unregistered BCD entry. Requires -WindowsName.
  Setup        Register a BCD Windows entry, create dedicated EFI storage,
               guide native shutdown and WinPE setup, and test guest boot.
  Start        Boot a ready profile; wait until guest shutdown.
               Optional -Mode overrides the saved mode and saves it on success.
  SetMode      Save -Mode for a ready, stopped profile. Requires -Mode.
  Configure    Update explicitly supplied settings of a stopped profile;
               validate CPU/graphics initialization before saving.
  Online       Bring the registered target partition online.
  Offline      Take the registered target partition offline.
  UndoSetup    Restore the original partition online/offline state and archive
               the profile under <Root>\_undo. Native hibernation settings
               are not restored automatically. Persistent writes are not undone.

TARGET AND GENERAL OPTIONS
  -WindowsName <name>  BCD description for Setup/Check; registered name for
                       other target actions. Setup and target actions prompt
                       for selection when omitted, except Check requires a name.
                       Status lists all profiles when omitted.
  -Root <path>         Profile directory (default: $PSScriptRoot\vm-data).
  -Detailed            Include BCD identifiers in ListWindows.
  -Yes                 Skip typed confirmations, not manual setup steps or checks.

SETUP OPTIONS
  -Disk <number>       Verify BCD disk number (default: -1, no explicit check).
  -Part <number>       Verify BCD partition number (default: -1, no explicit check).
  -Iso <path>          Windows installation ISO; prompt if omitted.
  -Mode Snapshot|Persistent  Default: Snapshot. Also used by Start and SetMode.
  -WithoutTpm          Disable TPM (default behavior).
  -WithoutTpm:$false   Enable TPM and auto-detect swtpm.exe.
  -SwtpmPath <path>    Enable TPM with the specified swtpm executable.
                       Conflicts with -WithoutTpm. Requires a compatible QEMU
                       TPM emulator backend and swtpm socket implementation.
                       TPM availability and operation are build-dependent.

SETUP / CONFIGURE OPTIONS (defaults apply to new profiles only)
  -Cpu <1..256>        Virtual CPUs (default: 1).
  -Memory <512..1048576>  Guest RAM in MB (default: 4096).
  -CpuModel host|max   CPU model (default: host).
  -VRam <1..256>       VGA memory in MB (default: 128; applies to standard VGA).
  -Acceleration3D On|Off  virtio-vga-gl with GTK/OpenGL when On (default: Off).
                       Requires compatible QEMU graphics support and guest drivers.
  -HostIOCache On|Off  Guest data-drive cache: writeback/none (default: On).
  -NonRotational On|Off  On requests rotation_rate=1 for the target disk;
                       Off or omitted leaves QEMU's default rotation setting.
  -ParavirtProvider HyperV|Default|None  Default: HyperV.
                       HyperV adds hv-relaxed,hv-vapic,hv-spinlocks=0x1fff.
                       Default and None add no explicit enlightenment flags.
                       Minimal, KVM and Legacy are rejected by this backend.

DISK MODES
  Snapshot    Read the physical target through a temporary QCOW2 overlay;
              discard session changes, including copied EFI/UEFI/TPM state,
              on normal cleanup. Target must be offline before Start.
  Persistent  Write directly to the physical target; lock/dismount its volume
              during use. Fully shut down native Windows before starting.
              The target is taken offline after guest cleanup in either mode.

REQUIREMENTS
  Windows PowerShell 5.1 or later; administrator rights except for Help.
  Check, Setup, Start, SetMode and Configure initialize QEMU and require
  qemu-system-x86_64.exe, qemu-img.exe, enabled WHPX, a running hypervisor,
  and EDK2 firmware (edk2-x86_64-code.fd and edk2-i386-vars.fd).
  Setup requires a Windows ISO and manual native shutdown/WinPE operations.
  CPU and graphics options depend on the installed QEMU/WHPX capabilities.

EXAMPLES
  .\vm.ps1 -Action ListWindows -Detailed
  .\vm.ps1 -Action Setup -WindowsName "Windows 11 Sub" -Cpu 8 -Memory 16384
  .\vm.ps1 -Action Start -WindowsName "Windows 11 Sub"
  .\vm.ps1 -Action Configure -WindowsName "Windows 11 Sub" -ParavirtProvider HyperV
  .\vm.ps1 -Action SetMode -WindowsName "Windows 11 Sub" -Mode Persistent
  .\vm.ps1 -Action UndoSetup -WindowsName "Windows 11 Sub"
'@
 return
}

if($WithoutTpm -and $Action -ne 'Setup'){throw '-WithoutTpm is only valid for Setup.'}
foreach($k in 'Cpu','Memory','CpuModel','VRam','Acceleration3D','HostIOCache','ParavirtProvider','NonRotational'){if($specified[$k] -and $Action -notin 'Setup','Configure'){throw "-$k is only valid for Setup or Configure."}}
function Test-Admin { ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
if (-not (Test-Admin)) { throw '管理者 PowerShell で実行してください。' }

if (-not ('Vol' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Vol {
    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    public static extern IntPtr CreateFile(string n, uint a, uint s, IntPtr sa, uint d, uint f, IntPtr t);
    [DllImport("kernel32.dll", SetLastError=true)]
    public static extern bool DeviceIoControl(IntPtr h, uint c, IntPtr i, uint il, IntPtr o, uint ol, out uint r, IntPtr ov);
    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr h);
}
'@
}

function Confirm-Yes($msg, $word = 'YES') {
    if ($Yes) { return }
    if ((Read-Host "$msg  続けるには $word と入力") -ne $word) { throw '中止しました。' }
}

function Guide($lines) {
    Write-Host "`n===== 手作業が必要です =====" -ForegroundColor Yellow
    $lines | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
    Read-Host "`n完了したら Enter" | Out-Null
}

function Get-Profs {
    if (-not (Test-Path $Root)) { return }
    Get-ChildItem $Root -Directory | Where-Object Name -ne '_undo' | ForEach-Object {
        $f = "$($_.FullName)\profile.json"
        if (Test-Path -LiteralPath $f) { $profile=Get-Content -LiteralPath $f -Raw | ConvertFrom-Json; if($profile.Backend -eq "QEMU"){ $profile } }
    }
}

function Save-Prof($p) {
    $file=Join-Path (Join-Path $Root $p.Name) 'profile.json'
    $tmp=$file+'.'+[guid]::NewGuid()+'.tmp'
    try {
        $p | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding UTF8
        if([IO.File]::Exists($file)){[IO.File]::Replace($tmp,$file,($tmp+'.bak')); Remove-Item -LiteralPath ($tmp+'.bak') -Force}else{[IO.File]::Move($tmp,$file)}
    } finally {if(Test-Path -LiteralPath $tmp){Remove-Item -LiteralPath $tmp -Force}}
}

function Assert-Identity($p) {
    $disk = Get-Disk -Number $p.Disk
    $part = Get-Partition -DiskNumber $p.Disk -PartitionNumber $p.Part
    if (-not $p.DiskId -or -not $p.PartId -or
        $disk.UniqueId -ne $p.DiskId -or $part.Guid -ne $p.PartId -or
        $part.Offset -ne $p.Offset -or $part.Size -ne $p.Size) {
        throw '対象の識別情報が一致しません。旧形式の登録も自動移行しません。'
    }
    if ($part.IsBoot -or $part.IsSystem -or "$($part.DriveLetter)" -eq $env:SystemDrive[0]) {
        throw 'ホストの起動・システム区画は操作できません。'
    }
}

function Get-Target {
    $ps = @(Get-Profs)
    if (-not $ps) { throw '登録済みの Windows がありません。Setup を先に実行してください。' }
    $n = $WindowsName
    if (-not $n) {
        for ($i = 0; $i -lt $ps.Count; $i++) { Write-Host ('  [{0}] {1}' -f ($i + 1), $ps[$i].Name) }
        $index = [int](Read-Host '番号を選択'); if ($index -lt 1 -or $index -gt $ps.Count) { throw 'Invalid selection.' }; $n = $ps[$index - 1].Name
    }
    $p = $ps | Where-Object Name -eq $n
    if (-not $p) { throw "未登録: $n （ListWindows で確認）" }
    Assert-Identity $p
    $p
}

function Set-TargetOffline($p, [bool]$offline) {
    Set-Partition -DiskNumber $p.Disk -PartitionNumber $p.Part -IsOffline $offline
}

function Get-PartOffline($p) {
    try { (Get-Partition -DiskNumber $p.Disk -PartitionNumber $p.Part).IsOffline } catch { $null }
}

function Get-PartText($p) {
    switch (Get-PartOffline $p) { $true { 'Offline' } $false { 'Online' } default { '不明' } }
}

function Assert-Stopped($p) {
    if ((Get-VmState $p.VM) -notin 'poweroff', 'aborted') { throw 'VM が起動中または保存状態です。ゲストを完全にシャットダウンしてください。' }
}

function Assert-Ready($p) {
    if (-not $p.Ready) { throw "$($p.Name) は Setup が未完了です。UndoSetup で退避してから Setup をやり直してください。" }
}

function Get-BcdWindows {
    if (-not ('BcdVolumeNames' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class BcdVolumeNames {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    public static extern uint QueryDosDevice(string name, StringBuilder target, int capacity);
}
'@
    }
    $parts = @(Get-Partition)
    $volumeMap = @{}
    foreach ($part in $parts) {
        $paths = @($part.AccessPaths)
        if ($part.DriveLetter) { $paths += "$($part.DriveLetter):" }
        foreach ($path in $paths) {
            if (-not $path) { continue }
            $key = $path.TrimEnd('\')
            if ($key.StartsWith('\\?\')) { $key = $key.Substring(4) }
            if ($key -notmatch '^(Volume\{[^}]+\}|[A-Za-z]:)$') { continue }
            $buffer = New-Object System.Text.StringBuilder 32768
            if ([BcdVolumeNames]::QueryDosDevice($key, $buffer, $buffer.Capacity)) {
                $volumeMap[$buffer.ToString().Split([char]0)[0]] = $part
            }
            $volumeMap[$key] = $part
        }
    }
    $manager = [wmi]'\\.\root\WMI:BcdObject.Id="{9dea862c-5cdd-4e70-acc1-f32b344d4795}",StoreFilePath=""'
    $order = $manager.GetElement([uint32]0x24000001)
    if (-not $order.ReturnValue) { throw 'Windows Boot Manager の表示順を取得できません。' }
    $currentText = & bcdedit.exe /enum '{current}' /v 2>$null
    $currentId = $null
    if ($LASTEXITCODE -eq 0) {
        $match = [regex]::Match(($currentText -join "`n"), '\{[0-9a-fA-F-]{36}\}')
        if ($match.Success) { $currentId = $match.Value }
    }
    foreach ($id in $order.Element.Ids) {
        $entry = [wmi]('\\.\root\WMI:BcdObject.Id="{0}",StoreFilePath=""' -f $id)
        if ($entry.Type -ne [uint32]0x10200003) { continue }
        $description = $entry.GetElement([uint32]0x12000004)
        if (-not $description.ReturnValue) { throw "BCD エントリの名前を取得できません: $id" }
        $name = $description.Element.String
        $part = $null
        $device = $entry.GetElement([uint32]0x21000001)
        if ($device.ReturnValue) {
            $path = [string]$device.Element.Device.Path
            $path = $path.TrimEnd('\')
            if ($path.StartsWith('\\?\')) { $path = $path.Substring(4) }
            if ($volumeMap.ContainsKey($path)) { $part = $volumeMap[$path] }
        }
        [pscustomobject]@{ Name = $name; Identifier = $id; Partition = $part; IsCurrent = [bool]($currentId -and $id -eq $currentId) }
    }
}

function Show-List {
    $profiles = @(Get-Profs)
    $rows = foreach ($entry in Get-BcdWindows) {
        $name = $entry.Name
        if ($WindowsName -and $name -ne $WindowsName) { continue }
        $id = $entry.Identifier
        $part = $entry.Partition
        $regs = @()
        $setup = 'Unknown'; $mode = '-'; $state = 'Unknown'; $partitionState = 'Unknown'
        if ($part) {
            $disk = Get-Disk -Number $part.DiskNumber
            $partitionState = if ($part.IsOffline -eq $true -or $disk.IsOffline -eq $true) { 'Offline' } elseif ($part.IsOffline -eq $false -and $disk.IsOffline -eq $false) { 'Online' } else { 'Unknown' }
            $regs = @($profiles | Where-Object { $_.DiskId -and $_.PartId -and $_.DiskId -eq $disk.UniqueId -and $_.PartId -eq $part.Guid -and $_.Offset -eq $part.Offset -and $_.Size -eq $part.Size })
            if ($regs.Count -eq 0) { $setup = 'Unregistered'; $state = '-' }
            elseif ($regs.Count -eq 1) {
                $reg = $regs[0]
                $setup = if ($reg.Ready) { 'Ready' } else { 'Incomplete' }
                $mode = $reg.Mode
                $state = Get-VmState $reg.VM
            }
        } elseif ($profiles.Count -eq 0) { $setup = 'Unregistered'; $state = '-' }
        $mark = if (($entry.IsCurrent) -or $state -in 'running', 'paused') { '*' } else { ' ' }
        $row = [ordered]@{ Name = "$mark $name"; Setup = $setup; Mode = $mode; Partition = $partitionState }
        if ($Detailed) { $row['Identifier'] = $id }
        [pscustomobject]$row
    }
    $rows | Format-Table -AutoSize
}

function Find-Exe($name) {
    $c=Get-Command $name -ErrorAction SilentlyContinue
    if($c){return $c.Source}
    $path=Join-Path "$env:ProgramFiles\qemu" $name
    if(Test-Path -LiteralPath $path){return $path}
    throw 'QEMU is missing. Run: winget install --id SoftwareFreedomConservancy.QEMU -e'
}
function Invoke-QmpProbe([string[]]$Arguments) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Qemu
    $psi.Arguments = ($Arguments -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $started = $false
    $stderr = $null
    try {
        [void]$proc.Start()
        $started = $true
        $stderr = $proc.StandardError.ReadToEndAsync()
        foreach ($stage in 'greeting','capabilities','quit') {
            if ($stage -ne 'greeting') {
                $command = if ($stage -eq 'capabilities') { 'qmp_capabilities' } else { 'quit' }
                $proc.StandardInput.WriteLine(('{"execute":"'+$command+'"}'))
                $proc.StandardInput.Flush()
            }
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            do {
                $remaining = [int][Math]::Max(0,($deadline-[DateTime]::UtcNow).TotalMilliseconds)
                $read = $proc.StandardOutput.ReadLineAsync()
                if (-not $read.Wait($remaining)) { throw "QEMU QMP timeout: $stage" }
                $line = $read.Result
                if ($null -eq $line) { throw "QEMU exited before QMP $stage" }
                $msg = $line | ConvertFrom-Json
                if ($msg.PSObject.Properties['error']) { throw "QMP error: $line" }
                $expected = if ($stage -eq 'greeting') { 'QMP' } else { 'return' }
            } until ($msg.PSObject.Properties[$expected])
        }
        if (-not $proc.WaitForExit(10000)) { throw 'QEMU probe did not exit.' }
        if ($proc.ExitCode -ne 0) { throw "QEMU probe exit code: $($proc.ExitCode)" }
    } finally {
        if ($started -and -not $proc.HasExited) { $proc.Kill(); [void]$proc.WaitForExit(5000) }
        if ($stderr -and $stderr.IsCompleted) { if ($stderr.Result) { Write-Host $stderr.Result.TrimEnd() } }
        $proc.Dispose()
    }
}
function Initialize-Qemu {
    $script:Qemu=Find-Exe 'qemu-system-x86_64.exe'
    $script:Img=Find-Exe 'qemu-img.exe'
    if((Get-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform).State -ne 'Enabled'){
        throw 'WHPX is not enabled. Run: Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All ; then restart Windows.'
    }
    if(-not (Get-CimInstance Win32_ComputerSystem).HypervisorPresent){throw 'Windows hypervisor is not running. Check hypervisorlaunchtype and restart Windows.'}
    if(-not ((& $Qemu -accel help) -match '^whpx\s*$')){throw 'This QEMU build does not support WHPX.'}
    $script:Firmware=Get-ChildItem (Split-Path $Qemu) -Recurse -File | Where-Object Name -eq 'edk2-x86_64-code.fd' | Select-Object -First 1
    $script:Vars=Get-ChildItem (Split-Path $Qemu) -Recurse -File | Where-Object Name -eq 'edk2-i386-vars.fd' | Select-Object -First 1
    if(-not $Firmware -or -not $Vars){throw 'UEFI firmware files missing. Install a complete QEMU distribution with EDK2.'}
    # QMP initialization test: no disk is attached.
    Invoke-QmpProbe @('-accel','whpx','-machine','q35','-cpu',$CpuModel,'-smp','1','-m','512','-nodefaults','-display','none','-monitor','none','-qmp','stdio','-S')
    Write-Host '[OK] WHPX initialization'
}
function Get-FeatureArgs($p){
    $cpuArg=$p.CpuModel
    switch($p.ParavirtProvider){
        'HyperV' {$cpuArg+=',hv-relaxed,hv-vapic,hv-spinlocks=0x1fff'}
        {$_ -in 'Default','None'} {}
        default {throw "Paravirtualization provider $($p.ParavirtProvider) has no equivalent supported by this WHPX backend. Use Default or HyperV."}
    }
    $a=@('-cpu',$cpuArg)
    if($p.Acceleration3D -eq 'On'){$a+=@('-vga','none','-device','virtio-vga-gl','-display','gtk,gl=on')}
    else{$a+=@('-vga','none','-device',"VGA,vgamem_mb=$($p.VRam)")}
    $a
}
function Assert-Features($p){
    $a=@('-accel','whpx','-machine','q35','-smp',"$($p.Cpu)",'-m','512','-nodefaults','-monitor','none','-qmp','stdio','-S')
    $a+=@(Get-FeatureArgs $p)
    if($p.Acceleration3D -ne 'On'){$a+=@('-display','none')}
    Invoke-QmpProbe $a
    Write-Host '[OK] CPU and graphics initialization'
}
function Resolve-Tpm($path){
    if(-not $path){$cmd=Get-Command swtpm.exe -ErrorAction SilentlyContinue;if($cmd){$path=$cmd.Source}}
    if(-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)){throw 'TPM 2.0 backend missing. Install a Windows-compatible swtpm build and specify -SwtpmPath with its executable path. No disk changes have been made by this preflight.'}
    $path=(Resolve-Path -LiteralPath $path).Path
    $help=& $path socket --help 2>&1 | Out-String
    if($help -notmatch 'tpm2' -or $help -notmatch 'ctrl'){throw 'swtpm does not expose the required socket/TPM 2.0 interface.'}
    $models=& $Qemu -tpmdev help 2>&1 | Out-String
    if($models -notmatch 'emulator'){throw 'This QEMU build lacks the TPM emulator backend. Install a compatible build.'}
    $path
}
function Start-Tpm($p,$state){
    $exe=Resolve-Tpm $p.SwtpmPath
    $listener=New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback,0)
    $listener.Start(); $port=$listener.LocalEndpoint.Port; $listener.Stop()
    $argsText='socket --tpm2 --tpmstate dir="'+$state+'" --ctrl type=tcp,bindaddr=127.0.0.1,port='+$port+' --flags not-need-init'
    $proc=Start-Process -FilePath $exe -ArgumentList $argsText -PassThru -WindowStyle Hidden
    Start-Sleep -Milliseconds 800
    if($proc.HasExited){throw 'swtpm failed to start.'}
    [pscustomobject]@{Process=$proc;Port=$port}
}
function Invoke-Img { & $Img @args; if($LASTEXITCODE -ne 0){throw "qemu-img failed: $args"} }
function Get-VmState($vm){
    $matches=@(Get-CimInstance Win32_Process -Filter "Name='qemu-system-x86_64.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains("vm-id-$vm") })
    if($matches.Count){'running'}else{'poweroff'}
}
function Assert-NoForeignVM {
    if(Get-Process -Name qemu-system-x86_64 -ErrorAction SilentlyContinue){throw 'Stop QEMU guests before accessing physical partitions.'}
}
function Get-Entry($name){
    $e=@(Get-BcdWindows | Where-Object Name -eq $name)
    if($e.Count -ne 1 -or -not $e[0].Partition -or $e[0].IsCurrent){throw 'BCD target is ambiguous, unresolved, or is the running Windows.'}
    $e[0]
}
# Synthetic GPT metadata. Only the selected partition is mapped to the physical disk.
if (-not ('VmGpt' -as [type])) { Add-Type -TypeDefinition @'
using System;
using System.IO;
public static class VmGpt {
 static void Put(byte[] b,int o,byte[] v){Buffer.BlockCopy(v,0,b,o,v.Length);}
 static uint Crc(byte[] b,int n){uint c=0xffffffff;for(int i=0;i<n;i++){c^=b[i];for(int j=0;j<8;j++)c=(c>>1)^((c&1)!=0?0xedb88320u:0u);}return ~c;}
 static byte[] Header(long here,long other,long last,long table,Guid id,uint crc){byte[] b=new byte[512];Put(b,0,System.Text.Encoding.ASCII.GetBytes("EFI PART"));Put(b,8,BitConverter.GetBytes(0x10000));Put(b,12,BitConverter.GetBytes(92));Put(b,24,BitConverter.GetBytes(here));Put(b,32,BitConverter.GetBytes(other));Put(b,40,BitConverter.GetBytes(34L));Put(b,48,BitConverter.GetBytes(last-33));Put(b,56,id.ToByteArray());Put(b,72,BitConverter.GetBytes(table));Put(b,80,BitConverter.GetBytes(128));Put(b,84,BitConverter.GetBytes(128));Put(b,88,BitConverter.GetBytes(crc));Put(b,16,BitConverter.GetBytes(Crc(b,92)));return b;}
 public static void Create(string prefix,long count,Guid disk,Guid part){long last=2048+count+32;byte[] entries=new byte[16384];Put(entries,0,new Guid("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7").ToByteArray());Put(entries,16,part.ToByteArray());Put(entries,32,BitConverter.GetBytes(2048L));Put(entries,40,BitConverter.GetBytes(2048+count-1));uint crc=Crc(entries,entries.Length);byte[] front=new byte[2048*512];front[450]=0xee;Put(front,454,BitConverter.GetBytes(1u));Put(front,458,BitConverter.GetBytes((uint)Math.Min(last,(long)uint.MaxValue)));front[510]=0x55;front[511]=0xaa;Put(front,512,Header(1,last,last,2,disk,crc));Put(front,1024,entries);byte[] tail=new byte[33*512];Put(tail,0,entries);Put(tail,16384,Header(last,1,last,last-32,disk,crc));File.WriteAllBytes(prefix+"-front.bin",front);File.WriteAllBytes(prefix+"-tail.bin",tail);}
}
'@
}
function Get-MappingLines($p){
    $n=[long]($p.Size/512); $offset=[long]($p.Offset/512); $leaf=[IO.Path]::GetFileName($p.Raw)
    @('version=1','CID=12345678','parentCID=ffffffff','createType="monolithicFlat"',"RW 2048 FLAT `"$leaf-front.bin`" 0", "RW $n FLAT `"\\.\PhysicalDrive$($p.Disk)`" $offset", "RW 33 FLAT `"$leaf-tail.bin`" 0",'ddb.adapterType = "ide"')
}
function New-Mapping($p){
    $disk=Get-Disk -Number $p.Disk
    if($disk.LogicalSectorSize -ne 512 -or $p.Offset % 512 -or $p.Size % 512){throw 'Only 512-byte logical sectors are supported by this mapping.'}
    $n=[long]($p.Size/512); $offset=[long]($p.Offset/512)
    [VmGpt]::Create($p.Raw,[long]$n,[guid]$p.VirtualDiskId,[guid]$p.PartId)
    $leaf=[IO.Path]::GetFileName($p.Raw)
    Get-MappingLines $p | Set-Content -LiteralPath $p.Raw -Encoding Ascii
}
function Assert-Mapping($p){
    $expected=@(Get-MappingLines $p | Where-Object { $_ -match '^RW ' })
    $raw=[IO.File]::ReadAllText($p.Raw).TrimEnd([char[]]@([char]0,[char]13,[char]10,[char]32,[char]9))
    $lines=@($raw -split '\r\n|\n|\r' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
    $extents=@($lines | Where-Object { $_ -match '^(RW|RDONLY|NOACCESS)\b' })
    if($extents.Count -ne $expected.Count){throw 'Raw mapping extent count differs. Refusing disk access.'}
    $pattern='^RW[ \t]+([0-9]+)[ \t]+FLAT[ \t]+"([^"\r\n]+)"[ \t]+([0-9]+)$'
    for($i=0;$i -lt $expected.Count;$i++){
        $e=[regex]::Match($expected[$i],$pattern)
        $a=[regex]::Match($extents[$i],$pattern)
        if(-not $a.Success -or [long]$a.Groups[1].Value -ne [long]$e.Groups[1].Value -or $a.Groups[2].Value -cne $e.Groups[2].Value -or [long]$a.Groups[3].Value -ne [long]$e.Groups[3].Value){throw "Raw mapping extent $($i+1) differs. Expected: $($expected[$i]); actual: $($extents[$i]). Refusing disk access."}
    }
    $types=@($lines | Where-Object { $_ -match '^createType\s*=' })
    $parents=@($lines | Where-Object { $_ -match '^parentCID\s*=' })
    if($types.Count -ne 1 -or $types[0] -cnotmatch '^createType\s*=\s*"monolithicFlat"$' -or $parents.Count -ne 1 -or $parents[0] -notmatch '^parentCID\s*=\s*ffffffff$' -or @($lines | Where-Object { $_ -match '^parentFileNameHint\s*=' }).Count){throw 'Unexpected VMDK type or backing parent. Refusing disk access.'}
    if((Get-Item -LiteralPath "$($p.Raw)-front.bin").Length -ne 1048576 -or (Get-Item -LiteralPath "$($p.Raw)-tail.bin").Length -ne 16896){throw 'Invalid synthetic GPT metadata size.'}
}
function Get-GuestArguments($p, $efi, $varsFile, $overlay, $isoPath, $attach, $persistent, $tpm) {
    $a=@('-name',"vm-id-$($p.VM)",'-accel','whpx','-machine','q35','-smp',"$($p.Cpu)",'-m',"$($p.Memory)",'-drive',"if=pflash,format=raw,readonly=on,file=$($Firmware.FullName.Replace(',', ',,'))",'-drive',"if=pflash,format=raw,file=$($varsFile.Replace(',',',,'))",'-drive',"if=ide,index=0,format=qcow2,file=$($efi.Replace(',',',,'))",'-nic','user,model=e1000e')
    if($attach){$file=if($persistent){$p.Raw}else{$overlay};$fmt=if($persistent){'vmdk'}else{'qcow2'}; $rotation=if($p.NonRotational -eq 'On'){',rotation_rate=1'}else{''}; $a+=@('-drive',"if=none,id=target,format=$fmt,file=$($file.Replace(',',',,'))",'-device',"ide-hd,drive=target,bus=ide.1$rotation")}
    if($isoPath){$a+=@('-cdrom',$isoPath,'-boot','order=d')}else{$a+=@('-boot','order=c')}
    $cache=if($p.HostIOCache -eq 'Off'){'none'}else{'writeback'}
    # Apply caching to guest data drives only.
    for($i=0;$i -lt $a.Count;$i++){if($a[$i] -like 'if=ide,*' -or $a[$i] -like 'if=none,id=target,*'){$a[$i]+=',cache='+$cache}}
    $a+=@(Get-FeatureArgs $p)
    if($tpm){$a+=@('-chardev',"socket,id=chrtpm,host=127.0.0.1,port=$($tpm.Port)",'-tpmdev','emulator,id=tpm0,chardev=chrtpm','-device','tpm-tis,tpmdev=tpm0')}
    $a
}
function Invoke-Guest($p,[string]$isoPath,[bool]$attach,[bool]$persistent){
    Assert-Identity $p; Assert-NoForeignVM
    $h=[IntPtr]::new(-1); $overlay=$null; $tpm=$null; $sessionDir=$null
    Assert-Features $p
    if(-not $p.WithoutTpm){$null=Resolve-Tpm $p.SwtpmPath}
    try {
        $efi=$p.EFI; $varsFile=$p.Vars; $tpmState=$p.TpmState
        if($attach -and -not $persistent -and -not $isoPath){
            $sessionDir=Join-Path (Split-Path $p.Raw) ('session-'+[guid]::NewGuid())
            New-Item -ItemType Directory -Path $sessionDir | Out-Null
            $efi=Join-Path $sessionDir 'efi.qcow2'; $varsFile=Join-Path $sessionDir 'vars.fd'; $tpmState=Join-Path $sessionDir 'tpm'
            Copy-Item -LiteralPath $p.EFI -Destination $efi
            Copy-Item -LiteralPath $p.Vars -Destination $varsFile
            Copy-Item -LiteralPath $p.TpmState -Destination $tpmState -Recurse
        }
        if(-not $p.WithoutTpm){$tpm=Start-Tpm $p $tpmState}
        if($attach){
            Assert-Mapping $p
            if($persistent){
                Confirm-Yes 'Persistent writes directly to the target. Confirm full native shutdown.' 'START'
                Set-TargetOffline $p $false
                Start-Sleep -Seconds 2
                $path=@((Get-Partition -DiskNumber $p.Disk -PartitionNumber $p.Part).AccessPaths | Where-Object {$_ -like '\\?\Volume*'})[0]
                if(-not $path){throw 'Volume path unavailable.'}
                $h=[Vol]::CreateFile($path.TrimEnd('\'),[uint32]3221225472,3,[IntPtr]::Zero,3,0,[IntPtr]::Zero)
                if($h -eq [IntPtr]::new(-1)){throw 'Cannot open target volume.'}
                $r=[uint32]0
                foreach($code in 0x90018,0x90020){if(-not [Vol]::DeviceIoControl($h,$code,[IntPtr]::Zero,0,[IntPtr]::Zero,0,[ref]$r,[IntPtr]::Zero)){throw 'Volume lock/dismount failed.'}}
            }else{
                Set-TargetOffline $p $true
                $overlay=Join-Path (Split-Path $p.Raw) ('session-'+[guid]::NewGuid()+'.qcow2')
                Invoke-Img create -f qcow2 -F vmdk -b $p.Raw $overlay
            }
        }
        $a = @(Get-GuestArguments $p $efi $varsFile $overlay $isoPath $attach $persistent $tpm)
        Write-Host 'Keep this PowerShell window open until the guest shuts down.'
        & $Qemu @a
        if($LASTEXITCODE -ne 0){throw "QEMU exited with code $LASTEXITCODE"}
    }finally{
        if((Get-VmState $p.VM) -ne 'poweroff'){throw 'Guest still running; do not change partition state. Manual recovery required.'}
        if($tpm -and -not $tpm.Process.HasExited){Stop-Process -Id $tpm.Process.Id -ErrorAction SilentlyContinue; $tpm.Process.WaitForExit()}
        if($h -ne [IntPtr]::new(-1)){[void][Vol]::CloseHandle($h)}
        Assert-Identity $p
        if($attach){Set-TargetOffline $p $true}
        if($overlay -and (Test-Path -LiteralPath $overlay)){Remove-Item -LiteralPath $overlay}
        if($sessionDir -and (Test-Path -LiteralPath $sessionDir)){Remove-Item -LiteralPath $sessionDir -Recurse -Force}
    }
}
function Do-Setup {
    Assert-NoForeignVM
    $name=$WindowsName; if(-not $name){
        $entries=@(Get-BcdWindows | Where-Object { $_.Partition -and -not $_.IsCurrent -and -not $_.Partition.IsBoot -and -not $_.Partition.IsSystem })
        if(-not $entries.Count){throw 'No eligible BCD Windows entries.'}
        for($i=0;$i -lt $entries.Count;$i++){Write-Host ('[{0}] {1}' -f ($i+1),$entries[$i].Name)}
        $index=0; if(-not [int]::TryParse((Read-Host 'Select Windows'),[ref]$index) -or $index -lt 1 -or $index -gt $entries.Count){throw 'Invalid selection.'}
        $name=$entries[$index-1].Name
    }
    if(-not $name -or $name.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $name -match '[\[\],]|[ .]$|^(?i:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)'){throw 'Invalid profile name.'}
    $e=Get-Entry $name; $t=$e.Partition; $d=Get-Disk -Number $t.DiskNumber
    if(($Disk -ge 0 -and $Disk -ne $t.DiskNumber) -or ($Part -ge 0 -and $Part -ne $t.PartitionNumber)){throw 'BCD partition mismatch.'}
    if(@(Get-Profs | Where-Object { $_.PartId -eq $t.Guid }).Count){throw 'Partition already registered.'}
    $dir=Join-Path $Root $name; if(Test-Path -LiteralPath $dir){throw 'Profile directory already exists.'}
    $disableTpm=$true
    $tpmExe=$null
    if($SwtpmPath -or ($specified['WithoutTpm'] -and -not $WithoutTpm)){
        if($WithoutTpm){throw '-WithoutTpm conflicts with -SwtpmPath.'}
        $tpmExe=Resolve-Tpm $SwtpmPath
        $disableTpm=$false
    }
    Assert-Features ([pscustomobject]@{Cpu=$Cpu;CpuModel=$CpuModel;VRam=$VRam;Acceleration3D=$Acceleration3D;ParavirtProvider=$ParavirtProvider})
    $isoPath=$Iso; if(-not $isoPath){$isoPath=Read-Host 'Windows ISO path'}
    $isoPath=(Resolve-Path -LiteralPath $isoPath.Trim('"')).Path
    Guide @('対象 Windows をネイティブ起動する。','管理者コマンドプロンプトで powercfg /hibernate off を実行する。','完全シャットダウンしてホスト Windows に戻る。')
    Confirm-Yes 'Confirm target Windows was fully shut down with hibernation disabled.' 
    $p=[pscustomobject]@{Name=$name;VM=[guid]::NewGuid().ToString();Backend='QEMU';WithoutTpm=$disableTpm;SwtpmPath=$tpmExe;TpmState="$dir\tpm";Disk=$t.DiskNumber;Part=$t.PartitionNumber;DiskId=$d.UniqueId;PartId=$t.Guid;Offset=$t.Offset;Size=$t.Size;OriginalOffline=$t.IsOffline;VirtualDiskId=[guid]::NewGuid().ToString();Raw="$dir\target.vmdk";EFI="$dir\efi.qcow2";Vars="$dir\vars.fd";Mode='Snapshot';Ready=$false;Cpu=$Cpu;Memory=$Memory;CpuModel=$CpuModel;VRam=$VRam;HostIOCache=$HostIOCache;NonRotational=$NonRotational;Acceleration3D=$Acceleration3D;ParavirtProvider=$ParavirtProvider}
    Assert-Identity $p
    New-Item -ItemType Directory -Path $dir | Out-Null; New-Item -ItemType Directory -Path $p.TpmState | Out-Null; Save-Prof $p
    New-Mapping $p
    Copy-Item -LiteralPath $Vars.FullName -Destination $p.Vars
    Invoke-Img create -f qcow2 $p.EFI 1G
    try {
        Set-TargetOffline $p $true
        Invoke-Img info -f vmdk $p.Raw
    } catch {
        Assert-Identity $p
        Set-TargetOffline $p ([bool]$p.OriginalOffline)
        throw
    }
    Write-Host @'

===== VM画面 1/2：専用EFIの作成 =====
1. DVDから起動するよう求められたら、すぐに Space キーを押す。
2. Windows セットアップ画面で Shift+F10 を押す。
3. コマンドプロンプトで以下を順に実行する。
   diskpart
   list disk
   select disk N
   convert gpt
   create partition efi size=512
   format quick fs=fat32 label=EFI
   assign letter=S
   exit
   wpeutil shutdown
   N は容量1024 MBの専用EFIディスクの番号。確認できなければ中止する。
   各コマンドの成功を確認してから次へ進む。
4. VMがシャットダウンするまで待つ。ホストのPowerShellは閉じない。
'@ -ForegroundColor Yellow
    Invoke-Guest $p $isoPath $false $false
    Confirm-Yes 'EFIパーティションの作成に成功しましたか？'
    Write-Host @'

===== VM画面 2/2：Windows起動設定 =====
1. DVDから起動するよう求められたら Space キーを押す。
2. Windows セットアップ画面で Shift+F10 を押す。
3. 以下を実行してボリュームを確認する。
   diskpart
   list volume
4. FAT32・ラベルEFI・容量512 MBのボリュームを確認する。
   ドライブ文字がない場合は select volume N を実行し、assign letter=S を実行する。
   N は確認したEFIボリュームの番号。既に文字がある場合はその文字を使用する。
   exit
5. 対象Windowsのドライブ文字を確認する（例：D:）。
   dir D:\Windows
   bcdboot D:\Windows /s S: /f UEFI /c
   D: と S: は実際のドライブ文字に置き換える。X: はWinPE自身なので選ばない。
6. ブートファイルの作成成功を確認してから以下を実行する。
   wpeutil shutdown
'@ -ForegroundColor Yellow
    Invoke-Guest $p $isoPath $true $false
    Confirm-Yes 'bcdboot は正常に完了しましたか？'
    Write-Host "`n===== 起動確認：Snapshot =====`nWindowsが起動することを確認し、ゲスト内から通常のシャットダウンを実行してください。" -ForegroundColor Yellow
    Invoke-Guest $p '' $true $false
    Confirm-Yes 'Windowsの起動とシャットダウンに成功しましたか？'
    if($Mode -eq 'Persistent'){
        Write-Host "`n===== 起動確認：Persistent =====`n対象Windowsへ直接書き込みます。起動を確認し、ゲスト内から通常のシャットダウンを実行してください。" -ForegroundColor Yellow
        Invoke-Guest $p '' $true $true; Confirm-Yes 'Persistentでの起動とシャットダウンに成功しましたか？'
    }
    $p.Ready=$true; if($Mode){$p.Mode=$Mode}; Save-Prof $p
    $quotedName = "'" + $name.Replace("'", "''") + "'"
    $quotedRoot = "'" + $Root.Replace("'", "''") + "'"
    Write-Host "`nセットアップ完了（方式: $($p.Mode)）" -ForegroundColor Green
    Write-Host "起動: .\vm.ps1 -Action Start -WindowsName $quotedName -Root $quotedRoot" -ForegroundColor Green
}
function Check-Profile($p){
    Assert-Identity $p
    if($p.Backend -ne 'QEMU'){throw 'Not a QEMU profile. Use a separate root.'}
    foreach($f in @($p.Raw,$p.EFI,$p.Vars,"$($p.Raw)-front.bin","$($p.Raw)-tail.bin")){if(-not (Test-Path -LiteralPath $f -PathType Leaf)){throw "Missing: $f"}}
    Assert-Mapping $p
    if((Get-VmState $p.VM) -eq 'poweroff'){Invoke-Img info -f vmdk $p.Raw; Invoke-Img info -f qcow2 $p.EFI}
    Write-Host "$($p.Name): Mode=$($p.Mode), Ready=$($p.Ready), Partition=$(Get-PartText $p), VM=$(Get-VmState $p.VM), CPU=$($p.CpuModel)/$($p.Cpu), RAM=$($p.Memory) MB"
}
$mutex=New-Object System.Threading.Mutex($false,'Global\RawWindowsQemuManager')
$held=$false
try {
 if($Action -notin 'ListWindows','Status','Check'){
  try{$held=$mutex.WaitOne(0)}catch [System.Threading.AbandonedMutexException]{$held=$true}
  if(-not $held){throw 'Another VM management operation is running.'}
 }
 if($Action -notin 'ListWindows','Status','UndoSetup','Online','Offline'){Initialize-Qemu}
    switch ($Action) {
        'ListWindows' { Show-List }
        'Status' {
            Get-Profs | Where-Object { -not $WindowsName -or $_.Name -eq $WindowsName } | ForEach-Object {
                Write-Host "$($_.Name): $($_.Mode), Ready=$($_.Ready), Partition=$(Get-PartText $_), VM=$(Get-VmState $_.VM)"
            }
        }
        'Check' {
            if (-not $WindowsName) { throw 'Specify -WindowsName.' }
            $p = Get-Profs | Where-Object Name -eq $WindowsName
            if ($p) { Check-Profile $p }
            else {
                $e = Get-Entry $WindowsName
                $e.Partition | Format-List DiskNumber,PartitionNumber,Guid,Size,IsOffline
            }
        }
        'Setup' { Do-Setup }
        'Start' {
            $p = Get-Target
            Assert-Ready $p
            Assert-Stopped $p
            Check-Profile $p
            if ($Mode) { $p.Mode = $Mode }
            if ($p.Mode -eq 'Snapshot' -and (Get-PartOffline $p) -ne $true) {
                throw 'Target must be Offline before Snapshot start.'
            }
            Invoke-Guest $p '' $true ($p.Mode -eq 'Persistent')
            if ($Mode) { Save-Prof $p }
        }
        'SetMode' {
            $p = Get-Target
            Assert-Ready $p
            Assert-Stopped $p
            if (-not $Mode) { throw 'Specify -Mode.' }
            $p.Mode = $Mode
            Save-Prof $p
        }
        'Configure' {
            $p = Get-Target
            Assert-Stopped $p
            foreach ($k in 'Cpu','Memory','CpuModel','VRam','HostIOCache','NonRotational','Acceleration3D','ParavirtProvider') {
                if ($specified[$k]) { $p.$k = Get-Variable -Name $k -ValueOnly }
            }
            Assert-Features $p
            Save-Prof $p
        }
        { $_ -in 'Online','Offline' } {
            $p = Get-Target
            Assert-NoForeignVM
            Confirm-Yes "Change partition state to $Action?"
            Set-TargetOffline $p ($Action -eq 'Offline')
        }
        'UndoSetup' {
            $p = Get-Target
            Assert-NoForeignVM
            Confirm-Yes 'Archive QEMU profile and restore original partition state?'
            $archive = Join-Path $Root '_undo'
            New-Item -ItemType Directory -Path $archive -Force | Out-Null
            Set-TargetOffline $p ([bool]$p.OriginalOffline)
            Move-Item -LiteralPath (Join-Path $Root $p.Name) -Destination (Join-Path $archive ($p.Name+'-'+[guid]::NewGuid()))
            Write-Host 'Profile archived. Native hibernation settings are not restored automatically.'
        }
    }

} finally { if($held){$mutex.ReleaseMutex()}; $mutex.Dispose() }
