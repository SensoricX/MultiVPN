#requires -Version 5.1
<#
.SYNOPSIS
Управление несколькими соединениями OpenConnect из системного трея Windows.
.EXAMPLE
powershell.exe -STA -File .\MultiVpn.ps1
.EXAMPLE
powershell.exe -File .\MultiVpn.ps1 -Mode Import -Value 'E:\Projects\VPN\vpn-tray\portable-korus-fix'
.EXAMPLE
powershell.exe -File .\MultiVpn.ps1 -Mode InstallLauncher
.NOTES
Требуется Windows PowerShell 5.1 x64. Маршруты и DNS настраиваются от имени
администратора той учётной записи, в чьём личном хранилище находится сертификат.
По умолчанию движок разворачивается в openconnect\ рядом со скриптом при первом запуске.
Путь можно изменить в WPF или импортировать из прежней сборки. Import создаёт
config.json только при его отсутствии. При AllSigned требуется доверенная подпись.
#>
[CmdletBinding()]
param(
    [ValidateSet('Tray','Library','Console','Network','Check','Import','InstallLauncher')][string]$Mode = 'Tray',
    [string]$Value, [string]$ConfigPath
)

$ErrorActionPreference = 'Stop'
$script:ApplicationFile = $PSCommandPath
$script:Root = [IO.Path]::GetDirectoryName($script:ApplicationFile)
if (!$ConfigPath) { $ConfigPath = 'config.json' }
$script:WindowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:StrictUtf8 = [Text.UTF8Encoding]::new($false,$true)
$script:ByteEncoding = [Text.Encoding]::GetEncoding(28591)

function global:ConvertTo-MultiVpnMap($Value) {
    if ($Value -is [Management.Automation.PSCustomObject]) {
        $result = @{}
        foreach ($property in $Value.PSObject.Properties) { $result[$property.Name] = ConvertTo-MultiVpnMap $property.Value }
        return $result
    }
    if ($Value -is [array]) {
        $items = @(foreach ($item in $Value) { ConvertTo-MultiVpnMap $item })
        return ,$items
    }
    return $Value
}

function global:Read-MultiVpnJson([string]$Path) { ConvertTo-MultiVpnMap (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) }
function global:Write-MultiVpnJson([string]$Path, $Data) {
    $temp = "$Path.pending"
    [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Data -Depth 20), $script:Utf8)
    if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
    else { [IO.File]::Move($temp, $Path) }
}

function global:New-MultiVpnConfig {
    @{ version = 1; openConnectPath = 'openconnect\openconnect.exe'; profiles = @(); rules = @{}; globalExclusions = @() }
}

function global:Import-MultiVpnPreviousConfig([string]$Folder) {
    $path = (Resolve-Path -LiteralPath $Folder).Path
    $previous = Read-MultiVpnJson (Join-Path $path 'profiles.json')
    $config = New-MultiVpnConfig
    $engine = $previous.openConnectPath
    if (![IO.Path]::IsPathRooted($engine)) { $engine=Join-Path $path $engine }
    $config.openConnectPath = Get-MultiVpnStoredEnginePath $engine
    $config.profiles = @($previous.profiles)
    $ruleFile = Join-Path $path 'route-rules.json'
    if (Test-Path -LiteralPath $ruleFile) {
        $old = Read-MultiVpnJson $ruleFile
        if ($old.ContainsKey('$global')) { $config.globalExclusions = @($old['$global'].Manual | Where-Object { $_ }) }
        foreach ($profile in $config.profiles) {
            $key = Get-MultiVpnProfileKey $profile
            if ($old.ContainsKey($key)) { $config.rules[$key] = $old[$key] }
        }
    }
    return $config
}

function global:Get-MultiVpnProfileKey($Profile) {
    $uri = [Uri]$Profile.gateway
    "$(([string]$Profile.interfaceName).ToLowerInvariant()) | $($uri.GetComponents([UriComponents]::HttpRequestUrl,[UriFormat]::UriEscaped)) | $($Profile.group)"
}

function global:ConvertTo-MultiVpnInterfaceName([string]$Name) {
    $letters=@{
        'а'='a'; 'б'='b'; 'в'='v'; 'г'='g'; 'д'='d'; 'е'='e'; 'ё'='yo'; 'ж'='zh'; 'з'='z'
        'и'='i'; 'й'='y'; 'к'='k'; 'л'='l'; 'м'='m'; 'н'='n'; 'о'='o'; 'п'='p'; 'р'='r'
        'с'='s'; 'т'='t'; 'у'='u'; 'ф'='f'; 'х'='kh'; 'ц'='ts'; 'ч'='ch'; 'ш'='sh'
        'щ'='shch'; 'ъ'=''; 'ы'='y'; 'ь'=''; 'э'='e'; 'ю'='yu'; 'я'='ya'
    }
    $latin=-join @(foreach ($character in $Name.Normalize().ToLowerInvariant().ToCharArray()) {
        $letter=[string]$character
        if ($letters.ContainsKey($letter)) { $letters[$letter] } else { $letter }
    })
    $stem=($latin.Normalize([Text.NormalizationForm]::FormD) -replace '\p{M}' -replace '[^a-z0-9]+','_').Trim('_')
    if (!$stem) { return '' }
    $stem.Substring(0,[Math]::Min(36,$stem.Length)).TrimEnd('_')+'_vpn'
}

function global:Test-MultiVpnGateway([string]$Gateway) {
    $url = $null
    if (![Uri]::TryCreate($Gateway,[UriKind]::Absolute,[ref]$url) -or $url.Scheme -ne 'https' -or $url.UserInfo -or $url.Fragment) {
        throw 'Укажите HTTPS-адрес VPN-шлюза без учётных данных и фрагмента URL.'
    }
}

function global:ConvertTo-MultiVpnGateway([string]$Gateway) {
    $address=$Gateway.Trim()
    if ($address -and $address -notmatch '^[a-z][a-z0-9+.-]*://') { $address="https://$address" }
    Test-MultiVpnGateway $address
    return $address
}

function global:Test-MultiVpnProfile($Profile,[switch]$ConnectionOnly) {
    if ([string]::IsNullOrWhiteSpace($Profile.name) -or $Profile.interfaceName -notmatch '^[A-Za-z0-9_-]{1,40}$') {
        throw 'Укажите имя профиля и корректное имя интерфейса.'
    }
    Test-MultiVpnGateway $Profile.gateway
    if ($ConnectionOnly) { return }
    $managed = @('authenticate','background','cert','certificate','config','cookie','cookie-on-stdin','cookieonly','dump-http-traffic','form-entry','interface','key-password','passwd-on-stdin','printcookie','protocol','script','script-tun','server','sslkey','token-secret')
    foreach ($arg in @($Profile.additionalArguments | Where-Object { $_ })) {
        if ($arg -notmatch '^--[a-z0-9][a-z0-9-]*(=.*)?$' -or $arg -match '[\r\n\x00]') { throw 'Некорректный дополнительный параметр.' }
        $option = ($arg.Substring(2) -split '=',2)[0]
        if (@($managed | Where-Object { $_.StartsWith($option,[StringComparison]::OrdinalIgnoreCase) }).Count) {
            throw "Параметр --$option управляется приложением."
        }
    }
}

function global:Resolve-MultiVpnProjectPath([string]$Path) {
    if (![IO.Path]::IsPathRooted($Path)) { $Path=Join-Path $script:Root $Path }
    return [IO.Path]::GetFullPath($Path)
}

function global:Get-MultiVpnStoredEnginePath([string]$Path) {
    $fullPath=Resolve-MultiVpnProjectPath $Path
    $projectPrefix=$script:Root.TrimEnd('\')+'\'
    if ($fullPath.StartsWith($projectPrefix,[StringComparison]::OrdinalIgnoreCase)) {
        return $fullPath.Substring($projectPrefix.Length)
    }
    return $fullPath
}

function global:Get-MultiVpnEngine($Config) {
    $path=Resolve-MultiVpnProjectPath ([string]$Config.openConnectPath)
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Не найден OpenConnect CLI: $path" }
    return $path
}

function Receive-MultiVpnPackage([string]$Uri,[string]$Path,[string]$Sha256) {
    $ProgressPreference = 'SilentlyContinue'
    $protocols = [Net.ServicePointManager]::SecurityProtocol
    try {
        [Net.ServicePointManager]::SecurityProtocol = $protocols -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Uri -OutFile $Path -UseBasicParsing -TimeoutSec 60
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $protocols
    }
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ne $Sha256) {
        throw "SHA-256 скачанного файла не совпадает с ожидаемым: $Uri"
    }
}

function Install-MultiVpnOpenConnect($Config) {
    $engine = Resolve-MultiVpnProjectPath (New-MultiVpnConfig).openConnectPath
    if ((Resolve-MultiVpnProjectPath ([string]$Config.openConnectPath)) -ne $engine -or [IO.File]::Exists($engine)) { return }

    $target = [IO.Path]::GetDirectoryName($engine)
    if ([IO.Directory]::Exists($target) -and @([IO.Directory]::EnumerateFileSystemEntries($target)).Count) {
        if ([IO.File]::Exists($engine)) { return }
        throw "В каталоге $target уже есть файлы, но отсутствует openconnect.exe. Переименуйте каталог или укажите готовый OpenConnect."
    }

    $stage = Join-Path $script:Root ('.openconnect-' + [Guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($stage)
    try {
        # GitLab сохраняет установщики из этого задания для тега v9.21 без срока истечения.
        $installer = Join-Path $stage 'openconnect-installer.exe'
        Receive-MultiVpnPackage 'https://gitlab.com/api/v4/projects/openconnect%2Fopenconnect/jobs/14877945032/artifacts/openconnect-installer-MinGW64-GnuTLS-v9.21.exe' $installer `
            '6EE9E8EB9BC59EF70BB0717DF7F99703F8A2CCD11D8E45D58A61F9A2E6EF7D00'

        # Административная распаковка MSI подготавливает 7-Zip во временном каталоге.
        $msi = Join-Path $stage '7zip.msi'
        Receive-MultiVpnPackage 'https://www.7-zip.org/a/7z2605-x64.msi' $msi `
            '3FE4AB99FA15629C652944309A2B2BC6E41FC933FC6B63F5DF1EBCF3AEA68263'
        $tools = Join-Path $stage 'tools'
        $msiexec = Join-Path $env:SystemRoot 'System32\msiexec.exe'
        $image = Start-Process -FilePath $msiexec -ArgumentList ('/a "{0}" /qn /norestart TARGETDIR="{1}"' -f $msi,$tools) -Wait -PassThru
        $extractor = Get-ChildItem -LiteralPath $tools -Recurse -File -Filter '7z.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($image.ExitCode -ne 0 -or !$extractor) { throw "Не удалось подготовить 7-Zip (код $($image.ExitCode))." }

        $packageFiles = @(
            'openconnect.exe', 'list-system-keys.exe', 'vpnc-script-win.js', 'wintun.dll',
            'iconv.dll', 'libgcc_s_seh-1.dll', 'libgmp-10.dll', 'libgnutls-30.dll', 'libhogweed-6.dll',
            'libintl-8.dll', 'liblz4.dll', 'libnettle-8.dll', 'libopenconnect-5.dll', 'libstoken-1.dll',
            'libtasn1-6.dll', 'libwinpthread-1.dll', 'libxml2-2.dll', 'zlib1.dll'
        )
        $payload = Join-Path $stage 'package'
        & $extractor.FullName x -tNsis -y "-o$payload" $installer @packageFiles | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Не удалось распаковать OpenConnect (код $LASTEXITCODE)." }
        foreach ($file in $packageFiles) {
            if (![IO.File]::Exists((Join-Path $payload $file))) { throw "В пакете OpenConnect отсутствует $file." }
        }

        try {
            if ([IO.File]::Exists($engine)) { return }
            if ([IO.Directory]::Exists($target)) { [IO.Directory]::Delete($target) }
            [IO.Directory]::Move($payload,$target)
        } catch [IO.IOException] {
            if (![IO.File]::Exists($engine)) { throw }
        }
    } finally {
        try { [IO.Directory]::Delete($stage,$true) }
        catch { Write-Verbose "Не удалось удалить временный каталог $stage. $($_.Exception.Message)" }
    }
}

function global:ConvertTo-MultiVpnPrefix([string]$Text) {
    $parts = $Text.Trim().Split('/')
    $ip = $null
    if ($parts.Length -gt 2 -or ![Net.IPAddress]::TryParse($parts[0],[ref]$ip) -or $ip.IsIPv4MappedToIPv6) { throw "Некорректный IP или префикс $Text." }
    $bytes = $ip.GetAddressBytes()
    $bits = $bytes.Length * 8
    if ($parts.Length -eq 2) {
        if (![int]::TryParse($parts[1],[ref]$bits) -or $bits -lt 0 -or $bits -gt ($bytes.Length * 8)) { throw "Некорректный префикс $Text." }
    }
    for ($i=0; $i -lt $bytes.Length; $i++) {
        $keep = [Math]::Max(0,[Math]::Min(8,$bits-8*$i))
        $bytes[$i] = $bytes[$i] -band ((255 -shl (8-$keep)) -band 255)
    }
    $address = [Net.IPAddress]::new($bytes)
    [pscustomobject]@{ Address=$address.ToString(); Bytes=$bytes; Bits=$bits; Text="$address/$bits"; Host=($bits -eq $bytes.Length*8);
        Sort=('{0}:{1}' -f [int]($bytes.Length -eq 16),[BitConverter]::ToString($bytes)) }
}

function global:Test-MultiVpnOverlap($Left,$Right) {
    if ($Left.Bytes.Length -ne $Right.Bytes.Length) { return $false }
    $remaining = [Math]::Min($Left.Bits,$Right.Bits)
    for ($i=0; $remaining -gt 0; $i++) {
        $mask = (255 -shl (8-[Math]::Min(8,$remaining))) -band 255
        if (($Left.Bytes[$i] -band $mask) -ne ($Right.Bytes[$i] -band $mask)) { return $false }
        $remaining-=8
    }
    return $true
}

function global:Remove-MultiVpnPrefix($Network,$Hole) {
    if (!(Test-MultiVpnOverlap $Network $Hole)) { return $Network }
    if ($Network.Bits -ge $Hole.Bits) { return }
    $bits = $Network.Bits+1
    $right = [byte[]]$Network.Bytes.Clone()
    $index = $Network.Bits -shr 3
    $right[$index] = $right[$index] -bor (128 -shr ($Network.Bits % 8))
    Remove-MultiVpnPrefix (ConvertTo-MultiVpnPrefix "$($Network.Address)/$bits") $Hole
    Remove-MultiVpnPrefix (ConvertTo-MultiVpnPrefix "$([Net.IPAddress]::new($right))/$bits") $Hole
}

function global:Remove-MultiVpnExclusions($Networks,$Holes) {
    $result = @($Networks | Where-Object { $_ })
    foreach ($hole in @($Holes | Where-Object { $_ })) {
        $result = @(foreach ($network in $result) { Remove-MultiVpnPrefix $network $hole })
    }
    $result | Sort-Object Text -Unique
}

function global:Read-MultiVpnRouteSnapshot([string]$Path) {
    $raw = @{}
    foreach ($line in Get-Content -LiteralPath $Path -Encoding Unicode) {
        $part = $line -split '=',2
        if ($part.Count -eq 2) { $raw[$part[0]] = $part[1] }
    }
    $addresses = @(foreach ($address in @($raw.address4,$raw.address6)) {
        if ($address) { ConvertTo-MultiVpnPrefix ($address -split '/',2)[0] }
    })
    if (!$raw.gateway -or $addresses.Count -eq 0 -or [int]$raw.index -le 0) { throw 'OpenConnect не передал данные VPN-интерфейса.' }
    $routes = @(foreach ($prefix in ($raw.includes -split ' ')) { if ($prefix) { ConvertTo-MultiVpnPrefix $prefix } })
    foreach ($local in $addresses) {
        if (!@($routes | Where-Object {$_.Bytes.Length -eq $local.Bytes.Length}).Count) {
            $routes += ConvertTo-MultiVpnPrefix $(if ($local.Bytes.Length -eq 4) {'0.0.0.0/0'} else {'::/0'})
        }
    }
    $keys = @{}
    foreach ($route in $routes) { $kind = if ($route.Bits -eq 0) {'Default'} else {'Tunnel'}; $keys["${kind}:$($route.Text)"] = $route }
    foreach ($prefix in ($raw.excludes -split ' ')) {
        if ($prefix) { $route=ConvertTo-MultiVpnPrefix $prefix; $keys["Exclusion:$($route.Text)"]=$route }
    }
    [pscustomobject]@{ Index=[int]$raw.index; Interface=$raw.interface; Gateway=(ConvertTo-MultiVpnPrefix $raw.gateway); Addresses=$addresses;
        Routes=$keys; Dns=@(foreach($dns in ($raw.dns -split ' ')) {if($dns){ConvertTo-MultiVpnPrefix $dns}}); Suffix=$raw.dnsSuffix; Mtu=[int]$raw.mtu }
}

function global:Get-MultiVpnRuleSet($Config,$Profile) {
    $key=Get-MultiVpnProfileKey $Profile
    if (!$Config.rules.ContainsKey($key)) { $Config.rules[$key]=@{Rules=@{};LastAdvertised=@();LastService=@();Manual=@()} }
    $rules=$Config.rules[$key]
    if (!$rules.ContainsKey('Manual')) { $rules.Manual=@() }
    return $rules
}

function global:Test-MultiVpnCovered($Network,$Ranges) {
    foreach ($range in $Ranges) { if (Test-MultiVpnOverlap $Network $range) { return $true } }
    return $false
}

function global:New-MultiVpnRoutePlan($Snapshot,$RuleSet,$Global) {
    $excluded = @(foreach ($rule in @($Global | Where-Object Use)) { ConvertTo-MultiVpnPrefix $rule.Address })
    foreach ($service in @($Snapshot.Addresses)+@($Snapshot.Gateway)) {
        if (Test-MultiVpnCovered $service $excluded) { throw "Глобальное исключение пересекается со служебным адресом $($service.Text)." }
    }
    $selected=@(); $skipped=@()
    foreach ($key in $Snapshot.Routes.Keys) {
        if ($key.StartsWith('Exclusion:')) { if ($RuleSet.Rules[$key] -ne $false) { $excluded += $Snapshot.Routes[$key] } }
        elseif ($RuleSet.Rules[$key] -eq $true) { $selected += $Snapshot.Routes[$key] }
        else { $skipped += $Snapshot.Routes[$key] }
    }
    $manual=@(); $names=@()
    foreach ($rule in @($RuleSet.Manual | Where-Object Use)) {
        $ip=$null
        if ($rule.Address.Contains('/') -or [Net.IPAddress]::TryParse([string]$rule.Address,[ref]$ip)) {
            $network=ConvertTo-MultiVpnPrefix $rule.Address
            if ($rule.Kind -eq 'Exclusion') { $excluded += $network }
            elseif (@($Snapshot.Addresses | Where-Object {$_.Bytes.Length -eq $network.Bytes.Length}).Count) { $manual += $network }
        } elseif ($rule.Kind -ne 'Exclusion') { $names += $rule.Address }
    }
    $regular=@(foreach($route in $selected) { Remove-MultiVpnExclusions @($route) @($excluded+@($skipped | Where-Object {$_.Bits -ge $route.Bits})) })
    $custom=@(Remove-MultiVpnExclusions $manual $excluded)
    $dns=@(foreach($entry in $Snapshot.Dns) {
        if ($names.Count -and !(Test-MultiVpnCovered $entry $excluded) -and @($Snapshot.Addresses | Where-Object {$_.Bytes.Length -eq $entry.Bytes.Length}).Count) { $entry }
    })
    [pscustomobject]@{Addresses=@($Snapshot.Addresses);Gateway=$Snapshot.Gateway; Routes=@($regular+$custom+$dns | Sort-Object Text -Unique);
        Hosts=@(@($custom | Where-Object Host)+$dns | ForEach-Object Text | Sort-Object -Unique);
        NormalRoutes=$regular; Dns=$dns; Names=@($names | Sort-Object -Unique); Exclusions=$excluded; Resolved=@{} }
}

function global:Assert-MultiVpnNoRouteConflict([string]$Id,$Plan,$Plans) {
    foreach ($name in @($Plans.Keys)) {
        if ($name -eq $Id) { continue }
        $other=$Plans[$name]
        foreach($domain in $Plan.Resolved.Keys) {
            if ($Plan.Resolved[$domain].Addresses.Count -and $other.Resolved.ContainsKey($domain) -and $other.Resolved[$domain].Addresses.Count) {
                throw "Имя $domain уже использует профиль $name."
            }
        }
        foreach($a in @($Plan.Addresses)+@($Plan.Gateway)+@($Plan.Routes)) {
            foreach($b in @($other.Addresses)+@($other.Gateway)+@($other.Routes)) {
                if (!(Test-MultiVpnOverlap $a $b)) { continue }
                $aHost = $a.Host -and ($Plan.Hosts -contains $a.Text -or $Plan.Addresses.Text -contains $a.Text) -and $a.Text -ne $Plan.Gateway.Text
                $bHost = $b.Host -and ($other.Hosts -contains $b.Text -or $other.Addresses.Text -contains $b.Text) -and $b.Text -ne $other.Gateway.Text
                if (($aHost -and !$b.Host -and $other.Routes.Text -contains $b.Text) -or ($bHost -and !$a.Host -and $Plan.Routes.Text -contains $a.Text)) { continue }
                throw "Маршрут $($a.Text) пересекается с $($b.Text) профиля $name."
            }
        }
    }
}

function global:Initialize-MultiVpnNative {
    if ('MultiVpn.Win32' -as [type]) { return }
    # Only the Windows ABI and GnuTLS entry points are declared in memory. The app is the script.
    $code = @'
using System;
using System.Text;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Collections.Generic;
namespace MultiVpn {
 public static class Win32 {
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)] struct Startup {
   public int Size; public string Reserved,Desktop,Title; public uint X,Y,XSize,YSize,XCount,YCount,Fill,Flags;
   public ushort Show,ReservedSize; public IntPtr ReservedPointer,Input,Output,Error;
  }
  [StructLayout(LayoutKind.Sequential)] struct Proc { public IntPtr Process,Thread; public int Id,ThreadId; }
  [StructLayout(LayoutKind.Explicit, Size=20)] struct Key {
   [FieldOffset(0)] public ushort Type; [FieldOffset(4)] public int Down;
   [FieldOffset(8)] public ushort Repeat; [FieldOffset(10)] public ushort Virtual;
   [FieldOffset(14)] public ushort Character;
  }
  [UnmanagedFunctionPointer(CallingConvention.Winapi)] delegate bool Handler(uint signal);
  static readonly Handler Ignore = delegate(uint signal) { return signal == 0 || signal == 1; };
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true, ExactSpelling=true)] static extern bool CreateProcessW(string file,StringBuilder args,IntPtr a,IntPtr b,bool inherit,uint flags,IntPtr env,string cwd,ref Startup info,out Proc process);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
  [DllImport("kernel32.dll")] static extern bool SetConsoleCtrlHandler(Handler handler,bool add);
  [DllImport("kernel32.dll")] static extern bool GenerateConsoleCtrlEvent(uint signal,uint group);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true,ExactSpelling=true)] static extern IntPtr CreateFileW(string file,uint access,uint share,IntPtr a,uint creation,uint flags,IntPtr template);
  [DllImport("kernel32.dll",SetLastError=true,ExactSpelling=true)] static extern bool WriteConsoleInputW(IntPtr handle,[In] Key[] records,uint count,out uint written);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr LoadLibraryEx(string path,IntPtr reserved,uint flags);
  [DllImport("kernel32.dll",CharSet=CharSet.Ansi,ExactSpelling=true)] static extern IntPtr GetProcAddress(IntPtr module,string symbol);
  [DllImport("kernel32.dll")] static extern uint GetConsoleProcessList([Out] uint[] ids,uint count);
  [DllImport("kernel32.dll")] public static extern uint GetOEMCP();
  public static string Quote(string value) {
   StringBuilder b=new StringBuilder("\""); int slash=0;
   foreach(char c in value) {
    if(c=='\\') { slash++; continue; }
    b.Append('\\',c=='"' ? 2*slash+1 : slash).Append(c); slash=0;
   }
   return b.Append('\\',2*slash).Append('"').ToString();
  }
  public static Process StartHidden(string file,string args,string cwd) {
   Startup si=new Startup(); si.Size=Marshal.SizeOf(typeof(Startup)); si.Flags=1;
   Proc pi;
   if(!CreateProcessW(file,new StringBuilder(Quote(file)+" "+args),IntPtr.Zero,IntPtr.Zero,false,0x10,IntPtr.Zero,cwd,ref si,out pi))
    throw new Win32Exception(Marshal.GetLastWin32Error());
   try { Process process=Process.GetProcessById(pi.Id); IntPtr handle=process.Handle; return process; } finally { CloseHandle(pi.Thread); CloseHandle(pi.Process); }
  }
  public static bool PrivateConsole() { uint[] ids=new uint[4]; return GetConsoleProcessList(ids,4)==1 && ids[0]==Process.GetCurrentProcess().Id; }
  public static void IgnoreControl() { SetConsoleCtrlHandler(Ignore,true); }
  public static bool Interrupt(bool keep) { return GenerateConsoleCtrlEvent(keep ? 1u : 0u,0); }
  public static void Submit(string text) {
   IntPtr handle=CreateFileW("CONIN$",0x40000000,3,IntPtr.Zero,3,0,IntPtr.Zero);
   if(handle==new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
   Key[] keys=new Key[text.Length+1];
   try {
    for(int i=0;i<keys.Length;i++) {
     bool enter=i==text.Length; char c=enter?'\r':text[i];
     if(!enter && char.IsControl(c)) throw new ArgumentException("The input must occupy one line.");
     keys[i].Type=1; keys[i].Down=1; keys[i].Repeat=1; keys[i].Virtual=(ushort)(enter?13:0); keys[i].Character=c;
    }
    uint count;
    if(!WriteConsoleInputW(handle,keys,(uint)keys.Length,out count) || count!=keys.Length) throw new Win32Exception(Marshal.GetLastWin32Error());
   } finally { Array.Clear(keys,0,keys.Length); CloseHandle(handle); }
  }
  [StructLayout(LayoutKind.Sequential)] struct Datum { public IntPtr Data; public int Size; }
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int Init();
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int Next(ref IntPtr iter,uint type,out IntPtr cert,out IntPtr key,out IntPtr label,out Datum der,uint flags);
  [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void Release(IntPtr value);
  public sealed class SystemKey { public string Thumbprint,Certificate,Key; }
  static readonly object KeyGate=new object(); static IntPtr module; static string loaded;
  static Delegate Function(string name,Type type,bool variable) {
   IntPtr address=GetProcAddress(module,name);
   if(address==IntPtr.Zero) throw new InvalidOperationException("GnuTLS export missing: "+name);
   return Marshal.GetDelegateForFunctionPointer(variable ? Marshal.ReadIntPtr(address) : address,type);
  }
  static string Text(IntPtr p) {
   if(p==IntPtr.Zero) return null;
   int length=0; while(Marshal.ReadByte(p,length)!=0) length++;
   byte[] data=new byte[length]; Marshal.Copy(p,data,0,length); return Encoding.UTF8.GetString(data);
  }
  public static SystemKey[] Keys(string library,string[] expected) {
   lock(KeyGate) {
    if(module==IntPtr.Zero) {
     module=LoadLibraryEx(library,IntPtr.Zero,0x1100);
     if(module==IntPtr.Zero) {
      int error=Marshal.GetLastWin32Error();
      throw new Win32Exception(error, "GnuTLS: "+library+" ("+(IntPtr.Size*8)+"-bit PowerShell), Win32 error "+error+": "+new Win32Exception(error).Message);
     }
     loaded=library;
     if(((Init)Function("gnutls_global_init",typeof(Init),false))()!=0) throw new InvalidOperationException("GnuTLS initialization failed.");
    } else if(!String.Equals(library,loaded,StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Restart MultiVPN after changing OpenConnect.");
    Next next=(Next)Function("gnutls_system_key_iter_get_info",typeof(Next),false);
    Release end=(Release)Function("gnutls_system_key_iter_deinit",typeof(Release),false);
    Release free=(Release)Function("gnutls_free",typeof(Release),true);
    HashSet<string> wanted=new HashSet<string>(expected,StringComparer.OrdinalIgnoreCase);
    List<SystemKey> result=new List<SystemKey>(); IntPtr iter=IntPtr.Zero;
    try { using (SHA1 sha=SHA1.Create()) {
     while(wanted.Count>0) {
      IntPtr cert,key,label; Datum der;
      int rc=next(ref iter,1,out cert,out key,out label,out der,0);
      if(rc==-56) break;
      if(rc!=0) throw new InvalidOperationException("GnuTLS system key list: "+rc);
      try {
       byte[] bytes=new byte[der.Size]; Marshal.Copy(der.Data,bytes,0,bytes.Length);
       string thumb=BitConverter.ToString(sha.ComputeHash(bytes)).Replace("-","");
       if(cert!=IntPtr.Zero && key!=IntPtr.Zero && wanted.Remove(thumb))
        result.Add(new SystemKey {Thumbprint=thumb,Certificate=Text(cert),Key=Text(key)});
      } finally { foreach(IntPtr p in new[]{cert,key,label,der.Data}) if(p!=IntPtr.Zero) free(p); }
     }
    }} finally { if(iter!=IntPtr.Zero) end(iter); }
    return result.ToArray();
   }
  }
 }
}
'@
    Add-Type -TypeDefinition $code -Language CSharp
}

function global:Join-MultiVpnArguments([string[]]$Arguments) {
    (@(foreach ($argument in $Arguments) { [MultiVpn.Win32]::Quote($argument) }) -join ' ')
}

function global:New-MultiVpnProcessInfo([string]$File,[string[]]$Arguments,[string]$Directory) {
    $info=[Diagnostics.ProcessStartInfo]::new($File,(Join-MultiVpnArguments $Arguments))
    $info.WorkingDirectory=$Directory
    $info.UseShellExecute=$false
    $info.RedirectStandardOutput=$true
    $info.RedirectStandardError=$true
    $info.StandardOutputEncoding=$script:Utf8
    $info.StandardErrorEncoding=$script:Utf8
    return $info
}

function global:Get-MultiVpnTemplateOid([byte[]]$Der) {
    if (!$Der -or $Der.Length -lt 4 -or $Der[0] -ne 48) { return $null }
    $offset=2
    if ($Der[1] -band 128) { $offset+=($Der[1] -band 127) }
    if ($offset+2 -ge $Der.Length -or $Der[$offset] -ne 6 -or ($Der[$offset+1] -band 128)) { return $null }
    $end=$offset+2+$Der[$offset+1]
    if ($end -gt $Der.Length) { return $null }
    $parts=[Collections.Generic.List[long]]::new(); $number=0L
    for ($i=$offset+2;$i -lt $end;$i++) {
        $number=($number -shl 7) -bor ($Der[$i] -band 127)
        if (!(128 -band $Der[$i])) {
            if ($parts.Count -eq 0) { $first=[Math]::Min(2,[Math]::Floor($number/40)); $parts.Add($first); $parts.Add($number-40*$first) }
            else { $parts.Add($number) }
            $number=0L
        }
    }
    return ($parts -join '.')
}

function global:Find-MultiVpnProfileCertificate($Rule,[string]$Engine) {
    $store=[Security.Cryptography.X509Certificates.X509Store]::new('My','CurrentUser')
    $store.Open('ReadOnly')
    try {
        $now=Get-Date
        $matches=@{}
        foreach($cert in $store.Certificates) {
            if (!$cert.HasPrivateKey -or $cert.NotBefore -gt $now -or $cert.NotAfter -le $now -or $cert.Issuer -ine $Rule.issuer) { continue }
            $extension=$cert.Extensions['1.3.6.1.4.1.311.21.7']
            if (!$extension -or (Get-MultiVpnTemplateOid $extension.RawData) -ne $Rule.templateOid) { continue }
            if ($Rule.requireClientAuthentication -ne $false -and !@($cert.Extensions | Where-Object {
                $_ -is [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension] -and $_.EnhancedKeyUsages.Value -contains '1.3.6.1.5.5.7.3.2'
            }).Count) { continue }
            $matches[$cert.Thumbprint]=$cert
        }
        if (!$matches.Count) { return }
        $keys=[MultiVpn.Win32]::Keys((Join-Path ([IO.Path]::GetDirectoryName($Engine)) 'libgnutls-30.dll'),[string[]]@($matches.Keys))
        foreach ($key in $keys) {
            $cert=$matches[$key.Thumbprint]
            [pscustomobject]@{Certificate=$key.Certificate;Key=$key.Key;Subject=$cert.Subject;Expires=$cert.NotAfter;Thumbprint=$key.Thumbprint}
        }
    } finally { $store.Close() }
}

function global:Write-MultiVpnPublicChain($Certificate,[string]$Path) {
    $store=[Security.Cryptography.X509Certificates.X509Store]::new('My','CurrentUser'); $store.Open('ReadOnly')
    $chain=[Security.Cryptography.X509Certificates.X509Chain]::new()
    try {
        $leaf=$store.Certificates.Find('FindByThumbprint',$Certificate.Thumbprint,$false)[0]
        $chain.ChainPolicy.RevocationMode='NoCheck'
        $chain.ChainPolicy.UrlRetrievalTimeout=[TimeSpan]::FromSeconds(5)
        $null=$chain.Build($leaf)
        $pem=@(for ($i=0;$i -lt $chain.ChainElements.Count;$i++) {
            $member=$chain.ChainElements[$i].Certificate
            if ($i -gt 0 -and $member.Subject -eq $member.Issuer) { break }
            '-----BEGIN CERTIFICATE-----'; [Convert]::ToBase64String($member.RawData,'InsertLineBreaks'); '-----END CERTIFICATE-----'
        })
        [IO.File]::WriteAllLines($Path,[string[]]$pem,$script:Utf8)
    } finally { $chain.Dispose(); $store.Close() }
}

function global:Write-MultiVpnTunnelLog([string]$Path,[string]$Message,[string]$Secret='') {
    if (!$Path -or !$Message) { return }
    if ($Secret) { $Message=$Message.Replace($Secret,'[скрыто]') }
    $Message=$Message -replace '(?im)^(\s*(?:Set-Cookie|Cookie|Proxy-Authorization|Authorization|X-DTLS-(?:Session-ID|Master-Secret))\s*:).*','$1 [скрыто]'
    $Message=$Message -replace '(?im)^(COOKIE|PASSWORD|TOKEN)=.*','$1=[скрыто]'
    try { [IO.File]::AppendAllText($Path,('{0:yyyy-MM-dd HH:mm:ss.fff} {1}{2}' -f (Get-Date),$Message,[Environment]::NewLine),$script:Utf8) } catch [IO.IOException] { }
}

function global:ConvertFrom-MultiVpnOpenConnectOutput([string]$Line,[switch]$MayContainScriptOutput) {
    if ($Line -notmatch '[^\x00-\x7f]') { return $Line }
    # Latin-1 keeps the original bytes intact until a complete line or prompt arrives.
    $bytes=$script:ByteEncoding.GetBytes($Line)
    if ($MayContainScriptOutput -and $Line -cmatch '^Copyright \(C\) |Windows \(Microsoft R\)') {
        return [Text.Encoding]::GetEncoding([int][MultiVpn.Win32]::GetOEMCP()).GetString($bytes)
    }
    try { return $script:StrictUtf8.GetString($bytes) }
    catch [Text.DecoderFallbackException] { return [Text.Encoding]::Default.GetString($bytes) }
}

function global:Read-MultiVpnVpnSession([string]$Text) {
    $values=@{}
    foreach($line in ($Text -split '\r?\n')) {
        if ($line -match '^(COOKIE|CONNECT_URL|FINGERPRINT|RESOLVE)=(.*)$') { $values[$Matches[1]]=$Matches[2].Trim("'") }
    }
    $url=$null
    if (!$values.COOKIE -or $values.COOKIE -match '[\x00-\x1f]' -or $values.FINGERPRINT -notmatch '^pin-sha256:[A-Za-z0-9+/=]+$' -or
        ![Uri]::TryCreate([string]$values.CONNECT_URL,[UriKind]::Absolute,[ref]$url) -or $url.Scheme -ne 'https' -or $url.UserInfo) {
        throw 'OpenConnect не вернул данные VPN-сессии.'
    }
    return $values
}

function global:Send-MultiVpnPipe($Writer,$Message) { $Writer.WriteLine((ConvertTo-Json -InputObject $Message -Depth 12 -Compress)) }

function global:Observe-MultiVpnConsoleStop([string]$Folder,$Process,[bool]$AllowDetach) {
    $stop=Test-Path -LiteralPath (Join-Path $Folder 'stop')
    $detach=Test-Path -LiteralPath (Join-Path $Folder 'detach')
    if (!$stop -and !$detach) { return $false }
    $null=[MultiVpn.Win32]::Interrupt($AllowDetach -and $detach -and !$stop)
    if (!$Process.WaitForExit(4500)) { $Process.Kill(); $Process.WaitForExit() }
    return $true
}

function global:Invoke-MultiVpnOpenConnectConsole([string]$PipeName) {
    Initialize-MultiVpnNative
    if (![MultiVpn.Win32]::PrivateConsole()) { throw 'Для OpenConnect требуется отдельная скрытая консоль.' }
    [MultiVpn.Win32]::IgnoreControl()
    $pipe=[IO.Pipes.NamedPipeClientStream]::new('.',$PipeName,[IO.Pipes.PipeDirection]::InOut)
    $request=$null; $child=$null
    try {
        $pipe.Connect(8000)
        $reader=[IO.StreamReader]::new($pipe,$script:Utf8)
        $writer=[IO.StreamWriter]::new($pipe,$script:Utf8); $writer.AutoFlush=$true
        $request=ConvertTo-MultiVpnMap ($reader.ReadLine() | ConvertFrom-Json)
        if (!$request) { throw 'Нет параметров запуска OpenConnect.' }
        $engine=$request.Engine; $folder=$request.Folder; $log=$request.Log
        $directory=[IO.Path]::GetDirectoryName($engine)
        $session=$request.Session
        if (!$session) {
            $info=New-MultiVpnProcessInfo $engine (@($request.Arguments)+@('--authenticate',$request.Gateway)) $directory
            $info.EnvironmentVariables['VPNTRAY_SESSION']=$folder
            $info.StandardErrorEncoding=$script:ByteEncoding
            $child=[Diagnostics.Process]::Start($info)
            $stdout=$child.StandardOutput.ReadToEndAsync()
            $buffer=[char[]]::new(2048); $line=[Text.StringBuilder]::new()
            $next=$child.StandardError.ReadAsync($buffer,0,$buffer.Length)
            $last=Get-Date
            while ($true) {
                if (Observe-MultiVpnConsoleStop $folder $child $false) { throw [OperationCanceledException]::new() }
                if ($next.IsCompleted) {
                    $count=$next.GetAwaiter().GetResult()
                    if ($count -eq 0) { break }
                    for($i=0;$i -lt $count;$i++) {
                        if ($buffer[$i] -in @("`r","`n")) {
                            if ($line.Length) { Write-MultiVpnTunnelLog $log (ConvertFrom-MultiVpnOpenConnectOutput $line.ToString()); $null=$line.Clear() }
                        } elseif ($line.Length -lt 4096) { $null=$line.Append($buffer[$i]) }
                    }
                    $last=Get-Date
                    $next=$child.StandardError.ReadAsync($buffer,0,$buffer.Length)
                } elseif (!$child.HasExited -and $line.Length -and ((Get-Date)-$last).TotalMilliseconds -gt 220) {
                    $prompt=(ConvertFrom-MultiVpnOpenConnectOutput $line.ToString()).Trim()
                    if ($prompt) {
                        Send-MultiVpnPipe $writer @{Kind='Prompt';Text=$prompt}
                        $answer=$reader.ReadLineAsync()
                        while (!$answer.IsCompleted -and !$child.HasExited) {
                            if (Observe-MultiVpnConsoleStop $folder $child $false) { throw [OperationCanceledException]::new() }
                            Start-Sleep -Milliseconds 70
                        }
                        if (!$answer.IsCompleted) { throw 'Запрос шлюза завершился до ввода.' }
                        $reply=ConvertTo-MultiVpnMap ($answer.GetAwaiter().GetResult() | ConvertFrom-Json)
                        if (!$reply -or $null -eq $reply.Value) { throw [OperationCanceledException]::new() }
                        [MultiVpn.Win32]::Submit([string]$reply.Value)
                        $reply=$null
                    }
                    $null=$line.Clear()
                } else { Start-Sleep -Milliseconds 50 }
            }
            $child.WaitForExit()
            if ($child.ExitCode -ne 0) { throw "OpenConnect завершил аутентификацию с кодом $($child.ExitCode)." }
            $session=Read-MultiVpnVpnSession $stdout.GetAwaiter().GetResult()
            $child.Dispose(); $child=$null
        }
        Send-MultiVpnPipe $writer @{Kind='Session';Session=$session}
        $arguments=@($request.Arguments)+@('--non-inter','--cookie-on-stdin',"--servercert=$($session.FINGERPRINT)")
        if ($session.RESOLVE) { $arguments+= "--resolve=$($session.RESOLVE)" }
        $info=New-MultiVpnProcessInfo $engine ($arguments+@($session.CONNECT_URL)) $directory
        $info.EnvironmentVariables['VPNTRAY_SESSION']=$folder
        $info.StandardOutputEncoding=$script:ByteEncoding
        $info.StandardErrorEncoding=$script:ByteEncoding
        $info.RedirectStandardInput=$true
        $child=[Diagnostics.Process]::Start($info)
        $child.StandardInput.WriteLine($session.COOKIE)
        $child.StandardInput.Close()
        $recordedAdapter=$false; $readers=@($child.StandardOutput,$child.StandardError)
        $streams=@($readers[0].ReadLineAsync(),$readers[1].ReadLineAsync())
        do {
            for($i=0;$i -lt 2;$i++) {
                if ($streams[$i] -and $streams[$i].IsCompleted) {
                    $rawLine=$streams[$i].GetAwaiter().GetResult()
                    if ($null -eq $rawLine) { $streams[$i]=$null }
                    else {
                        $message=ConvertFrom-MultiVpnOpenConnectOutput $rawLine -MayContainScriptOutput:($i -eq 0)
                        Write-MultiVpnTunnelLog $log $message $session.COOKIE
                        if ($request.Alias -and !$recordedAdapter -and $message -match "Using Wintun device '([A-Za-z0-9_-]+)', index ([0-9]+)" -and $Matches[1] -ieq $request.Alias) {
                            try {
                                $adapter=Read-MultiVpnWintunAdapter $request.Alias ([int]$Matches[2])
                                if ($adapter) {
                                    Write-MultiVpnJson (Join-Path $folder 'device-adapter.json') $adapter
                                    $recordedAdapter=$true
                                }
                            } catch { Write-MultiVpnTunnelLog $log "Учёт устройства: $($_.Exception.Message)" }
                        }
                        $streams[$i]=$readers[$i].ReadLineAsync()
                    }
                }
            }
            if (!$child.HasExited -and (Observe-MultiVpnConsoleStop $folder $child $true)) { break }
            Start-Sleep -Milliseconds 35
        } while (!$child.HasExited -or $streams[0] -or $streams[1])
        $child.WaitForExit()
        return $child.ExitCode
    } catch [OperationCanceledException] {
        if ($writer) { try { Send-MultiVpnPipe $writer @{Kind='Cancelled'} } catch { } }
        return 0
    } catch {
        if ($request) { Write-MultiVpnTunnelLog $request.Log $_.Exception.Message }
        if ($writer) { try { Send-MultiVpnPipe $writer @{Kind='Error';Text=$_.Exception.Message} } catch { } }
        return 1
    } finally {
        if ($child) { if (!$child.HasExited) { $child.Kill(); $child.WaitForExit() }; $child.Dispose() }
        $pipe.Dispose()
    }
}

function global:Receive-MultiVpnServerNotice($Context,[string]$Folder) {
    $path=Join-Path $Folder 'server-notice'
    if (![IO.File]::Exists($path)) { return }
    try {
        $text=[IO.File]::ReadAllText($path,[Text.Encoding]::Unicode)
        [IO.File]::Delete($path)
        if ([string]::IsNullOrWhiteSpace($text)) { return }
        $text=$text -replace '\r\n?',([string][char]10)
        if ($Context.Session.LastNotice -ceq $text) { return }
        $Context.Session.LastNotice=$text
        $Context.Shared.NoticeQueue.Enqueue(@{Profile=$Context.Profile;Text=$text})
    } catch { Write-MultiVpnTunnelLog $Context.Session.Log "Сообщение шлюза: $($_.Exception.Message)" }
}

function global:New-MultiVpnPrivatePipe([string]$Name) {
    $security=[IO.Pipes.PipeSecurity]::new()
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User
    $security.SetAccessRuleProtection($true,$false)
    $security.SetAccessRule([IO.Pipes.PipeAccessRule]::new($sid,[IO.Pipes.PipeAccessRights]::FullControl,'Allow'))
    [IO.Pipes.NamedPipeServerStream]::new($Name,'InOut',1,'Byte','Asynchronous',4096,4096,$security)
}

function global:Set-MultiVpnSessionState($Context,[string]$Status,[string]$Detail) {
    $Context.Session.Status=$Status
    $Context.Session.Detail=$Detail
    Write-MultiVpnTunnelLog $Context.Session.Log $Detail
}

function global:Request-MultiVpnUi($Context,[string]$Kind,$Data,$Process=$null) {
    $reply=[hashtable]::Synchronized(@{Done=$false;Value=$null})
    $Context.Shared.Prompts.Enqueue(@{Kind=$Kind;Data=$Data;Reply=$reply;Profile=$Context.Profile;Session=$Context.Session})
    while (!$reply.Done) {
        if ($Context.Session.Stop.IsSet) { throw [OperationCanceledException]::new() }
        if ($Process -and $Process.HasExited) { throw 'OpenConnect завершился во время запроса.' }
        Start-Sleep -Milliseconds 70
    }
    return $reply.Value
}

function global:Invoke-MultiVpnNetwork($Request) {
    $info=New-MultiVpnProcessInfo $script:WindowsPowerShell @('-NoLogo','-NoProfile','-NonInteractive','-File',$script:ApplicationFile,'-Mode','Network') $script:Root
    $info.CreateNoWindow=$true; $info.RedirectStandardInput=$true
    $process=[Diagnostics.Process]::Start($info)
    try {
        $result=$process.StandardOutput.ReadToEndAsync(); $diagnostic=$process.StandardError.ReadToEndAsync()
        $process.StandardInput.WriteLine((ConvertTo-Json -InputObject $Request -Depth 12 -Compress)); $process.StandardInput.Close()
        if (!$process.WaitForExit(120000)) { $process.Kill(); throw 'Windows не завершила настройку сети.' }
        $output=$result.GetAwaiter().GetResult().Trim()
        if ($process.ExitCode -ne 0) {
            if (!$output) { $output=$diagnostic.GetAwaiter().GetResult().Trim() }
            throw "Ошибка настройки сети Windows. $output"
        }
        return $output
    } finally { $process.Dispose() }
}

function global:Lock-MultiVpnValue($Object,[scriptblock]$Action) {
    [Threading.Monitor]::Enter($Object)
    try { & $Action } finally { [Threading.Monitor]::Exit($Object) }
}

function global:Set-MultiVpnTunnelRoutes($Context,$Snapshot,[string]$Journal,$Worker) {
    $state=$Context.Shared
    $profile=$Context.Profile
    $rules=Lock-MultiVpnValue $state.ConfigLock {
        $settings=Get-MultiVpnRuleSet $state.Config $profile
        $settings.LastAdvertised=@($Snapshot.Routes.Keys | Sort-Object)
        $settings.LastService=@("Gateway:$($Snapshot.Gateway.Text)")+@($Snapshot.Addresses | ForEach-Object {"InterfaceAddress:$($_.Text)"})
        foreach($key in $settings.LastAdvertised) { if (!$settings.Rules.ContainsKey($key)) { $settings.Rules[$key]=$null } }
        Write-MultiVpnJson $state.ConfigPath $state.Config
        $settings
    }
    $pending=@($Snapshot.Routes.Keys | Where-Object { $null -eq $rules.Rules[$_] })
    if ($pending.Count) {
        Set-MultiVpnSessionState $Context 'Connecting' "Новых маршрутов: $($pending.Count)."
        $answers=Request-MultiVpnUi $Context 'NewRoutes' @{Keys=$pending;Profile=$profile} $Worker
        if ($answers) { Lock-MultiVpnValue $state.ConfigLock {
            foreach($key in $answers.Keys) { $rules.Rules[$key]=$answers[$key] }
            Write-MultiVpnJson $state.ConfigPath $state.Config
        } }
    }
    Lock-MultiVpnValue $state.RouteLock {
        if ($Context.Session.Stop.IsSet) { throw [OperationCanceledException]::new() }
        $plan=Lock-MultiVpnValue $state.ConfigLock { New-MultiVpnRoutePlan $Snapshot $rules $state.Config.globalExclusions }
        Assert-MultiVpnNoRouteConflict $profile.name $plan $state.Plans
        $dnsServers=@(foreach($server in $plan.Dns){$server.Address})
        $baseRoutes=@($plan.Routes.Text | Where-Object {$_})
        $netArgs=@{action='apply';journal=$Journal;index=$Snapshot.Index;gateway=$Snapshot.Gateway.Text;addresses=@($Snapshot.Addresses.Text);
            routes=$baseRoutes;hosts=@($plan.Hosts);mtu=$Snapshot.Mtu;dnsSuffix=$Snapshot.Suffix;dns=@()}
        if (!$plan.Names.Count) { $netArgs.dns=@(foreach($dns in $Snapshot.Dns){if(Test-MultiVpnCovered $dns $plan.Routes){$dns.Address}}) }
        $null=Invoke-MultiVpnNetwork $netArgs
        foreach($name in $plan.Names) {
            if ($Context.Session.Stop.IsSet) { throw [OperationCanceledException]::new() }
            $answer=@()
            if ($plan.Dns.Count) {
                $types=@($Snapshot.Addresses | ForEach-Object {if($_.Bytes.Length -eq 4){'A'}else{'AAAA'}} | Select-Object -Unique)
                $result=Invoke-MultiVpnNetwork @{action='resolve';name=$name;servers=$dnsServers;types=$types}
                $answer=@(foreach($ip in @($result | ConvertFrom-Json | Where-Object {$_})) {
                    $network=ConvertTo-MultiVpnPrefix $ip
                    if (!(Test-MultiVpnCovered $network $plan.Exclusions)) { $network }
                })
            }
            $plan.Resolved[$name]=@{Addresses=@($answer.Text | Where-Object {$_});Error=(!$answer.Count)}
            $plan.Routes=@($plan.Routes+$answer | Sort-Object Text -Unique)
            $plan.Hosts=@($plan.Hosts+@($answer.Text | Where-Object {$_}) | Sort-Object -Unique)
            if (!$answer.Count) { Write-MultiVpnTunnelLog $Context.Session.Log "DNS профиля не вернул допустимый адрес для $name." }
        }
        if ($plan.Names.Count) {
            Assert-MultiVpnNoRouteConflict $profile.name $plan $state.Plans
            $finish=@{action='finish';journal=$Journal;index=$Snapshot.Index;addresses=@($Snapshot.Addresses.Text);
                routes=@($plan.Routes.Text | Where-Object {$_ -notin $baseRoutes});hosts=@($plan.Hosts | Where-Object {$_ -notin $baseRoutes});
                names=@($plan.Resolved.Keys | Where-Object {!$plan.Resolved[$_].Error});servers=$dnsServers}
            $null=Invoke-MultiVpnNetwork $finish
        }
        $state.Plans[$profile.name]=$plan
        $Context.Session.Names=$plan.Resolved
        Set-MultiVpnSessionState $Context 'Connected' "Интерфейс $($Snapshot.Interface). Активных маршрутов: $($plan.Routes.Count)."
    }
}


function global:Get-MultiVpnSessionRoot {
    Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'MultiVPN\Sessions'
}

function global:Test-MultiVpnProcessIdentity($Identity) {
    if (!$Identity -or [int]$Identity.Pid -le 0) { return $false }
    try {
        $process=Get-Process -Id ([int]$Identity.Pid) -ErrorAction Stop
        return $process.StartTime.ToUniversalTime().Ticks.ToString() -eq [string]$Identity.Start
    } catch { return $false }
}

function global:New-MultiVpnProcessIdentity($Process) {
    @{Pid=$Process.Id;Start=$Process.StartTime.ToUniversalTime().Ticks.ToString()}
}

function global:Test-MultiVpnWintunId([string]$Id,[string]$Guid) {
    if ($Id -notmatch '^SWD\\WINTUN\\(\{[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\})$') { return $false }
    $identity=[Guid]::Parse($Matches[1])
    $expected=[Guid]::Empty
    return [Guid]::TryParse($Guid,[ref]$expected) -and $identity -eq $expected
}

function global:Read-MultiVpnWintunAdapter([string]$Alias,[int]$Index) {
    $adapter=@(Get-NetAdapter -Name $Alias -IncludeHidden -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -ieq $Alias -and $_.ifIndex -eq $Index -and $_.InterfaceDescription -like 'OpenConnect Tunnel*' -and
        $_.DriverFileName -ieq 'wintun.sys' -and (Test-MultiVpnWintunId $_.PnPDeviceID $_.InterfaceGuid)
    })
    if ($adapter.Count -eq 1) {
        return @{Instance=$adapter[0].PnPDeviceID;Guid=$adapter[0].InterfaceGuid;Index=[int]$adapter[0].ifIndex;Alias=$Alias}
    }
}

function global:Find-MultiVpnAdapterOwner([string]$Folder,[string]$Alias) {
    $hook=[regex]::Escape((Join-Path $Folder 'route-hook.js'))
    $interface=[regex]::Escape($Alias)
    foreach($process in @(Get-CimInstance Win32_Process -Filter "Name='openconnect.exe'" -ErrorAction Stop)) {
        if (![string]::IsNullOrWhiteSpace($process.CommandLine) -and
            $process.CommandLine -match ('--interface='+$interface+'(?=["\s]|$)')) {
            if ($process.CommandLine -match ('--script='+$hook+'(?=["\s]|$)')) { return 'Own' }
            return 'Other'
        }
    }
}

function global:Remove-MultiVpnWintunAdapter($Adapter) {
    if (!(Test-MultiVpnWintunId $Adapter.Instance $Adapter.Guid) -or $Adapter.Alias -notmatch '^[A-Za-z0-9_-]{1,40}$') {
        throw 'Идентификатор Wintun не подтверждён.'
    }
    $device=Get-PnpDevice -InstanceId $Adapter.Instance -ErrorAction SilentlyContinue
    if (!$device) { return $false }
    if ($device.Class -ne 'Net' -or $device.InstanceId -ine $Adapter.Instance -or $device.FriendlyName -notlike 'OpenConnect Tunnel*') {
        throw 'Сетевое устройство не совпало с записанным адаптером OpenConnect.'
    }
    $live=Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object PnPDeviceID -ieq $Adapter.Instance | Select-Object -First 1
    if ($live -and ($live.Name -ine $Adapter.Alias -or $live.DriverFileName -ine 'wintun.sys')) {
        throw 'Имя или драйвер адаптера изменились. Автоматическое удаление отложено.'
    }
    $info=New-MultiVpnProcessInfo (Join-Path $env:SystemRoot 'System32\pnputil.exe') @('/remove-device',$Adapter.Instance) $script:Root
    $info.CreateNoWindow=$true
    $process=[Diagnostics.Process]::Start($info)
    try {
        $output=$process.StandardOutput.ReadToEndAsync()
        $errors=$process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(15000)) { $process.Kill(); throw 'Windows не ответила на запрос удаления адаптера.' }
        $exitCode=$process.ExitCode
        if ($exitCode -ne 0 -and (Get-PnpDevice -InstanceId $Adapter.Instance -ErrorAction SilentlyContinue)) {
            throw "Windows не удалила адаптер Wintun. PnPUtil: $exitCode."
        }
        $null=$output.GetAwaiter().GetResult()
        $null=$errors.GetAwaiter().GetResult()
        for ($i=0;$i -lt 6;$i++) {
            if (!(Get-PnpDevice -InstanceId $Adapter.Instance -ErrorAction SilentlyContinue)) { return $true }
            Start-Sleep -Milliseconds 250
        }
        throw 'Адаптер Wintun ещё зарегистрирован в Windows. Очистка будет повторена.'
    } finally { $process.Dispose() }
}

function global:Remove-MultiVpnSessionFiles([string]$Folder) {
    foreach ($name in @('device-lease.json','device-lease.json.pending','device-adapter.json','device-adapter.json.pending','route-hook.js','route-request','route-request.pending',
        'public-chain.pem','server-notice','server-notice.pending','stop','detach','reconnecting','reconnecting.pending','reconnected','reconnected.pending')) {
        $file=Join-Path $Folder $name
        if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    }
    if (![IO.Directory]::EnumerateFileSystemEntries($Folder).GetEnumerator().MoveNext()) { [IO.Directory]::Delete($Folder) }
}

function global:Close-MultiVpnDeviceSession([string]$Folder,$Lease,[string]$Log,[switch]$Orphan) {
    $folderInfo=Get-Item -LiteralPath $Folder -ErrorAction Stop
    if (($folderInfo.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $folderInfo.Name -notmatch '^MultiVpn-[a-f0-9]{32}$' -or
        $folderInfo.Parent.FullName -ine (Get-MultiVpnSessionRoot) -or $Lease.Alias -notmatch '^[A-Za-z0-9_-]{1,40}$') {
        throw 'Папка состояния MultiVPN не прошла проверку.'
    }
    if ($Orphan -and (Test-MultiVpnProcessIdentity $Lease.Owner)) { return }
    $owner=Find-MultiVpnAdapterOwner $Folder $Lease.Alias
    if ($Orphan -and $owner -eq 'Own') {
        [IO.File]::WriteAllText((Join-Path $Folder 'stop'),'')
        for ($i=0;$i -lt 24 -and $owner -eq 'Own';$i++) {
            Start-Sleep -Milliseconds 250
            $owner=Find-MultiVpnAdapterOwner $Folder $Lease.Alias
        }
    }
    if ($owner) { throw "Адаптер «$($Lease.Alias)» ещё используется OpenConnect. Очистка отложена." }

    $record=Join-Path $Folder 'device-adapter.json'
    if (!$Lease.Adapter -and (Test-Path -LiteralPath $record -PathType Leaf) -and
        !((Get-Item -LiteralPath $record).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        $discovered=Read-MultiVpnJson $record
        if ($discovered.Alias -ieq $Lease.Alias -and (Test-MultiVpnWintunId $discovered.Instance $discovered.Guid)) { $Lease.Adapter=$discovered }
    }
    $request=Join-Path $Folder 'route-request'
    if (!$Lease.Adapter -and (Test-Path -LiteralPath $request -PathType Leaf)) {
        $snapshot=Read-MultiVpnRouteSnapshot $request
        if ($snapshot.Interface -ieq $Lease.Alias) {
            $Lease.Adapter=Read-MultiVpnWintunAdapter $Lease.Alias $snapshot.Index
            if ($Lease.Adapter) { Write-MultiVpnJson (Join-Path $Folder 'device-lease.json') $Lease }
        }
    }
    $journal=Join-Path $Folder 'network-changes.json'
    $problems=[Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $journal -PathType Leaf) {
        try {
            $present=if($Lease.Adapter){Read-MultiVpnWintunAdapter $Lease.Alias $Lease.Adapter.Index}
            $same=$present -and $present.Instance -ieq $Lease.Adapter.Instance
            $otherWorkers=@(Get-CimInstance Win32_Process -Filter "Name='openconnect.exe'" -ErrorAction Stop)
            $null=Invoke-MultiVpnNetwork @{action='cleanup';journal=$journal;skipInterface=(!$same);keepUnderlay=($Orphan -and $otherWorkers.Count -gt 0)}
        } catch { $problems.Add($_.Exception.Message) }
    }
    try {
        if ($Lease.Adapter -and $Lease.Adapter.Alias -ieq $Lease.Alias -and (Remove-MultiVpnWintunAdapter $Lease.Adapter)) {
            Write-MultiVpnTunnelLog $Log "Удалён оставшийся адаптер Wintun «$($Lease.Alias)»."
        }
    } catch { $problems.Add($_.Exception.Message) }
    if ($problems.Count) { throw ($problems -join [Environment]::NewLine) }
    if (!(Test-Path -LiteralPath $journal)) { Remove-MultiVpnSessionFiles $Folder }
}

function global:Clear-MultiVpnDeviceSessions([string]$Log) {
    $root=Get-MultiVpnSessionRoot
    if (!(Test-Path -LiteralPath $root -PathType Container)) { return }
    if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Каталог состояния MultiVPN является ссылкой.' }
    foreach($folder in Get-ChildItem -LiteralPath $root -Directory -Filter 'MultiVpn-*') {
        if (($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $folder.Name -notmatch '^MultiVpn-[a-f0-9]{32}$') { continue }
        $leasePath=Join-Path $folder.FullName 'device-lease.json'
        if (!(Test-Path -LiteralPath $leasePath -PathType Leaf) -or (Get-Item -LiteralPath $leasePath).Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        try {
            $lease=Read-MultiVpnJson $leasePath
            Close-MultiVpnDeviceSession $folder.FullName $lease $Log -Orphan
        } catch { Write-MultiVpnTunnelLog $Log "Очистка устройств: $($_.Exception.Message)" }
    }
}
function global:Invoke-MultiVpnTunnel($Context) {
    Initialize-MultiVpnNative
    $profile=$Context.Profile; $state=$Context.Shared; $session=$Context.Session
    $gatewaySession=$null
    try {
        Test-MultiVpnProfile $profile
        $engine=Get-MultiVpnEngine $state.Config
        $certificate=$null
        if ($profile.certificate) {
            $certificates=@(Find-MultiVpnProfileCertificate $profile.certificate $engine | Sort-Object Expires -Descending)
            if (!$certificates.Count) { throw 'В личном хранилище Windows нет подходящего сертификата с закрытым ключом.' }
            $certificate=if($certificates.Count -eq 1){ $certificates[0] }else{ Request-MultiVpnUi $Context 'Certificate' $certificates }
            if (!$certificate) { throw [OperationCanceledException]::new() }
        }
        while (!$session.Stop.IsSet) {
            $alias=$profile.interfaceName
            $folder=Lock-MultiVpnValue $state.RouteLock {
                Clear-MultiVpnDeviceSessions $session.Log
                if (Get-NetAdapter -Name $alias -IncludeHidden -ErrorAction SilentlyContinue) {
                    throw "Имя «$alias» уже занято сетевым адаптером. Проверьте владельца адаптера в Windows."
                }
                $root=Get-MultiVpnSessionRoot
                $null=[IO.Directory]::CreateDirectory($root)
                if ((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Каталог состояния MultiVPN является ссылкой.' }
                $path=Join-Path $root ('MultiVpn-'+[Guid]::NewGuid().ToString('N'))
                $null=[IO.Directory]::CreateDirectory($path)
                $path
            }
            $lease=@{Alias=$alias;Owner=(New-MultiVpnProcessIdentity ([Diagnostics.Process]::GetCurrentProcess()));Adapter=$null}
            $leasePath=Join-Path $folder 'device-lease.json'
            $journal=Join-Path $folder 'network-changes.json'
            $worker=$null; $pipe=$null; $reconnect=$false
            try {
                Write-MultiVpnJson $leasePath $lease
                $hook=Join-Path $folder 'route-hook.js'
                [IO.File]::WriteAllText($hook,$script:HookSource,[Text.Encoding]::ASCII)
                $arguments=@($profile.additionalArguments | Where-Object {$_})+@('--protocol=anyconnect',"--interface=$alias","--script=$hook",'--verbose')
                foreach($option in @(@('user','username'),@('authgroup','group'),@('useragent','userAgent'),@('mtu','mtu'))) {
                    if ($profile[$option[1]]) { $arguments+="--$($option[0])=$($profile[$option[1]])" }
                }
                if ($profile.disableDtls) { $arguments+='--no-dtls' }; if ($profile.disableIpv6) { $arguments+='--disable-ipv6' }
                if ($certificate) {
                    $public=$certificate.Certificate
                    if ($profile.certificate.includeIntermediateCertificates) { $public=Join-Path $folder 'public-chain.pem'; Write-MultiVpnPublicChain $certificate $public }
                    $arguments+=@("--certificate=$public","--sslkey=$($certificate.Key)")
                }
                $pipeName='MultiVpn-'+[Guid]::NewGuid().ToString('N'); $pipe=New-MultiVpnPrivatePipe $pipeName
                $worker=[MultiVpn.Win32]::StartHidden($script:WindowsPowerShell,(Join-MultiVpnArguments @('-NoLogo','-NoProfile','-File',$script:ApplicationFile,'-Mode','Console','-Value',$pipeName)),$script:Root)
                $wait=$pipe.BeginWaitForConnection($null,$null)
                $timeout=[Diagnostics.Stopwatch]::StartNew()
                while (!$wait.IsCompleted) {
                    if ($session.Stop.IsSet) { throw [OperationCanceledException]::new() }
                    if ($worker.HasExited -or $timeout.ElapsedMilliseconds -gt 10000) { throw 'Служебный режим PowerShell не запустился. Проверьте политику запуска и подпись скрипта.' }
                    Start-Sleep -Milliseconds 60
                }
                $pipe.EndWaitForConnection($wait)
                $reader=[IO.StreamReader]::new($pipe,$script:Utf8); $writer=[IO.StreamWriter]::new($pipe,$script:Utf8); $writer.AutoFlush=$true
                Set-MultiVpnSessionState $Context $(if($gatewaySession){'Reconnecting'}else{'Connecting'}) 'Запуск OpenConnect.'
                Send-MultiVpnPipe $writer @{Engine=$engine;Arguments=$arguments;Folder=$folder;Alias=$alias;Gateway=$profile.gateway;Session=$gatewaySession;Log=$session.Log}
                $next=$reader.ReadLineAsync(); $ready=$false
                while (!$ready) {
                    if ($session.Stop.IsSet) { throw [OperationCanceledException]::new() }
                    if (!$next.IsCompleted) {
                        if ($worker.HasExited) { throw 'OpenConnect завершился до получения сессии.' }
                        Start-Sleep -Milliseconds 65; continue
                    }
                    $line=$next.GetAwaiter().GetResult()
                    if (!$line) { throw 'OpenConnect закрыл служебный канал.' }
                    $message=ConvertTo-MultiVpnMap ($line | ConvertFrom-Json)
                    switch($message.Kind) {
                        'Prompt' { $answer=Request-MultiVpnUi $Context 'Prompt' $message.Text $worker; Send-MultiVpnPipe $writer @{Value=$answer}; $answer=$null }
                        'Session' { $gatewaySession=$message.Session; $ready=$true }
                        'Cancelled' { throw [OperationCanceledException]::new() }
                        'Error' { throw $message.Text }
                        default { throw 'Неизвестный ответ OpenConnect.' }
                    }
                    if (!$ready) { $next=$reader.ReadLineAsync() }
                }
                $configured=$false
                while (!$session.Stop.IsSet -and !$worker.WaitForExit(125)) {
                    Receive-MultiVpnServerNotice $Context $folder
                    if (!$configured -and (Test-Path -LiteralPath (Join-Path $folder 'route-request'))) {
                        $session.Refresh.Reset()
                        $snapshot=Read-MultiVpnRouteSnapshot (Join-Path $folder 'route-request')
                        if ($snapshot.Interface -ine $alias) { throw "OpenConnect выбрал неожиданное имя адаптера «$($snapshot.Interface)»." }
                        for ($i=0;$i -lt 12 -and !$lease.Adapter;$i++) {
                            $lease.Adapter=Read-MultiVpnWintunAdapter $alias $snapshot.Index
                            if (!$lease.Adapter) { Start-Sleep -Milliseconds 250 }
                        }
                        if (!$lease.Adapter) { throw "Не удалось подтвердить устройство Wintun «$alias»." }
                        Write-MultiVpnJson $leasePath $lease
                        Set-MultiVpnTunnelRoutes $Context $snapshot $journal $worker
                        $configured=$true
                    }
                    if (Test-Path -LiteralPath (Join-Path $folder 'reconnecting')) { Set-MultiVpnSessionState $Context 'Reconnecting' 'OpenConnect восстанавливает транспорт.'; [IO.File]::Delete((Join-Path $folder 'reconnecting')) }
                    if ((Test-Path -LiteralPath (Join-Path $folder 'reconnected')) -or ($configured -and $session.Refresh.IsSet)) { $reconnect=$true; break }
                }
                if (!$session.Stop.IsSet) { Receive-MultiVpnServerNotice $Context $folder }
                if (!$reconnect -and !$session.Stop.IsSet) {
                    if (!$configured -or $worker.ExitCode -ne 0) { throw 'OpenConnect завершил сеанс. Подробности в журнале.' }
                    break
                }
            } finally {
                if ($worker) {
                    if (!$worker.HasExited) {
                        $signal=if($reconnect -and !$session.Stop.IsSet){'detach'}else{'stop'}
                        [IO.File]::WriteAllText((Join-Path $folder $signal),'')
                        if (!$worker.WaitForExit(7000)) { $worker.Kill(); $worker.WaitForExit() }
                    }
                    $worker.Dispose()
                }
                if ($pipe) { $pipe.Dispose() }
                Lock-MultiVpnValue $state.RouteLock {
                    try {
                        Close-MultiVpnDeviceSession $folder $lease $session.Log
                        Clear-MultiVpnDeviceSessions $session.Log
                    } finally { $state.Plans.Remove($profile.name) }
                }
                $session.Names=@{}
            }
            if (!$reconnect) { break }
        }
        Set-MultiVpnSessionState $Context 'Disconnected' 'Отключено.'
    } catch [OperationCanceledException] { Set-MultiVpnSessionState $Context 'Disconnected' 'Отключено.' }
    catch { Set-MultiVpnSessionState $Context 'Error' $_.Exception.Message }
    finally { $gatewaySession=$null; $session.Finished=$true }
}

function global:Initialize-MultiVpnUi {
    Add-Type -AssemblyName System.Windows.Forms,System.Drawing,PresentationFramework,PresentationCore,WindowsBase,WindowsFormsIntegration,System.Data
}

function global:Read-MultiVpnWindow([string]$Xaml) {
    $reader=[Xml.XmlNodeReader]::new([xml]$Xaml)
    try { [Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Dispose() }
}

function global:Get-MultiVpnConsentOption($Options) {
    if (@($Options).Count -eq 1 -and $Options[0] -match '^\s*(accept|принять)\s*$') { return 0 }
    if (@($Options).Count -eq 2) {
        if ($Options[0] -match '^\s*(accept|принять)\s*$' -and $Options[1] -match '^\s*(decline|reject|отклонить)\s*$') { return 0 }
        if ($Options[1] -match '^\s*(accept|принять)\s*$' -and $Options[0] -match '^\s*(decline|reject|отклонить)\s*$') { return 1 }
    }
    return -1
}

function global:Show-MultiVpnInputWindow($Title,$Label,$Options,$Initial,[bool]$Secret,$Owner,$RequestSession=$null) {
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="510" SizeToContent="Height" MinHeight="165" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="14" Background="#F7F9FC" ResizeMode="NoResize" ShowInTaskbar="False">
 <Grid Margin="24"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TextBlock x:Name="Prompt" TextWrapping="Wrap" Foreground="#1A2A42" Margin="0,0,0,12" FontWeight="SemiBold"/>
  <Grid Grid.Row="1"><TextBox x:Name="Plain" Padding="7"/><PasswordBox x:Name="Secret" Padding="7" Visibility="Collapsed"/>
    <ComboBox x:Name="Choices" Padding="6" Visibility="Collapsed"/></Grid>
  <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,17,0,0">
    <Button x:Name="Cancel" Content="Отмена" IsCancel="True" Padding="14,6" Margin="0,0,8,0"/>
    <Button x:Name="Accept" Content="Продолжить" IsDefault="True" Padding="14,6" Background="#D9E7FF"/>
  </StackPanel>
 </Grid>
</Window>
'@
    $dialog=Read-MultiVpnWindow $xaml; $dialog.Title=$Title
    if ($Owner -and $Owner.IsVisible) { $dialog.Owner=$Owner } else { $dialog.WindowStartupLocation='CenterScreen' }
    $dialog.FindName('Prompt').Text=$Label
    $plain=$dialog.FindName('Plain'); $password=$dialog.FindName('Secret'); $combo=$dialog.FindName('Choices')
    $control=$plain
    if ($Options -and $Options.Count) {
        $plain.Visibility='Collapsed'; $combo.Visibility='Visible'; $control=$combo
        foreach($option in $Options) { $null=$combo.Items.Add([string]$option) }
        $combo.SelectedIndex=0
    } elseif ($Secret) { $plain.Visibility='Collapsed'; $password.Visibility='Visible'; $control=$password }
    else { $plain.Text=[string]$Initial }
    $accept=$dialog.FindName('Accept')
    $focus=$control
    $consent=Get-MultiVpnConsentOption $Options
    if ($consent -ge 0 -and $control -eq $combo) {
        $combo.Visibility='Collapsed'
        $combo.SelectedIndex=$consent
        $accept.Content='Принять'
        $accept.IsDefault=$false
        $decline=$dialog.FindName('Cancel')
        $decline.Content='Отклонить'
        $focus=$decline
        if ($Options.Count -eq 2) {
            $decline.IsCancel=$false
            $decline.Add_Click({$combo.SelectedIndex=1-$consent;$dialog.DialogResult=$true}.GetNewClosure())
            $dialog.Add_PreviewKeyDown({
                param($sender,$eventArgs)
                if ($eventArgs.Key -eq 'Escape') { $eventArgs.Handled=$true; $sender.Close() }
            })
        }
    }
    $dialog.Add_Loaded({$null=$focus.Focus()}.GetNewClosure())
    $accept.Add_Click({$dialog.DialogResult=$true}.GetNewClosure())
    $watch=$null
    if ($RequestSession) {
        $watch=[Windows.Threading.DispatcherTimer]::new(); $watch.Interval=[TimeSpan]::FromMilliseconds(250)
        $watch.Add_Tick({if($RequestSession.Stop.IsSet -or $RequestSession.Finished){$dialog.Close()}}.GetNewClosure()); $watch.Start()
    }
    try {
        if ($dialog.ShowDialog() -ne $true) { return }
        if ($control -eq $combo) { return $combo.SelectedIndex }
        if ($Secret) { return $password.Password }
        return $plain.Text
    } finally { if ($watch) {$watch.Stop()}; $password.Clear() }
}

function global:Show-MultiVpnTextWindow($Title,[string]$Text,[bool]$Editable,$Owner,[switch]$Notice) {
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="780" Height="520" MinWidth="480" MinHeight="300" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" Background="#F7F9FC">
 <Grid Margin="18"><Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TextBox x:Name="Body" FontFamily="Consolas" FontSize="13" AcceptsReturn="True" AcceptsTab="True" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" Padding="8"/>
  <StackPanel Grid.Row="1" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
    <Button x:Name="Cancel" Content="Закрыть" Padding="14,6" Margin="0,0,8,0"/>
    <Button x:Name="Save" Content="Сохранить" Padding="14,6" Background="#D9E7FF"/>
  </StackPanel>
 </Grid>
</Window>
'@
    $dialog=Read-MultiVpnWindow $xaml; $dialog.Title=$Title
    if ($Owner -and $Owner.IsVisible) { $dialog.Owner=$Owner } else { $dialog.WindowStartupLocation='CenterScreen' }
    $body=$dialog.FindName('Body'); $body.Text=$Text; $body.IsReadOnly=!$Editable
    if ($Notice) {
        $body.FontFamily=[Windows.Media.FontFamily]::new('Segoe UI')
        $body.TextWrapping='Wrap'
        $body.HorizontalScrollBarVisibility='Disabled'
        $dialog.FindName('Save').Visibility='Collapsed'
        $dialog.FindName('Cancel').Add_Click({ $dialog.Close() }.GetNewClosure())
        $dialog.Add_PreviewKeyDown({
            param($sender,$eventArgs)
            if ($eventArgs.Key -eq 'Escape') { $eventArgs.Handled=$true; $sender.Close() }
        })
        [Windows.Forms.Integration.ElementHost]::EnableModelessKeyboardInterop($dialog)
        return $dialog
    }
    $dialog.FindName('Cancel').IsCancel=$true
    $save=$dialog.FindName('Save'); $save.Visibility=if($Editable){'Visible'}else{'Collapsed'}
    $save.Add_Click({$dialog.DialogResult=$true}.GetNewClosure())
    if ($dialog.ShowDialog() -eq $true -and $Editable) { return $body.Text }
}

function global:Get-MultiVpnRouteRows($State,[string]$Filter,$Pending=$null) {
    $kindNames=@{Tunnel='Маршрут';Default='По умолчанию';Exclusion='Исключение';Gateway='Шлюз';InterfaceAddress='Адрес интерфейса'}
    if ($Pending) {
        foreach($key in $Pending.Keys) {
            $kind,$address=$key -split ':',2; $net=ConvertTo-MultiVpnPrefix $address
            [pscustomobject]@{Use=$true;Profile=$Pending.Profile;Key=$key;Manual=$null;Address=$address;Display=$address;Priority=$net.Bits;Kind=$kindNames[$kind];Status='Новый';Sort=$net.Sort;Service=$false}
        }
        return
    }
    foreach($profile in @($State.Config.profiles)) {
        if($Filter -and $Filter -ne $profile.name){continue}
        $rules=Get-MultiVpnRuleSet $State.Config $profile
        $active=$State.Sessions[$profile.name]
        $plan=$State.Plans[$profile.name]
        foreach($key in @($rules.LastService)+@($rules.Rules.Keys)) {
            if(!$key){continue}
            $kind,$address=$key -split ':',2; $net=ConvertTo-MultiVpnPrefix $address
            $service=$kind -in @('Gateway','InterfaceAddress'); $decision=$rules.Rules[$key]
            $use=$service -or $decision -eq $true -or ($null -eq $decision -and $kind -eq 'Exclusion')
            $status=if($service){'Служебный'}elseif($null -eq $decision -and $key -in $rules.LastAdvertised){'Новый'}elseif(!$use){'Отключён'}
                elseif($plan -and (($kind -eq 'Exclusion') -or (Test-MultiVpnCovered $net $plan.Routes))){'Активен'}else{'Включено'}
            [pscustomobject]@{Use=$use;Profile=$profile;Key=$key;Manual=$null;Address=$address;Display=$address;Priority=$net.Bits;Kind=$kindNames[$kind];Status=$status;Sort=$net.Sort;Service=$service}
        }
        foreach($rule in @($rules.Manual | Where-Object {$_})) {
            New-MultiVpnManualRow $profile $rule $active $plan
        }
    }
    if (!$Filter -or $Filter -eq '$global') {
        foreach($rule in @($State.Config.globalExclusions | Where-Object {$_})) { New-MultiVpnManualRow $null $rule $null $null }
    }
}

function global:New-MultiVpnManualRow($Profile,$Rule,$Session,$Plan) {
    $net=$null; $resolved=$null
    try {$net=ConvertTo-MultiVpnPrefix $Rule.Address} catch { if($Session){$resolved=$Session.Names[$Rule.Address]} }
    $display=$Rule.Address; $sort='z'+$Rule.Address; $priority=''
    if ($resolved -and $resolved.Addresses.Count) { $display+="`n"+($resolved.Addresses -join "`n"); $net=ConvertTo-MultiVpnPrefix $resolved.Addresses[0] }
    if ($net) { $priority=$net.Bits; $sort=$net.Sort }
    $status=if(!$Rule.Use){'Отключён'}elseif($resolved -and $resolved.Error){'Ошибка DNS'}
        elseif(!$Profile -or ($Plan -and $Rule.Kind -eq 'Exclusion') -or ($Plan -and $net -and (Test-MultiVpnCovered $net $Plan.Routes))){'Действует'}else{'Включено'}
    [pscustomobject]@{Use=[bool]$Rule.Use;Profile=$Profile;Key=$null;Manual=$Rule;Address=$Rule.Address;Display=$display;Priority=$priority;
        Kind=$(if($Rule.Kind -eq 'Exclusion'){'Исключение'}else{'Маршрут'});Status=$status;Sort=$sort;Service=$false}
}

function global:Show-MultiVpnRuleEditor($State,$Row,$InitialProfile,$Owner) {
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="560" SizeToContent="Height" MinHeight="255" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="14" Background="#F7F9FC" ResizeMode="NoResize">
 <Grid Margin="22"><Grid.ColumnDefinitions><ColumnDefinition Width="115"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
 <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
 <TextBlock Text="Профиль" VerticalAlignment="Center"/><ComboBox x:Name="Profile" Grid.Column="1" Margin="0,4" Padding="6"/>
 <TextBlock Grid.Row="1" Text="Адрес" VerticalAlignment="Center"/><TextBox x:Name="Address" Grid.Row="1" Grid.Column="1" Margin="0,4" Padding="6"/>
 <TextBlock Grid.Row="2" Text="Тип" VerticalAlignment="Center"/><ComboBox x:Name="Kind" Grid.Row="2" Grid.Column="1" Margin="0,4" Padding="6"><ComboBoxItem Content="Маршрут"/><ComboBoxItem Content="Исключение"/></ComboBox>
 <CheckBox x:Name="Apply" Grid.Row="3" Grid.Column="1" Content="Применять" Margin="0,10"/>
 <StackPanel Grid.Row="4" Grid.ColumnSpan="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
 <Button Content="Отмена" IsCancel="True" Padding="14,6" Margin="0,0,8,0"/><Button x:Name="Save" IsDefault="True" Content="Сохранить" Padding="14,6" Background="#D9E7FF"/></StackPanel>
 </Grid>
</Window>
'@
    $window=Read-MultiVpnWindow $xaml; $window.Title=if($Row){'Редактирование маршрута'}else{'Новый маршрут'}
    $window.Owner=$Owner
    $choose=$window.FindName('Profile'); $entry=$window.FindName('Address'); $type=$window.FindName('Kind'); $apply=$window.FindName('Apply')
    $options=@($null)+@($State.Config.profiles)
    $null=$choose.Items.Add('Все VPN')
    foreach($item in $State.Config.profiles){$null=$choose.Items.Add($item.name)}
    $preferred=if($Row){$Row.Profile}else{$InitialProfile}
    if($preferred){$choose.SelectedItem=$preferred.name}else{$choose.SelectedIndex=0}
    $type.SelectedIndex=if($choose.SelectedIndex -eq 0 -or ($Row -and $Row.Kind -eq 'Исключение')){1}else{0}
    $choose.Add_SelectionChanged({if($choose.SelectedIndex -eq 0){$type.SelectedIndex=1}}.GetNewClosure())
    $entry.Text=if($Row){$Row.Address}else{''}; $apply.IsChecked=(!$Row -or $Row.Use)
    $output=[hashtable]::Synchronized(@{Value=$null})
    $window.FindName('Save').Add_Click({
        try {
            $profile=$options[$choose.SelectedIndex]; $kind=if($type.SelectedIndex -eq 1){'Exclusion'}else{'Tunnel'}
            $address=$entry.Text.Trim().TrimEnd('.').ToLowerInvariant()
            if (!$profile -and $kind -ne 'Exclusion'){throw 'Без профиля можно задать только исключение.'}
            $ip=$null
            if ($address.Contains('/') -or [Net.IPAddress]::TryParse($address,[ref]$ip)) { $address=(ConvertTo-MultiVpnPrefix $address).Text }
            elseif($kind -eq 'Exclusion' -or $address -notmatch '^[a-z0-9][a-z0-9.-]{1,251}\.[a-z0-9-]+$' -or [Uri]::CheckHostName($address) -ne 'Dns') { throw 'Укажите IP, подсеть или полное DNS-имя для маршрута.' }
            if(!$profile -and $apply.IsChecked){
                $network=ConvertTo-MultiVpnPrefix $address
                foreach($plan in @($State.Plans.Values)){
                    if(Test-MultiVpnCovered $network (@($plan.Addresses)+@($plan.Gateway))){throw 'Исключение пересекается со служебным адресом.'}
                }
            }
            $saved=if($profile){(Get-MultiVpnRuleSet $State.Config $profile).Manual}else{$State.Config.globalExclusions}
            $id=if($Row -and $Row.Manual){$Row.Manual.Id}else{[Guid]::NewGuid().ToString()}
            if(@($saved | Where-Object {$_.Id -ne $id -and $_.Address -eq $address -and $_.Kind -eq $kind}).Count){throw 'Такое правило уже есть.'}
            $output.Value=@{Profile=$profile;Rule=@{Id=$id;Address=$address;Kind=$kind;Use=[bool]$apply.IsChecked}}
            $window.DialogResult=$true
        } catch { $null=[Windows.MessageBox]::Show($window,$_.Exception.Message,'Маршруты') }
    }.GetNewClosure())
    if ($window.ShowDialog() -eq $true) { return $output.Value }
}

function global:Set-MultiVpnRouteDecision($State,$Row,[bool]$Use) {
    if ($Row.Service) { return }
    if (!$Row.Profile -and $Use) {
        $network=ConvertTo-MultiVpnPrefix $Row.Address
        foreach($plan in @($State.Plans.Values)) {
            if(Test-MultiVpnCovered $network (@($plan.Addresses)+@($plan.Gateway))) { throw 'Исключение пересекается со служебным адресом.' }
        }
    }
    if ($Row.Manual) { $Row.Manual.Use=$Use }
    else { (Get-MultiVpnRuleSet $State.Config $Row.Profile).Rules[$Row.Key]=$Use }
}

function global:Remove-MultiVpnRouteRow($State,$Row) {
    if ($Row.Service) { return }
    if (!$Row.Profile) { $State.Config.globalExclusions=@($State.Config.globalExclusions | Where-Object Id -ne $Row.Manual.Id); return }
    $rules=Get-MultiVpnRuleSet $State.Config $Row.Profile
    if ($Row.Manual) { $rules.Manual=@($rules.Manual | Where-Object Id -ne $Row.Manual.Id) }
    else { $rules.Rules.Remove($Row.Key); $rules.LastAdvertised=@($rules.LastAdvertised | Where-Object {$_ -ne $Row.Key}) }
}

function global:Show-MultiVpnRouteWindow($State,$InitialProfile,$Owner,$Pending=$null) {
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="960" Height="470" MinWidth="720" MinHeight="330" WindowStartupLocation="CenterOwner" FontFamily="Segoe UI" FontSize="14" Background="#F7F9FC">
 <Grid Margin="18"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
 <StackPanel x:Name="Tools" Orientation="Horizontal" Margin="0,0,0,12">
   <TextBlock Text="Профиль" VerticalAlignment="Center" Margin="0,0,8,0"/><ComboBox x:Name="Filter" Width="220" Padding="6" Margin="0,0,10,0"/>
   <Button x:Name="Add" Content="Добавить…" Padding="12,6" Margin="0,0,6,0"/><Button x:Name="Edit" Content="Редактировать…" Padding="12,6" Margin="0,0,6,0"/>
   <Button x:Name="Delete" Content="Удалить" Padding="12,6"/>
 </StackPanel>
 <DataGrid x:Name="Routes" Grid.Row="1" AutoGenerateColumns="False" CanUserAddRows="False" CanUserDeleteRows="False" CanUserSortColumns="False" SelectionMode="Single" HeadersVisibility="Column" RowHeaderWidth="0" GridLinesVisibility="Horizontal" AlternatingRowBackground="#F3F6FB" Background="White" BorderBrush="#CFDAEA">
  <DataGrid.Columns>
   <DataGridTemplateColumn Header="Применять" Width="94"><DataGridTemplateColumn.CellTemplate><DataTemplate>
    <CheckBox IsChecked="{Binding Use, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" IsEnabled="{Binding Editable}" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="6"/>
   </DataTemplate></DataGridTemplateColumn.CellTemplate></DataGridTemplateColumn>
   <DataGridTextColumn Header="Профиль" Binding="{Binding Profile}" Width="*" IsReadOnly="True"/>
   <DataGridTextColumn Header="Адрес" Binding="{Binding Address}" Width="2*" IsReadOnly="True"/>
   <DataGridTextColumn Header="Приоритет" Binding="{Binding Priority}" Width="91" IsReadOnly="True"/>
   <DataGridTextColumn Header="Тип" Binding="{Binding Kind}" Width="*" IsReadOnly="True"/>
   <DataGridTextColumn Header="Состояние" Binding="{Binding Status}" Width="*" IsReadOnly="True"/>
  </DataGrid.Columns>
 </DataGrid>
 <DockPanel Grid.Row="2" LastChildFill="False" Margin="0,12,0,0">
  <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
   <Button x:Name="MarkAll" Content="Отметить все" ToolTip="Отметить доступные строки в текущем списке" Padding="9,4" Margin="0,0,6,0"/>
   <Button x:Name="ClearAll" Content="Снять все" ToolTip="Снять отметки с доступных строк в текущем списке" Padding="9,4"/>
  </StackPanel>
  <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
   <Button x:Name="Cancel" Content="Закрыть" IsCancel="True" Padding="14,6" Margin="0,0,8,0"/>
   <Button x:Name="Save" Content="Сохранить флажки" IsDefault="True" Padding="14,6" Background="#D9E7FF"/>
  </StackPanel>
 </DockPanel>
 </Grid>
</Window>
'@
    $window=Read-MultiVpnWindow $xaml; $window.Title=if($Pending){"$($InitialProfile.name) · Новые маршруты"}else{'Правила маршрутов'}
    if ($Owner -and $Owner.IsVisible) { $window.Owner=$Owner } else { $window.WindowStartupLocation='CenterScreen' }
    $grid=$window.FindName('Routes'); $filter=$window.FindName('Filter'); $cache=@{Rows=@();Result=$null;Rendering=$false}
    $markAll=$window.FindName('MarkAll'); $clearAll=$window.FindName('ClearAll')
    $profiles=@($State.Config.profiles)
    $null=$filter.Items.Add('Все маршруты'); $null=$filter.Items.Add('Все VPN · исключения')
    foreach($profile in $profiles){$null=$filter.Items.Add($profile.name)}
    $filter.SelectedIndex=0
    if($InitialProfile){$filter.SelectedItem=$InitialProfile.name}
    if($Pending){$window.FindName('Tools').Visibility='Collapsed';$window.FindName('Cancel').Content='Пропустить сейчас'}
    $draft=@{}
    $readDraft={
        foreach($view in $grid.ItemsSource){
            if(!$view.Editable){continue}
            $row=$cache.Rows[[int]$view.Id]
            $key=if($row.Manual){$row.Manual.Id}else{(Get-MultiVpnProfileKey $row.Profile)+'|'+$row.Key}
            if($Pending -or [bool]$view.Use -ne $row.Use){$draft[$key]=@{Row=$row;Use=[bool]$view.Use}}else{$draft.Remove($key)}
        }
    }.GetNewClosure()
    $render={
        $selection=if($filter.SelectedIndex -lt 1){''}elseif($filter.SelectedIndex -eq 1){'$global'}else{[string]$filter.SelectedItem}
        $cache.Rows=@(Get-MultiVpnRouteRows $State $selection $Pending | Sort-Object Sort,@{Expression={$_.Priority};Descending=$true})
        $table=[Data.DataTable]::new()
        foreach($column in @('Profile','Address','Priority','Kind','Status')){$null=$table.Columns.Add($column,[string])}
        $null=$table.Columns.Add('Id',[int]);$null=$table.Columns.Add('Use',[bool]);$null=$table.Columns.Add('Editable',[bool])
        for($index=0;$index -lt $cache.Rows.Count;$index++){
            $row=$cache.Rows[$index]; $current=$table.NewRow()
            $current.Id=$index; $current.Profile=if($row.Profile){$row.Profile.name}else{'Все VPN'}
            $current.Address=$row.Display; $current.Priority=[string]$row.Priority; $current.Kind=$row.Kind; $current.Status=$row.Status
            $key=if($row.Manual){$row.Manual.Id}else{(Get-MultiVpnProfileKey $row.Profile)+'|'+$row.Key}
            $current.Use=if($draft.ContainsKey($key)){$draft[$key].Use}else{$row.Use}; $current.Editable=!$row.Service
            $table.Rows.Add($current)
        }
        $grid.ItemsSource=$table.DefaultView
        $hasEditable=@($cache.Rows | Where-Object { !$_.Service }).Count -gt 0
        $markAll.IsEnabled=$hasEditable
        $clearAll.IsEnabled=$hasEditable
    }.GetNewClosure()
    $setFlags={
        param([bool]$Use)
        foreach ($view in $grid.ItemsSource) {
            if ($view.Editable) { $view.Use=$Use }
        }
    }.GetNewClosure()
    $markAll.Add_Click({ & $setFlags $true }.GetNewClosure())
    $clearAll.Add_Click({ & $setFlags $false }.GetNewClosure())
    $filter.Add_SelectionChanged({ & $readDraft; & $render }.GetNewClosure())
    $window.FindName('Save').Add_Click({
        try {
            & $readDraft
            if($Pending){$cache.Result=@{}; foreach($change in $draft.Values){$cache.Result[$change.Row.Key]=$change.Use}}
            else {
                Lock-MultiVpnValue $State.ConfigLock {
                    foreach($change in $draft.Values){Set-MultiVpnRouteDecision $State $change.Row $change.Use}
                    Write-MultiVpnJson $State.ConfigPath $State.Config
                }
                if(@($draft.Values | Where-Object {!$_.Row.Profile}).Count){foreach($active in $State.Sessions.Values){$active.Refresh.Set()}}
            }
            $window.DialogResult=$true
        } catch { $null=[Windows.MessageBox]::Show($window,$_.Exception.Message,'Маршруты') }
    }.GetNewClosure())
    $modify={param($row)
        if($row -and $row.Service){return}
        & $readDraft
        $selected=if($filter.SelectedIndex -eq 1){$null}elseif($filter.SelectedIndex -gt 1){$profiles[$filter.SelectedIndex-2]}else{$InitialProfile}
        $result=Show-MultiVpnRuleEditor $State $row $selected $window
        if (!$result) { return }
        Lock-MultiVpnValue $State.ConfigLock {
            if ($row -and !$row.Manual -and $result.Profile -eq $row.Profile -and $result.Rule.Address -eq $row.Address -and
                ($result.Rule.Kind -eq 'Exclusion') -eq ($row.Kind -eq 'Исключение')) { Set-MultiVpnRouteDecision $State $row $result.Rule.Use }
            else {
                if($row){Remove-MultiVpnRouteRow $State $row}
                if($result.Profile){$set=Get-MultiVpnRuleSet $State.Config $result.Profile; $set.Manual=@($set.Manual | Where-Object {$_})+@($result.Rule)}
                else{$State.Config.globalExclusions=@($State.Config.globalExclusions)+@($result.Rule)}
            }
            Write-MultiVpnJson $State.ConfigPath $State.Config
        }
        if (!$result.Profile -or ($row -and !$row.Profile)) { foreach($active in $State.Sessions.Values){$active.Refresh.Set()} }
        if($row){$key=if($row.Manual){$row.Manual.Id}else{(Get-MultiVpnProfileKey $row.Profile)+'|'+$row.Key};$draft.Remove($key)}
        & $render
    }.GetNewClosure()
    $window.FindName('Add').Add_Click({& $modify $null}.GetNewClosure())
    $window.FindName('Edit').Add_Click({if($grid.SelectedItem){& $modify $cache.Rows[[int]$grid.SelectedItem.Id]}}.GetNewClosure())
    $window.FindName('Delete').Add_Click({
        if(!$grid.SelectedItem){return}
        & $readDraft
        $row=$cache.Rows[[int]$grid.SelectedItem.Id]
        if($row.Service){return}
        Lock-MultiVpnValue $State.ConfigLock { Remove-MultiVpnRouteRow $State $row; Write-MultiVpnJson $State.ConfigPath $State.Config }
        if(!$row.Profile){foreach($active in $State.Sessions.Values){$active.Refresh.Set()}}
        $key=if($row.Manual){$row.Manual.Id}else{(Get-MultiVpnProfileKey $row.Profile)+'|'+$row.Key};$draft.Remove($key)
        & $render
    }.GetNewClosure())
    & $render
    if($window.ShowDialog() -eq $true){return $cache.Result}
}

function global:Start-MultiVpnProfile($State,$Profile) {
    if (!$Profile) { return }
    $previous=$State.Sessions[$Profile.name]
    if ($previous -and !$previous.Collected) { return }
    if ($previous) { $previous.Stop.Dispose();$previous.Refresh.Dispose();$State.Sessions.Remove($Profile.name) }
    $identity=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (!$identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Запустите MultiVPN от имени администратора, чтобы настроить интерфейсы и маршруты.' }
    $null=Get-MultiVpnEngine $State.Config
    Test-MultiVpnProfile $Profile
    $logs=Join-Path $script:Root 'logs'; $null=New-Item -ItemType Directory -Force -Path $logs
    $log=Join-Path $logs ($Profile.interfaceName+'.last.log'); [IO.File]::WriteAllText($log,'',$script:Utf8)
    $session=[hashtable]::Synchronized(@{Status='Connecting';Detail='Запуск OpenConnect.';Finished=$false;Collected=$false;Names=@{};Log=$log;LastNotice=$null;
        Stop=[Threading.ManualResetEventSlim]::new($false);Refresh=[Threading.ManualResetEventSlim]::new($false)})
    $ps=[PowerShell]::Create()
    try {
        $context=@{Shared=$State;Profile=$Profile;Session=$session}
        $null=$ps.AddScript({param($source,$worker) . $source -Mode Library; Invoke-MultiVpnTunnel $worker}.ToString()).AddArgument($script:ApplicationFile).AddArgument($context)
        $session.Worker=$ps; $session.Async=$ps.BeginInvoke()
        $State.Sessions[$Profile.name]=$session
    } catch { $ps.Dispose(); $session.Stop.Dispose(); $session.Refresh.Dispose(); throw }
}

function global:Show-MultiVpnProfileSettings($State,$Profile,$Owner) {
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
 Width="660" Height="525" MinWidth="490" MinHeight="350" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
 FontFamily="Segoe UI" FontSize="14" Background="#F7F9FC">
 <Window.Resources>
  <Style TargetType="Label"><Setter Property="Padding" Value="0,10,0,4"/></Style>
  <Style TargetType="TextBox"><Setter Property="Padding" Value="7,5"/></Style>
  <Style TargetType="CheckBox"><Setter Property="Margin" Value="0,8,0,0"/></Style>
  <Style TargetType="Button"><Setter Property="Padding" Value="14,6"/></Style>
 </Window.Resources>
 <Grid Margin="20">
  <Grid.RowDefinitions><RowDefinition/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TabControl x:Name="Sections" Padding="0">
   <TabItem Header="Подключение">
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
     <StackPanel Margin="16,4,16,16">
      <Label Content="_Имя профиля" Target="{Binding ElementName=ProfileName}"/><TextBox x:Name="ProfileName"/>
      <Label Content="_Адрес VPN-шлюза" Target="{Binding ElementName=Gateway}"/><TextBox x:Name="Gateway"/>
      <Label Content="Имя _интерфейса" Target="{Binding ElementName=InterfaceName}"/><TextBox x:Name="InterfaceName"/>
      <TextBlock Text="До 40 символов: латинские буквы, цифры, дефис и подчёркивание." TextWrapping="Wrap" Foreground="#48566A" Margin="0,4,0,0"/>
      <Label Content="Имя _пользователя" Target="{Binding ElementName=Username}"/><TextBox x:Name="Username"/>
      <Label Content="_Группа входа (если требуется)" Target="{Binding ElementName=AuthGroup}"/>
      <DockPanel>
       <Button x:Name="FetchGroups" DockPanel.Dock="Right" Content="Загрузить группы" Margin="8,0,0,0"/>
       <ComboBox x:Name="AuthGroup" IsEditable="True" IsTextSearchEnabled="False" Padding="7,5"/>
      </DockPanel>
      <TextBlock x:Name="GroupStatus" TextWrapping="Wrap" Foreground="#48566A" Margin="0,4,0,0"/>
     </StackPanel>
    </ScrollViewer>
   </TabItem>
   <TabItem Header="Сертификат">
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
     <StackPanel Margin="16,8,16,16">
      <CheckBox x:Name="UseCertificate" Content="Использовать клиентский сертификат Windows"/>
      <StackPanel IsEnabled="{Binding IsChecked, ElementName=UseCertificate}">
       <Button x:Name="PickCertificate" Content="Выбрать из хранилища Windows…" HorizontalAlignment="Left" Margin="0,12,0,0"/>
       <TextBlock Text="Сертификат для подключения подбирается по издателю и OID шаблона." TextWrapping="Wrap" Foreground="#48566A" Margin="0,6,0,0"/>
       <Label Content="_Издатель" Target="{Binding ElementName=Issuer}"/><TextBox x:Name="Issuer"/>
       <Label Content="_OID шаблона" Target="{Binding ElementName=TemplateOid}"/><TextBox x:Name="TemplateOid"/>
       <CheckBox x:Name="RequireClientAuth" Content="Требовать назначение «Аутентификация клиента»"/>
       <CheckBox x:Name="IncludeChain" Content="Включать промежуточные сертификаты"/>
      </StackPanel>
     </StackPanel>
    </ScrollViewer>
   </TabItem>
   <TabItem Header="Дополнительно">
    <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
     <StackPanel Margin="16,4,16,16">
      <Label Content="_MTU (байты, пусто — автоматически)" Target="{Binding ElementName=Mtu}"/><TextBox x:Name="Mtu" Width="140" HorizontalAlignment="Left"/>
      <Label Content="_User-Agent (необязательно)" Target="{Binding ElementName=UserAgent}"/><TextBox x:Name="UserAgent"/>
      <CheckBox x:Name="NoProxy" Content="Подключаться без прокси"/>
      <CheckBox x:Name="DisableDtls" Content="Отключить DTLS"/>
      <CheckBox x:Name="DisableIpv6" Content="Не запрашивать IPv6"/>
      <Label Content="Другие параметры OpenConnect (по одному на строку)" Target="{Binding ElementName=ExtraArguments}"/>
      <TextBox x:Name="ExtraArguments" FontFamily="Consolas" AcceptsReturn="True" Height="80" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
     </StackPanel>
    </ScrollViewer>
   </TabItem>
  </TabControl>
  <TextBlock x:Name="ValidationMessage" Grid.Row="1" Foreground="#9C2323" TextWrapping="Wrap" Margin="0,8,0,0"/>
  <StackPanel Grid.Row="2" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,12,0,0">
   <Button Content="Отмена" IsCancel="True" Margin="0,0,8,0"/>
   <Button x:Name="Save" Content="Сохранить" IsDefault="True" Background="#D9E7FF"/>
  </StackPanel>
 </Grid>
</Window>
'@
    $window=Read-MultiVpnWindow $xaml
    $window.Title=if($Profile){'Настройки профиля'}else{'Добавление профиля'}
    if ($Owner -and $Owner.IsVisible) { $window.Owner=$Owner } else { $window.WindowStartupLocation='CenterScreen' }

    $fields=@{name='ProfileName';gateway='Gateway';interfaceName='InterfaceName';username='Username';group='AuthGroup';userAgent='UserAgent'}
    foreach ($key in $fields.Keys) { $window.FindName($fields[$key]).Text=[string]$Profile.$key }
    $profileName=$window.FindName('ProfileName')
    $interfaceName=$window.FindName('InterfaceName')
    $suggestion=@{Value=$null}
    $profileName.Add_TextChanged({
        if (![string]::IsNullOrWhiteSpace($interfaceName.Text) -and $interfaceName.Text -cne $suggestion.Value) { return }
        $suggestion.Value=ConvertTo-MultiVpnInterfaceName $profileName.Text
        $interfaceName.Text=$suggestion.Value
    }.GetNewClosure())
    $interfaceName.Add_TextChanged({
        if ($interfaceName.Text -cne $suggestion.Value) { $suggestion.Value=$null }
    }.GetNewClosure())
    if ($Profile.mtu) { $window.FindName('Mtu').Text=[string]$Profile.mtu }
    $arguments=@($Profile.additionalArguments | Where-Object { $_ })
    $window.FindName('NoProxy').IsChecked=(!$Profile -or $arguments -contains '--no-proxy')
    $window.FindName('DisableDtls').IsChecked=([bool]$Profile.disableDtls -or $arguments -contains '--no-dtls')
    $window.FindName('DisableIpv6').IsChecked=([bool]$Profile.disableIpv6 -or $arguments -contains '--disable-ipv6')
    $switches=@('--no-proxy','--no-dtls','--disable-ipv6')
    $window.FindName('ExtraArguments').Text=($arguments | Where-Object { $_ -notin $switches }) -join [Environment]::NewLine

    $rule=$Profile.certificate
    $window.FindName('UseCertificate').IsChecked=[bool]$rule
    $window.FindName('Issuer').Text=[string]$rule.issuer
    $window.FindName('TemplateOid').Text=[string]$rule.templateOid
    $window.FindName('RequireClientAuth').IsChecked=($rule.requireClientAuthentication -ne $false)
    $window.FindName('IncludeChain').IsChecked=[bool]$rule.includeIntermediateCertificates
    Register-MultiVpnGroupDiscovery $window $State
    $validation=$window.FindName('ValidationMessage')
    $window.FindName('PickCertificate').Add_Click({
        $validation.Text=''
        try {
            $rule=Select-MultiVpnCertificateRule $window
            if ($rule) {
                $window.FindName('Issuer').Text=$rule.issuer
                $window.FindName('TemplateOid').Text=$rule.templateOid
            }
        } catch { $validation.Text=$_.Exception.Message }
    }.GetNewClosure())

    $result=@{}
    $window.FindName('Save').Add_Click({
        $validation.Text=''
        $tab=0
        try {
            $updated=if($Profile){$Profile.Clone()}else{@{}}
            foreach ($key in $fields.Keys) { $updated[$key]=$window.FindName($fields[$key]).Text.Trim() }
            $updated.gateway=ConvertTo-MultiVpnGateway $updated.gateway
            Test-MultiVpnProfile $updated -ConnectionOnly

            $tab=1
            $certificate=Read-MultiVpnCertificateSettings $window
            if ($certificate) {
                if ($Profile.certificate) {
                    $stored=$Profile.certificate.Clone()
                    foreach ($key in $certificate.Keys) { $stored[$key]=$certificate[$key] }
                    $certificate=$stored
                }
                $updated.certificate=$certificate
            } else { $updated.Remove('certificate') }

            $tab=2
            $mtuText=$window.FindName('Mtu').Text.Trim()
            $mtu=0
            if ($mtuText -and (![int]::TryParse($mtuText,[ref]$mtu) -or ($mtu -ne 0 -and $mtu -lt 576))) {
                throw 'Введите целое число от 576 для MTU. Пустое поле или 0 означает автоматическое значение.'
            }
            $updated.mtu=$mtu
            $updated.disableDtls=[bool]$window.FindName('DisableDtls').IsChecked
            $updated.disableIpv6=[bool]$window.FindName('DisableIpv6').IsChecked
            $updated.additionalArguments=@(foreach ($line in ($window.FindName('ExtraArguments').Text -split '\r?\n')) {
                $argument=$line.Trim()
                if ($argument -in $switches) { throw 'Для обхода прокси, отключения DTLS и IPv6 используйте флажки выше.' }
                if ($argument) { $argument }
            })
            if ($window.FindName('NoProxy').IsChecked) { $updated.additionalArguments+=@('--no-proxy') }
            Test-MultiVpnProfile $updated

            $tab=0
            Save-MultiVpnProfile $State $Profile $updated
            $result.Profile=$updated
            $window.DialogResult=$true
        } catch {
            $window.FindName('Sections').SelectedIndex=$tab
            $validation.Text=$_.Exception.Message
        }
    }.GetNewClosure())
    $window.Add_Loaded({ $null=$window.FindName('ProfileName').Focus() }.GetNewClosure())
    if ($window.ShowDialog() -eq $true) { $result.Profile }
}

function global:Read-MultiVpnCertificateSettings($Window) {
    if (!$Window.FindName('UseCertificate').IsChecked) { return }
    $issuer=$Window.FindName('Issuer').Text.Trim()
    $oid=$Window.FindName('TemplateOid').Text.Trim()
    if (!$issuer -or $oid -notmatch '^[0-2](\.[0-9]+)+$') {
        throw 'На вкладке «Сертификат» укажите издателя и OID шаблона (числа через точку).'
    }
    @{
        issuer=$issuer; templateOid=$oid
        requireClientAuthentication=[bool]$Window.FindName('RequireClientAuth').IsChecked
        includeIntermediateCertificates=[bool]$Window.FindName('IncludeChain').IsChecked
    }
}

function global:Read-MultiVpnAuthGroups([string]$Text) {
    # OpenConnect prefixes incoming HTTP lines with "< ". Read the form's actual group_list.
    $settings=[Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing='Prohibit'
    $settings.XmlResolver=$null
    $settings.MaxCharactersInDocument=1MB
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($response in [regex]::Matches($Text,'(?m)(?:^< [^\r\n]*(?:\r?\n|$))+')) {
        $body=$response.Value -replace '(?m)^< ',''
        $start=[regex]::Match($body,'(?m)^[ \t]*(?=<\?xml\b|<!DOCTYPE\b|<(?:config-auth|auth)\b)')
        if (!$start.Success) { continue }
        $source=[IO.StringReader]::new($body.Substring($start.Index).Trim())
        $reader=[Xml.XmlReader]::Create($source,$settings)
        try {
            $document=[Xml.XmlDocument]::new()
            $document.XmlResolver=$null
            $document.Load($reader)
            $path="/*[local-name()='config-auth' or local-name()='auth']//*[local-name()='form']/*[local-name()='select' and @name='group_list']/*[local-name()='option']"
            foreach ($option in $document.SelectNodes($path)) {
                $label=$option.InnerText.Trim()
                if ($label -and $label -notmatch '[\x00-\x1f]' -and $seen.Add($label)) { $label }
            }
        } catch [Xml.XmlException] {
            continue
        } finally {
            $reader.Dispose()
            $source.Dispose()
        }
    }
}

function global:Stop-MultiVpnGroupDiscovery($Request) {
    if ($Request.Process) {
        try { if (!$Request.Process.HasExited) { $Request.Process.Kill(); $null=$Request.Process.WaitForExit(1000) } }
        finally { $Request.Process.Dispose(); $Request.Process=$null }
    }
    $Request.Output=$null
    $Request.Diagnostics=$null
    if ($Request.ChainPath) { [IO.File]::Delete($Request.ChainPath); $Request.ChainPath=$null }
}

function global:Register-MultiVpnGroupDiscovery($Window,$State) {
    $gateway=$Window.FindName('Gateway')
    $group=$Window.FindName('AuthGroup')
    $status=$Window.FindName('GroupStatus')
    $sections=$Window.FindName('Sections')
    $save=$Window.FindName('Save')
    $request=@{}
    $timer=[Windows.Threading.DispatcherTimer]::new()
    $timer.Interval=[TimeSpan]::FromMilliseconds(150)

    $gateway.Add_TextChanged({
        $previous=$group.Text
        $group.ItemsSource=$null
        $group.Text=$previous
        $status.Text=''
    }.GetNewClosure())

    $Window.FindName('FetchGroups').Add_Click({
        $status.Text=''
        try {
            $address=ConvertTo-MultiVpnGateway $gateway.Text
            $engine=Get-MultiVpnEngine $State.Config
            $directory=[IO.Path]::GetDirectoryName($engine)
            $arguments=@('--protocol=anyconnect','--authenticate','--non-inter','--verbose','--dump-http-traffic')
            $arguments+=@($Window.FindName('ExtraArguments').Text -split '\r?\n' | ForEach-Object { $_.Trim() } |
                Where-Object { $_ -cmatch '^--(?:(?:proxy|cafile|os|usergroup|resolve|sni)=.+|no-system-trust|no-xmlpost)$' })
            if ($Window.FindName('NoProxy').IsChecked) { $arguments+='--no-proxy' }
            $agent=$Window.FindName('UserAgent').Text.Trim()
            if ($agent) { $arguments+="--useragent=$agent" }
            $rule=Read-MultiVpnCertificateSettings $Window
            if ($rule) {
                $matches=@(Find-MultiVpnProfileCertificate $rule $engine | Sort-Object Expires -Descending)
                if (!$matches.Count) { throw 'В личном хранилище Windows нет сертификата, подходящего для этого профиля.' }
                $index=0
                if ($matches.Count -gt 1) {
                    $labels=@($matches | ForEach-Object { "$($_.Subject) — до $($_.Expires.ToShortDateString())" })
                    $index=Show-MultiVpnInputWindow 'Сертификат Windows' 'Выберите сертификат для загрузки групп.' $labels '' $false $Window
                    if ($null -eq $index) { return }
                }
                $certificate=$matches[$index]
                $public=$certificate.Certificate
                if ($rule.includeIntermediateCertificates) {
                    $request.ChainPath=Join-Path ([IO.Path]::GetTempPath()) ("MultiVpn-groups-$([Guid]::NewGuid().ToString('N')).pem")
                    Write-MultiVpnPublicChain $certificate $request.ChainPath
                    $public=$request.ChainPath
                }
                $arguments+=@("--certificate=$public","--sslkey=$($certificate.Key)")
            }

            $info=New-MultiVpnProcessInfo $engine ($arguments+@($address)) $directory
            $info.CreateNoWindow=$true
            $info.RedirectStandardInput=$true
            $info.StandardErrorEncoding=[Text.Encoding]::GetEncoding(28591)
            $info.EnvironmentVariables['LC_ALL']='C'
            $request.Process=[Diagnostics.Process]::Start($info)
            $request.Process.StandardInput.Close()
            $request.Output=$request.Process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
            $request.Diagnostics=$request.Process.StandardError.ReadToEndAsync()
            $request.Deadline=[Diagnostics.Stopwatch]::StartNew()
            $previous=$group.Text
            $group.ItemsSource=$null
            $group.Text=$previous
            $sections.IsEnabled=$false
            $save.IsEnabled=$false
            $status.Text='Загружаем группы со шлюза…'
            $timer.Start()
        } catch {
            Stop-MultiVpnGroupDiscovery $request
            $status.Text=$_.Exception.Message
        }
    }.GetNewClosure())

    $timer.Add_Tick({
        $complete=$request.Process.HasExited -and $request.Diagnostics.IsCompleted -and $request.Output.IsCompleted
        if (!$complete -and $request.Deadline.Elapsed.TotalSeconds -lt 25) { return }
        $timer.Stop()
        $sections.IsEnabled=$true
        $save.IsEnabled=$true
        try {
            if (!$complete) { throw 'Шлюз не ответил вовремя. Повторите загрузку групп.' }
            $output=ConvertFrom-MultiVpnOpenConnectOutput ($request.Diagnostics.GetAwaiter().GetResult())
            $groups=@(Read-MultiVpnAuthGroups $output)
            if (!$groups.Count) {
                if ($output -match 'certificate verif(?:y|ication) failed|server certificate problem|certificate from VPN server [^\r\n]+ failed verification') {
                    throw 'OpenConnect не удалось проверить сертификат шлюза.'
                }
                if ($request.Process.ExitCode -eq 0 -or $output -match '\*\*\*|User input required') {
                    $status.Text='Шлюз не предложил группы до ввода учётных данных.'
                } else { $status.Text='Не удалось получить группы. Проверьте адрес шлюза, прокси и настройки сертификата.' }
                return
            }
            $previous=$group.Text
            $group.ItemsSource=$groups
            $group.Text=$previous
            $status.Text='Выберите группу из списка.'
            $null=$group.Focus()
            $group.IsDropDownOpen=$true
        } catch { $status.Text=$_.Exception.Message }
        finally { Stop-MultiVpnGroupDiscovery $request }
    }.GetNewClosure())
    $Window.Add_Closed({ $timer.Stop(); Stop-MultiVpnGroupDiscovery $request }.GetNewClosure())
}

function global:Select-MultiVpnCertificateRule($Owner) {
    $store=[Security.Cryptography.X509Certificates.X509Store]::new('My','CurrentUser')
    $store.Open('ReadOnly')
    try {
        $now=Get-Date
        $choices=@(foreach ($certificate in ($store.Certificates | Sort-Object NotAfter -Descending)) {
            if (!$certificate.HasPrivateKey -or $certificate.NotBefore -gt $now -or $certificate.NotAfter -le $now) { continue }
            $extension=$certificate.Extensions['1.3.6.1.4.1.311.21.7']
            if (!$extension) { continue }
            $oid=Get-MultiVpnTemplateOid $extension.RawData
            if (!$oid) { continue }
            $name=$certificate.GetNameInfo('SimpleName',$false)
            @{ Label="$name — до $($certificate.NotAfter.ToString('d')) · $($certificate.Thumbprint.Substring(0,8))"
               issuer=$certificate.Issuer; templateOid=$oid }
        })
    } finally { $store.Close() }
    if (!$choices.Count) { throw 'В личном хранилище Windows нет действующих сертификатов с закрытым ключом и OID шаблона.' }
    $selection=Show-MultiVpnInputWindow 'Сертификат Windows' 'Выберите сертификат для заполнения издателя и OID шаблона.' $choices.Label '' $false $Owner
    if ($null -ne $selection) { $choices[$selection] }
}

function global:Save-MultiVpnProfile($State,$Profile,$Updated) {
    Lock-MultiVpnValue $State.ConfigLock {
        if (@($State.Config.profiles | Where-Object {$_ -ne $Profile -and ($_.name -ieq $Updated.name -or $_.interfaceName -ieq $Updated.interfaceName)}).Count) {
            throw 'Профиль с таким именем или интерфейсом уже существует.'
        }
        $config=$State.Config.Clone()
        if ($Profile) {
            $oldKey=Get-MultiVpnProfileKey $Profile
            $newKey=Get-MultiVpnProfileKey $Updated
            if ($oldKey -ne $newKey -and $config.rules.ContainsKey($oldKey)) {
                if ($config.rules.ContainsKey($newKey)) { throw 'Для новых параметров уже сохранены правила маршрутов.' }
                $config.rules=$config.rules.Clone()
                $config.rules[$newKey]=$config.rules[$oldKey]
                $config.rules.Remove($oldKey)
            }
        }
        $config.profiles=@(foreach ($item in $config.profiles) {
            if ($item -eq $Profile) { $Updated } else { $item }
        })
        if (!$Profile) { $config.profiles+=@($Updated) }
        Write-MultiVpnJson $State.ConfigPath $config
        $State.Config.profiles=$config.profiles
        $State.Config.rules=$config.rules
    }
}

function global:Remove-MultiVpnProfile($State,$Profile) {
    $session=$State.Sessions[$Profile.name]
    if ($session -and !$session.Collected) { throw 'Сначала отключите профиль.' }
    Lock-MultiVpnValue $State.ConfigLock {
        $config=$State.Config.Clone()
        $config.profiles=@($config.profiles | Where-Object { $_ -ne $Profile })
        $config.rules=$config.rules.Clone()
        $config.rules.Remove((Get-MultiVpnProfileKey $Profile))
        Remove-MultiVpnOrphanRules $config
        Write-MultiVpnJson $State.ConfigPath $config
        $State.Config.profiles=$config.profiles
        $State.Config.rules=$config.rules
    }
    if ($session) {
        $session.Stop.Dispose()
        $session.Refresh.Dispose()
        $State.Sessions.Remove($Profile.name)
    }
}

function global:Remove-MultiVpnOrphanRules($Config) {
    if (!$Config.rules.Count) { return }
    $profileKeys=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($profile in $Config.profiles) { $null=$profileKeys.Add((Get-MultiVpnProfileKey $profile)) }
    } catch { return }
    foreach ($key in @($Config.rules.Keys)) {
        if (!$profileKeys.Contains($key)) { $Config.rules.Remove($key) }
    }
}


# Original OpenConnect GUI locks with the surrounding frame and background removed (GPL-2.0-or-later).
# ICO frames are sampled directly from the source at 16, 20, 24, 32, 40 and 48 px.
# https://gitlab.com/openconnect/openconnect-gui/-/tree/f210cb56fe561cd25b1b5bc12bf40c3966a03046/src/images
# https://gitlab.com/openconnect/openconnect-gui/-/blob/f210cb56fe561cd25b1b5bc12bf40c3966a03046/LICENSE.txt
$script:MultiVpnTrayIco = @{
    Idle = 'H4sIAAAAAAAACu1ce4xUVxn/hke3CO7SSBP6SJcWicQ0KdUSTasuSUMbJKk1RMU/JJgoEW1DqxUfMbJYYos1LWlqqGn8Q9m95/24987M7hrRbS1psJWWEqOUtuxSqTXEdFpiGWHZY87MHRiGe2funZl9wf0mv5zcOd/3O9+cOa97z3cPQAaugIULATKwBL41B2ATACxaVL4evALgwByAxYvL14/OA/j5fIAlS8rXeCFA59UAy5cH9tcC5JcBrFgR5C8DuGEVwHIAWAgAS6D8vZVVc2DChHC2iwr+DhX8Xw3wb8LZk7X2iBIPUWJiwrvU7B2CPYdgExNtt8eM/pAKfpwKbohgrxHODl4Awf5h86wOZvTHYW1AaPWg0MoIrT4Zkrc8yHswzDaG/c2N7KWrvx3o3Fmbx5W8I8h7IMoeUdKDGTWYUdf1/Suqyp5DOOU2D1Gyuo7/s6jgzzIpDJPiqFAKCaUcJsUb9jsq+D6rA3WEcDafCv4wEexvVPIzVPJTRLBDVPCf2TxosxgDMDy7Pt564TxGHwEY6QAodJVt7TizCMppZZzZda7mJl4wo7dQwY9SyY9RwUdioax7FDP6iVo+RMm6BP24FutSvvbWn0PwugTjWi1mHB9m9FOY0SLhzCSBtcGM3hHWR/JDgx+Srh6SrjbKc7fkhwY7w6A8d6PVsbrWpl6/E1rlgvF0Ux2d9YFOrh5XAr6NcfmU56rgt/woSke6ekug05DPIfgR+58hig8KLS9aSdk5AlGyL/hfdzXio4LfRjg7a/87ytleRPDdlLPrLRDBdxLOhoL/dpwKfjvEEK7kT7iS41xJEwGbtz0OV9Xv+hwVvJ9J8SZXwjAlTlPJD1PB99g8mCQxpgDDsCIWRuABeK9YOIdCoQD2U8wUYGx2ocRl56vFALCiat7aOA+mVKjgdq1whEnxOpPicEJYmyNUcBbFjxk9GaxvWsHJKH5EyckWxv4KUv5pWj8OwSdbmOsqSPmbrB/M6Egb+u/xKH6mxDXKcz8vXX0mmBcH7HU9SE+TQPeMvbYc0ECEVqeDefzXMXQfDXRPN9Jtkn/nBPP/Kim/9r3/at812nd1I13luXsC3dj8DsEvBm3t3X6MrqqjN88h+HigeyQuP+Hsl5V1KRU8y5VcFKLTRQX3q9awT8XlZ1JcRzg7UbX2PUkYVZajBFa6Vy+c42b0PSp4NyQQN+t/Vrr6n8JVph6sjpv1m1oHYU4/jBm9D3M6SAV/O3huYJ+/HMGcZjGjm60OTKEYY2AEOhKjaLovxE+7ofiZbihCN4xBD4zDthK3XYfZ1deqqnVYr31wOY0FMzqLSUG5kn/lSr4c4MUWUeE5YLkxo5GrUczobW2YBxphZVT5iJKVbVhnNEJaflr/afubhv3PIXhlG+4DGiEtP63/qPnv1kmY/26NXgGUfPg+k8Lu9Yyy8nOxMqR4Lvg+HpQ4VWU7ar9DjPRCTJGu3hHcf5UQ167K/u0q+x1J7YVWO4L7mxKasH+nyv5yLP/dKS7ftFK+l8s+7OWypoLsQP7GuLZ+Pndlta2XyyYuvx+jL/ZjZKrw9QS2a2tsNyctHzO6vGbePCy0XNDITmi1AFFyoMb200nLV57OMMkPMclNBVzJ/crTN0fZSFd9rDxOnbehgh92CGpq5xYzstYh+EzN/H3awWi/Q/DjDsE7AvzCwej5Ul7NfB+295dEXN9/TPveWe17JiGszRN9yKm7Lx+rHjj9EhHsGBHMxMQxzOmXoY1COLsSMXIPZvRpKvhfmBQf2H2b0t6NFKNU8Bcwo08hRtZYXZghYowxIwAdraAA0DXWE/LpLpbRVegZ6xjpGQfYZix6M8YMz7ZFG/ucwuLe6niqa2HGC2Z0Plfyd9LVf5Kufi7As0Krve1EFbfFMFdyjy07hn/fnIS1XhS+F8O/rVPo39ZG/iFKtk7CvWIUUv/S+kvbX9o/0vFlho7PDsFbJ+FZXxRS/9L6S9tfC/1juo8vQqulhLM3k8a7tgHHmBQ2/K+h5IcG5+WHBm/PDQ6srn1+4Gb9nTavGXi57P21fLaMID9xNKLQqrPmeV7deNoYfGtC+Dpb4Ev9m171t3aa/78bprl/m9rpn5/Pdvr5rLkQuSeb58vdfzFftmn/lOfOQpS8Wj3GOwQ/3yyfQ7CqmS/eR5S09I6TQ/BgzRw55hBsw4sSCaLkJofgUzVc+1vxLeB9KGSefKUPOR+Jy2F1rc3FPPiJVv2Trl4a0qbt3uCo9t012YFcpp699t3VQquDERxLoQ1S2kcIXw+NOwQfdQjeE9TzeRD8G4fgvwc6Ybax4w8bSR9y5gitXpFam3ZAaHUoSfuII14ue43QSlywd90EhFbacsEEiJ/PzZWuXk8lt+9CnqV2nyoexqyNdPVXLAdMsPQTlOknaAVixL5DO8ikeFVoaSrgSr5PJf8DFVxYnX6CPg6XqJQ2SwCgAABdMyAtAoANDB7vMCPbWkjNbDNsf7fJmN5SauNbbdoLmQvSYZhdSkego5QWocdU1ZvdY7I3JRur42GXwWUhmNEF0tXPKM/V2vdyFSjP9e37fBOMXE2ZnvXF+pTA/8encC8oCr9N4P/ANPC3FgNx/UeUDEzhs44opP6n9Z+2n7T/puNPOn6m81c6/6brhwhxCB6Ywr3mKMRev6X+p/Wftp8p769p/52h4yeT4qEpiAOoCybFzgTjf4Zwtl662gswUv1uVoBCVX6rGA3hH6nkE86+6hDc9Gl80tW7Q/hfapYvhL8vhH93u/iFVrtD9qHa5r/QCofwp/6n9X+5tB9/hvv/Ugj/0zPc/7bVv5/P7g6JRylkB/JXt8o98PuhWX4++3JIfErb/GdSbIg4KzPy3ci4giixZxCdDuFvOl6nVhyC7wpbUyFKGp471UgQJd+NWK/d0x7vS/tJnf0Ynap5x9ai2IecjzbL24ecG/oxeiuE90w/Rre0y//Sb+D0z4gRcxEoeb0PO9cn9h0711nbME7M6BvQZnGz/n3Kc00E/qc89ztMioYxV33Imas8d7NdX0bx2bLa7X8fcjIORpXzyqLwASI4hyn5AWH0G9XAjG5BBGcdgk/U5cDoNVsWTIA4BC9hUpyqnO81AbB9LNYZsc2Km/W/oH3vRBPvVzfCfyw3TIL0YedGewZ7gjii+hB8Xx92boJJFCLYXMzp3ZjTvYiR8dCxqT7GMac5zOldlgumSGzMlEPxVYSzDUyJZ7iSMrg3rr4XHBda/tHmMSkew5x+zSG46fjVS0lK8UKmHL9kA5guldRsN2a7aSHtNcYGWl2cbhsvpcM9YzYAywx3FcoplAKySocL2NQeEmDTIkC3TcegFKBlDGRsfVfq/f/P3148xmUAAA=='
    Connecting = 'H4sIAAAAAAAACu1cC4gVVRj+Zu/q5iN3QwO1cLfMEhFcE5E02yXTqJAKsayoDEq0DLOHSESuZalZ/91KUhMiE020khZNg6xrJVaaPSRIM71q0svoimVX3Z0/zsy57txxZu687r485/JxmHv+/zv/nDmvOeefA2jojIoKQEMVppYCUwD06mVeb+4M7CoFevc2rxd0AZ7vBlRVmddrKoAeFwIDB0r9vsAHA4Dqapk+AOhXCwwEUAGgCub/ItSWoniBuF4j/g3Ev7pBMyFkXnHQbwAx+0SD0o+9/GaD+IhM3wvi72z4UaYJmSdd6sBMKTPMIe1ymTbTow556Q/yof+glBnjkDZKps3w0L9GyrwP4s6W/0tB/I5Mu85DvwTEW6XcARC/DeLVIP5Z/rfNkPEKxN1A/CyIfwDxaRCfAPFuED9jpMUcmIFUwhuHtzfj4HwgXQZkyk1d0c/0ghnn+pn65pIrfiAeohHvL0nqh0CcLgSNOC1kNfP5XOnANyFAO7JjguJT5RexvowAcTZE3RM6o1zaSFcQf3im/yPu4YJ7pIyQ7Vqg3W2UslM8ZCZKmY0+2rEfvnsD8L0nZWd7yMwIwDdfyoqx8OyZlDlGbJMySR98w0DcJOW3gHgciC+WuNbyvHQQX1WQz+R8Ssq71RGRVueLK39MXAXi/ZLjlJwLrDTSWigwZ5BCtS+k8QiOZTNnkMlkIH5ZLYPGRMbgEuNVbwDVlnFrche0biBeVZLU95Yk9Z9AvMcvNOI9QkfqrfPgPx5hbMvhuOJX5aPqT6u0r3QM/Ec8+PuA+Eb53iFkN8lrL6yWsqfldR8f/dwpqbPMh+xzZ8Ydv6Ft8S8Owf+P1FnvQ/atEPw7pM7fIL7AQ65L3pqAf/4XLfVtA4h7OciU29YsXg3AfxGI/8xrM6KszLIWWAfijCX9GIgrffObeYwG8S8+2pOQGR2IuzmP80H8EIg3W8pZl+svotymGTKtGJgZaZQFRpYr8/F0JbJXVyKLSjSiBjrmGNxiHiZmX7WWeVidWLhsy8Fc51lTktR3JpL6LgHZpkJBI96R40kk9a9BvNZoe97vDlxkDPfIf7jKX5W/qn+q/an+R/W/rTD+DG2B8WdogTnAE3Kv56BNb2tA/GfRPSj/879GRzwvL/+ggfiQRX9eCP2o+R8+x/P/o5Xz54j5z7VxVAXQLYsh/1ttHPcF0L3Jpjs1RP4DbRxiTba7D73uIN5l0x0RIn8NxN/beL4E8WAPnStA/KlNR6zph9u5zV8zyuGUtINkHRVYKPPNrZ9474UFs2GRZT8lCIROsuC+vD8bJtr600IQsrdFzjffhvNAPB7ES0H8FYj/teQn9ry3yzWSGwzZdhKYmdNAWRRkgPLGGodfZdZEeaamsSxdowNzWKBOY04lRNYs1ikEbrH6U/VF+w+mv8mbJUn9407Jpq0CpUk9JfckY4FGvCXHLZBI6p/IdcvC/izED7TAXM8Nj/mwb1Yr2jdL2afKT9U/1T5U/6L6ZzV+qPFXzQ/U/KqdzU/7W3wLWxLi3Vu4/xUOph/ESBCPdeBZKNPCYJoD31iZFtwb0fThtfO5+9MW5hvjwNcjAp+yr22V39g2bt+dbdy+KUWwz+6/XR+Bb3rM9pVI/3cr3+cR+HI++lY/Le/vDgpzbrJxNoK4NgTPpba9OYEvItlm8j7u8Ey+BXHPABw9pY6dZ1EM9l3iMl4elGvGmo8+xV5Hcugf2T4zjwUu/Lpc414py9mK1+U3dW7fRyyOxbbmb0Gcnk9Y7A5UP/zZKHx9343BtvW+fH7D2dgJxJPkcwuyt9ModW43OIodzD24IfIb2s0Oz1742X4kvyEVMoPQQYOxWQIgA6C8HcRZAMIxWC/j9JwIMSc4Je6bNa4zYuHfKuI6aHlxCgkjTqPMiLOoYUu5iT0m8VIy2eoPOwDnRjD3xJdqxOs71zdtyKE0qTeI/4oJa34CiaQuvgFf7msvv9n+l2Ls8+PCighzp7aATcp+Vf6q/qj2q/of1X+q8UuNv2r+oOZvav6p5s/q/UW9f6n3xw71/u60N9LaWBhwHXiSPNegweW8jowlPSoOOPCnLel3hP6mw7yfJQ78O0Pznc3/hgP/khj5i23/CmW/Kv9zuP6sbef2587BsWJpO7J/Z5HL/zUH/r8cz/MJ50vyTZHtv8tlTB8cA7c4g+ikA/fLsdhu5jHOxf5lMXA/6sI9Phbbm883OuFyVullEXj72b7bzuF0LM82P6/PXMppn3FWZ7h6s8+Fc0+stpv5TfWY256U50919emLMa3AGXTTi2C/Jr8j9pqjn5Dnx4ozGe634WE5F/69AMfegr5N4e+hysGXLE4I7pFFsb35Hm62nbkWF44a3C0RzOeQO6M3DgiuS1vE9vx2eL30J/I669cNumwr41rEN8q7XVfIM6eXS1/QozZbm+R9irQXQHx3JP/VDhQMfyE2/ZeEA1NHiXku81yOENcxC0ers+M5uhGnahqFAxanyjNmDMMhyzhcQMTikAARZ4FKETfCcNBihibKO1fu/wP5+BOKxmUAAA=='
    Connected = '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'
    Error = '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'
}

function global:New-MultiVpnTrayGlyph([string]$State) {
    $compressed=[IO.MemoryStream]::new([Convert]::FromBase64String($script:MultiVpnTrayIco[$State]),$false)
    $stream=[IO.MemoryStream]::new()
    try {
        $gzip=[IO.Compression.GZipStream]::new($compressed,[IO.Compression.CompressionMode]::Decompress)
        try { $gzip.CopyTo($stream) } finally { $gzip.Dispose() }
        $stream.Position=0
        $size=[Windows.Forms.SystemInformation]::SmallIconSize
        $icon=[Drawing.Icon]::new($stream,$size.Width,$size.Height)
        try { return $icon.Clone() } finally { $icon.Dispose() }
    } finally { $stream.Dispose(); $compressed.Dispose() }
}

function global:Get-MultiVpnTrayState($Sessions) {
    $active=@($Sessions | Where-Object Status -eq 'Connected').Count
    if (@($Sessions | Where-Object Status -eq 'Error').Count) { return 'Error' }
    if (@($Sessions | Where-Object { $_.Status -in @('Connecting','Reconnecting','Disconnecting') }).Count) { return 'Connecting' }
    if ($active) { return 'Connected' }
    return 'Idle'
}
function global:Open-MultiVpnTray($Config,[string]$Path) {
    Initialize-MultiVpnUi
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Запустите Windows PowerShell с параметром -STA.' }
    $first=$false
    $mutex=[Threading.Mutex]::new($true,'Local\MultiVpn.PowerShell',[ref]$first)
    if (!$first) { $mutex.Dispose(); return }
    $window=$null; $notifyIcon=$null; $timer=$null; $root=$script:Root; $icons=@{}; $startup=$null; $notices=@{}; $noticeWindows=@{}
    $runtime=@{Exit=$false;PromptOpen=$false;LastStatus='';Selected='';Icon='';Tip=''}
    $state=[hashtable]::Synchronized(@{ Config=$Config;ConfigPath=$Path;ConfigLock=[object]::new();RouteLock=[object]::new();
        Sessions=[hashtable]::Synchronized(@{});Plans=[hashtable]::Synchronized(@{});Prompts=[Collections.Concurrent.ConcurrentQueue[object]]::new();NoticeQueue=[Collections.Concurrent.ConcurrentQueue[object]]::new() })
    $xaml=@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" Title="MultiVPN"
 Width="770" Height="470" MinWidth="660" MinHeight="370" WindowStartupLocation="CenterScreen" FontFamily="Segoe UI" FontSize="14" Background="#F1F5FB">
 <Window.Resources><Style TargetType="Button"><Setter Property="Padding" Value="14,7"/><Setter Property="Margin" Value="0,0,8,0"/></Style></Window.Resources>
 <Grid Margin="24"><Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
  <TextBlock x:Name="Summary" Margin="0,0,0,14" Foreground="#4C6484"/>
  <ListBox x:Name="Profiles" Grid.Row="1" BorderBrush="#CFDAEA" Background="White" Padding="4" FontSize="15"/>
  <TextBlock x:Name="Detail" Grid.Row="2" TextWrapping="Wrap" MinHeight="36" Margin="0,8,0,8" Foreground="#334B69"/>
  <StackPanel Grid.Row="3"><WrapPanel Margin="0,0,0,8"><Button x:Name="Connect" Content="Подключить" Background="#D7E7FF"/>
   <Button x:Name="Disconnect" Content="Отключить"/><Button x:Name="Routes" Content="Правила маршрутов…"/>
   <Button x:Name="Log" Content="Журнал"/><Button x:Name="Notice" Content="Сообщение сервера…" Visibility="Collapsed"/></WrapPanel>
   <WrapPanel><Button x:Name="AddProfile" Content="Добавить профиль…"/><Button x:Name="EditProfile" Content="Настроить профиль…"/>
    <Button x:Name="RemoveProfile" Content="Удалить профиль"/><Button x:Name="Engine" Content="OpenConnect…"/></WrapPanel>
  </StackPanel>
 </Grid>
</Window>
'@
    try {
        $window=Read-MultiVpnWindow $xaml
        [Windows.Forms.Integration.ElementHost]::EnableModelessKeyboardInterop($window)
        $list=$window.FindName('Profiles')
        Initialize-MultiVpnNative
        foreach($key in @('Idle','Connected','Connecting','Error')) { $icons[$key]=New-MultiVpnTrayGlyph $key }
        $notifyIcon=[Windows.Forms.NotifyIcon]::new(); $notifyIcon.Icon=$icons.Idle; $notifyIcon.Text='MultiVPN'
        $menu=[Windows.Forms.ContextMenuStrip]::new()
        $open=$menu.Items.Add('Открыть MultiVPN'); $exit=$menu.Items.Add('Выход'); $notifyIcon.ContextMenuStrip=$menu
        $open.Add_Click({$window.Show(); $null=$window.Activate()}.GetNewClosure())
        $notifyIcon.Add_DoubleClick({$window.Show(); $null=$window.Activate()}.GetNewClosure())
        $statusLabels=@{Connecting='Подключается';Connected='Подключён';Reconnecting='Восстанавливается';Disconnected='Отключён';Error='Ошибка';Disconnecting='Отключается'}
        $showNotice={
            param($Profile,[string]$Text)
            $key=Get-MultiVpnProfileKey $Profile
            $title="Сообщение от сервера — $($Profile.name)"
            try {
                $dialog=$noticeWindows[$key]
                if (!$dialog) {
                    $dialog=Show-MultiVpnTextWindow $title $Text $false $window -Notice
                    # The nested closure needs a local reference to the shared table.
                    $openNotices=$noticeWindows
                    $dialog.Add_Closed({ $openNotices.Remove($key) }.GetNewClosure())
                    $noticeWindows[$key]=$dialog
                } else {
                    $dialog.Title=$title
                    $dialog.FindName('Body').Text=$Text
                }
                if (!$dialog.IsVisible) { $dialog.Show() }
                $null=$dialog.Activate()
            } catch {
                $log=Join-Path $root ('logs\'+$Profile.interfaceName+'.last.log')
                Write-MultiVpnTunnelLog $log "Окно сообщения шлюза: $($_.Exception.Message)"
            }
        }.GetNewClosure()
        $render={param([bool]$Force,[string]$PreferredProfile)
            $current=if($PreferredProfile){$PreferredProfile}elseif($list.SelectedItem){$list.SelectedItem.Tag.name}else{$runtime.Selected}
            $caption=@(foreach($profile in $state.Config.profiles){
                $active=$state.Sessions[$profile.name]
                $status=if($active){$active.Status}else{'Disconnected'}
                "$($profile.name) · $($statusLabels[$status])"
            })
            $signature=$caption -join "`n"
            if($Force -or $signature -ne $runtime.LastStatus){
                $list.Items.Clear(); $index=0
                foreach($profile in $state.Config.profiles){
                    $item=[Windows.Controls.ListBoxItem]::new(); $item.Content=$caption[$index]; $item.Tag=$profile
                    $item.Padding=[Windows.Thickness]::new(9,8,9,8); $null=$list.Items.Add($item)
                    if($profile.name -eq $current){$list.SelectedItem=$item}; $index++
                }
                if($list.SelectedIndex -lt 0 -and $list.Items.Count){$list.SelectedIndex=0}
                $runtime.LastStatus=$signature
            }
            $selection=if($list.SelectedItem){$list.SelectedItem.Tag}else{$null}
            $session=if($selection){$state.Sessions[$selection.name]}else{$null}
            $window.FindName('Detail').Text=if($session){$session.Detail}else{''}
            $window.FindName('Connect').IsEnabled=($null -ne $selection -and (!$session -or $session.Finished))
            $window.FindName('Disconnect').IsEnabled=($null -ne $session -and !$session.Finished -and !$session.Stop.IsSet)
            $window.FindName('EditProfile').IsEnabled=($null -ne $selection -and (!$session -or $session.Collected))
            $window.FindName('RemoveProfile').IsEnabled=($null -ne $selection -and (!$session -or $session.Collected))
            $window.FindName('Log').IsEnabled=($null -ne $selection)
            $window.FindName('Notice').Visibility=if($selection -and $notices.ContainsKey((Get-MultiVpnProfileKey $selection))){'Visible'}else{'Collapsed'}
            $count=@($state.Sessions.Values | Where-Object Status -eq 'Connected').Count
            $window.FindName('Summary').Text="Подключено: $count"
            $iconState=Get-MultiVpnTrayState @($state.Sessions.Values)
            if($runtime.Icon -ne $iconState) { $runtime.Icon=$iconState; $notifyIcon.Icon=$icons[$iconState] }
            $tip=@(foreach($profile in $state.Config.profiles) {
                $current=$state.Sessions[$profile.name]
                if($current -and $current.Status -ne 'Disconnected') { "$($profile.name): $($statusLabels[$current.Status])" }
            }) -join [Environment]::NewLine
            if (!$tip) { $tip='MultiVPN · VPN отключены' }
            if ($tip.Length -gt 63) {
                $length=if ([char]::IsHighSurrogate($tip[61])) { 61 } else { 62 }
                $tip=$tip.Substring(0,$length).TrimEnd()+"…"
            }
            if ($runtime.Tip -ne $tip) { $runtime.Tip=$tip; $notifyIcon.Text=$tip }
        }.GetNewClosure()
        $list.Add_SelectionChanged({if($list.SelectedItem){$runtime.Selected=$list.SelectedItem.Tag.name}}.GetNewClosure())
        $window.FindName('Connect').Add_Click({try { if($list.SelectedItem){Start-MultiVpnProfile $state $list.SelectedItem.Tag; & $render $true} }
            catch {$null=[Windows.MessageBox]::Show($window,$_.Exception.Message,'MultiVPN') }}.GetNewClosure())
        $window.FindName('Disconnect').Add_Click({if($list.SelectedItem){$session=$state.Sessions[$list.SelectedItem.Tag.name];if($session){$session.Status='Disconnecting';$session.Stop.Set()}}}.GetNewClosure())
        $window.FindName('Routes').Add_Click({ $null=Show-MultiVpnRouteWindow $state $(if($list.SelectedItem){$list.SelectedItem.Tag}) $window }.GetNewClosure())
        $window.FindName('Notice').Add_Click({
            if ($list.SelectedItem) {
                $profile=$list.SelectedItem.Tag
                $text=$notices[(Get-MultiVpnProfileKey $profile)]
                if ($text) { & $showNotice $profile $text }
            }
        }.GetNewClosure())
        $window.FindName('Log').Add_Click({
            if($list.SelectedItem){$log=Join-Path $root ('logs\'+$list.SelectedItem.Tag.interfaceName+'.last.log')
                $text=if(Test-Path -LiteralPath $log){Get-Content -LiteralPath $log -Raw -Encoding UTF8}else{'Журнал ещё не создан.'}
                $null=Show-MultiVpnTextWindow 'Журнал подключения' $text $false $window}
        }.GetNewClosure())
        $editProfile={
            param($profile)
            try {
                $saved=Show-MultiVpnProfileSettings $state $profile $window
                if ($saved) { & $render $true $saved.name }
            } catch { $null=[Windows.MessageBox]::Show($window,$_.Exception.Message,'MultiVPN') }
        }.GetNewClosure()
        $window.FindName('AddProfile').Add_Click({ & $editProfile $null }.GetNewClosure())
        $window.FindName('EditProfile').Add_Click({ if ($list.SelectedItem) { & $editProfile $list.SelectedItem.Tag } }.GetNewClosure())
        $window.FindName('RemoveProfile').Add_Click({if($list.SelectedItem){
            $selection=$list.SelectedItem.Tag
            if([Windows.MessageBox]::Show($window,"Удалить профиль $($selection.name) и его правила маршрутов?",'MultiVPN','YesNo') -eq 'Yes'){
                try {
                    Remove-MultiVpnProfile $state $selection
                    $key=Get-MultiVpnProfileKey $selection
                    $notices.Remove($key)
                    if ($noticeWindows[$key]) { $noticeWindows[$key].Close() }
                    & $render $true
                } catch { $null=[Windows.MessageBox]::Show($window,$_.Exception.Message,'MultiVPN') }
            }
        }}.GetNewClosure())
        $window.FindName('Engine').Add_Click({
            $value=Show-MultiVpnInputWindow 'OpenConnect' 'Путь к openconnect.exe' @() $state.Config.openConnectPath $false $window
            if($value){Lock-MultiVpnValue $state.ConfigLock {$state.Config.openConnectPath=Get-MultiVpnStoredEnginePath $value;Write-MultiVpnJson $state.ConfigPath $state.Config}}
        }.GetNewClosure())
        $window.Add_Closing({param($sender,$eventArgs) if(!$runtime.Exit){$eventArgs.Cancel=$true;$window.Hide()}}.GetNewClosure())
        $exit.Add_Click({
            $notifyIcon.Visible=$false; $runtime.Exit=$true
            foreach ($dialog in @($noticeWindows.Values)) { $dialog.Close() }
            foreach($session in @($state.Sessions.Values)){$session.Stop.Set()}
            $window.Hide()
        }.GetNewClosure())
        $timer=[Windows.Forms.Timer]::new(); $timer.Interval=180
        $timer.Add_Tick({
            foreach($name in @($state.Sessions.Keys)){
                $session=$state.Sessions[$name]
                if(!$session.Collected -and $session.Async.IsCompleted){
                    try{$null=$session.Worker.EndInvoke($session.Async)}catch{$session.Status='Error';$session.Detail=$_.Exception.Message;Write-MultiVpnTunnelLog $session.Log $session.Detail}
                    $session.Worker.Dispose();$session.Collected=$true;$session.Finished=$true
                }
                if($session.Collected -and ($session.Status -ne 'Error' -or $runtime.Exit)){
                    $session.Stop.Dispose();$session.Refresh.Dispose();$state.Sessions.Remove($name)
                }
            }
            if($startup.Worker -and $startup.Result.IsCompleted) {
                try { $null=$startup.Worker.EndInvoke($startup.Result) }
                catch { Write-MultiVpnTunnelLog $startup.Log $_.Exception.Message }
                finally { $startup.Worker.Dispose(); $startup.Worker=$null }
            }
            if($runtime.Exit -and !$state.Sessions.Count -and !$startup.Worker){$timer.Stop();$window.Close();[Windows.Forms.Application]::ExitThread();return}
            & $render $false
            $prompt=$null
            if (!$runtime.Exit -and !$runtime.PromptOpen -and $state.Prompts.IsEmpty) {
                $notice=$null
                if ($state.NoticeQueue.TryDequeue([ref]$notice) -and $state.Config.profiles -contains $notice.Profile) {
                    $notices[(Get-MultiVpnProfileKey $notice.Profile)]=$notice.Text
                    & $showNotice $notice.Profile $notice.Text
                    & $render $false
                }
            }
            if(!$runtime.PromptOpen -and $state.Prompts.TryDequeue([ref]$prompt)){
                if($prompt.Session.Finished -or $prompt.Session.Stop.IsSet){$prompt.Reply.Done=$true;return}
                $runtime.PromptOpen=$true
                try{
                    $window.Show();$null=$window.Activate();$reply=$null
                    switch($prompt.Kind){
                        'NewRoutes' {$reply=Show-MultiVpnRouteWindow $state $prompt.Profile $window $prompt.Data}
                        'Certificate' {
                            $labels=@($prompt.Data | ForEach-Object {"$($_.Subject) · $($_.Expires.ToShortDateString())"})
                            $choice=Show-MultiVpnInputWindow $prompt.Profile.name 'Выберите сертификат Windows' $labels '' $false $window $prompt.Session
                            if($null -ne $choice){$reply=$prompt.Data[[int]$choice]}
                        }
                        'Prompt' {
                            $label=$prompt.Data; $choices=@()
                            if($label -match '\[([^\[\]]+\|[^\[\]]+|accept|принять)\]\s*:\s*$'){$choices=@($Matches[1] -split '\|')}
                            $account=$label -match '(?i)^\s*(username|login|user name|логин|имя пользователя)\b'
                            $answer=Show-MultiVpnInputWindow $prompt.Profile.name $label $choices $prompt.Profile.username (!$account -and !$choices.Count) $window $prompt.Session
                            if($null -ne $answer -and $choices.Count){$reply=$choices[[int]$answer]}else{$reply=$answer}
                        }
                    }
                    $prompt.Reply.Value=$reply
                } catch { Write-MultiVpnTunnelLog $prompt.Session.Log $_.Exception.Message }
                finally { $prompt.Reply.Done=$true; $runtime.PromptOpen=$false }
            }
        }.GetNewClosure())
        $startup=@{Worker=$null;Result=$null;Log=(Join-Path $root 'logs\device-cleanup.log')}
        $identity=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        if ((Test-Path -LiteralPath (Get-MultiVpnSessionRoot)) -and $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $null=New-Item -ItemType Directory -Force -Path (Join-Path $root 'logs')
            $startup.Worker=[PowerShell]::Create()
            $null=$startup.Worker.AddScript({
                param($file,$shared,$log)
                . $file -Mode Library
                Lock-MultiVpnValue $shared.RouteLock { Clear-MultiVpnDeviceSessions $log }
            }.ToString()).AddArgument($script:ApplicationFile).AddArgument($state).AddArgument($startup.Log)
            $startup.Result=$startup.Worker.BeginInvoke()
        }
        & $render $true
        $notifyIcon.Visible=$true
        $timer.Start()
        [Windows.Forms.Application]::Run()
    } finally {
        foreach ($dialog in @($noticeWindows.Values)) { $dialog.Close() }
        if($notifyIcon){$notifyIcon.Visible=$false;$notifyIcon.Dispose()}
        if($timer){$timer.Stop();$timer.Dispose()}
        foreach($icon in $icons.Values) { $icon.Dispose() }
        if($startup -and $startup.Worker) { $startup.Worker.Dispose() }
        $mutex.ReleaseMutex();$mutex.Dispose()
    }
}

function global:Install-MultiVpnLauncher {
    $programs=[Environment]::GetFolderPath('Programs')
    $link=Join-Path $programs 'MultiVPN.lnk'
    $temporaryLink=Join-Path $programs ('MultiVPN-{0}.lnk' -f [Guid]::NewGuid().ToString('N'))
    try {
        $shell=New-Object -ComObject WScript.Shell
        $shortcut=$shell.CreateShortcut($temporaryLink)
        $shortcut.TargetPath=$script:WindowsPowerShell
        $shortcut.Arguments='-NoLogo -NoProfile -STA -WindowStyle Hidden -File "{0}"' -f $script:ApplicationFile
        $shortcut.WorkingDirectory=$script:Root
        $shortcut.WindowStyle=7
        $shortcut.Description='MultiVPN · OpenConnect'
        $shortcut.Save()

        # MS-SHLLINK: LinkFlags starts at 0x14. SLDF_RUNAS_USER selects elevated launch.
        $bytes=[IO.File]::ReadAllBytes($temporaryLink)
        if ($bytes.Length -lt 0x4c -or [BitConverter]::ToUInt32($bytes,0) -ne 0x4c) {
            throw 'Invalid Windows shortcut header.'
        }
        $flags=[BitConverter]::ToUInt32($bytes,0x14) -bor 0x2000
        [BitConverter]::GetBytes([uint32]$flags).CopyTo($bytes,0x14)
        [IO.File]::WriteAllBytes($temporaryLink,$bytes)
        if ([IO.File]::Exists($link)) {
            [IO.File]::Replace($temporaryLink,$link,[System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporaryLink,$link)
        }
    } finally {
        [IO.File]::Delete($temporaryLink)
    }
    return $link
}

function global:Invoke-MultiVpnChecks {
    Initialize-MultiVpnNative
    if (![MultiVpn.Win32]::Quote('C:\a b\').Equals('"C:\a b\\"')) { throw 'Windows argument escaping failed.' }
    $wide=ConvertTo-MultiVpnPrefix '10.0.0.0/8'; $hostRoute=ConvertTo-MultiVpnPrefix '10.22.151.10'
    if (!(Test-MultiVpnOverlap $wide $hostRoute) -or (Test-MultiVpnCovered $hostRoute @(Remove-MultiVpnPrefix $wide $hostRoute))) { throw 'Excluded IPv4 host still covered.' }
    $v6=ConvertTo-MultiVpnPrefix '2001:db8::/32';$v6Host=ConvertTo-MultiVpnPrefix '2001:db8::6'
    if (!(Test-MultiVpnOverlap $v6 $v6Host) -or (Test-MultiVpnCovered $v6Host @(Remove-MultiVpnPrefix $v6 $v6Host))) { throw 'Excluded IPv6 host still covered.' }
    $profile=@{name='Research';interfaceName='test_vpn';gateway='https://vpn.example.test/'}
    $snap=[pscustomobject]@{Gateway=(ConvertTo-MultiVpnPrefix '192.0.2.1');Addresses=@(ConvertTo-MultiVpnPrefix '10.19.90.4');
        Routes=@{"Tunnel:$($wide.Text)"=$wide};Dns=@($hostRoute);Suffix='';Mtu=1300}
    $cfg=New-MultiVpnConfig; $rules=Get-MultiVpnRuleSet $cfg $profile
    $rules.Rules["Tunnel:$($wide.Text)"]=$false
    $rules.Manual=@(@{Id='name';Address='rdp.example.test';Kind='Tunnel';Use=$true})
    $scope=New-MultiVpnRoutePlan $snap $rules @()
    if ($scope.Routes.Count -ne 1 -or $scope.Routes[0].Text -ne $hostRoute.Text) { throw 'DNS host route was not prepared.' }
    $other=[pscustomobject]@{Gateway=(ConvertTo-MultiVpnPrefix '198.51.100.1');Addresses=@(ConvertTo-MultiVpnPrefix '10.20.1.1');Routes=@($wide);Hosts=@();Resolved=@{}}
    Assert-MultiVpnNoRouteConflict 'Research' $scope @{'Other'=$other}
    Assert-MultiVpnNoRouteConflict 'Other' $other @{'Research'=$scope}
    $excluded=New-MultiVpnRoutePlan $snap $rules @(@{Address=$hostRoute.Text;Use=$true})
    if($excluded.Routes.Count){throw 'Global exclusion failed.'}
    $session=Read-MultiVpnVpnSession "COOKIE='example'`nCONNECT_URL='https://vpn.example.test/'`nFINGERPRINT='pin-sha256:AAAA'"
    if($session.COOKIE -ne 'example'){throw 'Session parsing failed.'}
    Initialize-MultiVpnUi
    $window=Read-MultiVpnWindow '<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"><Grid x:Name="TestElement"/></Window>'
    if(!$window.FindName('TestElement')){throw 'WPF name lookup failed.'};$window.Close()
    'Passed: Win32 binding, IPv4/IPv6 exclusions, custom DNS routes, two-profile precedence, global exclusions, session parsing and WPF.'
}

# Embedded OpenConnect route callback and Windows network engine below.
$script:HookSource = @'
// Publish the snapshot and return immediately. OpenConnect waits synchronously
// for this hook, so the route dialog and Windows changes belong in the tray.
var shell = new ActiveXObject("WScript.Shell");
var files = new ActiveXObject("Scripting.FileSystemObject");
var env = shell.Environment("Process");
var directory = env("VPNTRAY_SESSION");
var phase = env("reason");

function path(name) {
    return files.BuildPath(directory, name);
}

function write(name, value) {
    var pending = path(name + ".pending");
    var stream = files.CreateTextFile(pending, true, true);
    stream.Write(value);
    stream.Close();
    files.MoveFile(pending, path(name));
}

function serverNotice() {
    var messages = [];
    function add(value) {
        value = String(value).replace(/\r\n?/g, "\n").replace(/^\s+|\s+$/g, "");
        if (!value) return;
        for (var i = 0; i < messages.length; i++) {
            if (messages[i] === value) return;
        }
        messages.push(value);
    }

    add(env("CISCO_BANNER") || "");
    var header = /^X-CSTP-Post-Auth-XML=([^\r\n]+)/im.exec(env("CISCO_CSTP_OPTIONS") || "");
    if (header) {
        try {
            var xml = header[1].replace(/^\s+|\s+$/g, "");
            if (xml.charAt(0) !== "<") xml = decodeURIComponent(xml);
            var document = new ActiveXObject("Msxml2.DOMDocument.6.0");
            document.async = false;
            document.resolveExternals = false;
            document.setProperty("ProhibitDTD", true);
            document.preserveWhiteSpace = true;
            if (document.loadXML(xml)) {
                var fields = document.selectNodes(
                    "/*[local-name()='config-auth']/*[local-name()='auth']/*[local-name()='banner' or local-name()='message']" +
                    " | /*[local-name()='auth']/*[local-name()='banner' or local-name()='message']");
                for (var j = 0; j < fields.length; j++) add(fields.item(j).text);
            }
        } catch (ignored) {
            // An optional notice must not prevent network configuration.
        }
    }
    return messages.join("\n\n");
}

function routes(kind) {
    var result = [];
    for (var family = 0; family < 2; family++) {
        var prefix = family === 0 ? "CISCO_SPLIT_" : "CISCO_IPV6_SPLIT_";
        prefix += kind;
        var count = parseInt(env(prefix), 10) || 0;
        for (var i = 0; i < count; i++) {
            var item = prefix + "_" + i;
            result.push(env(item + "_ADDR") + "/" + env(item + "_MASKLEN"));
        }
    }
    return result.join(" ");
}

if (!directory || !files.FolderExists(directory))
    WScript.Quit(1);

if (phase === "attempt-reconnect") {
    if (!files.FileExists(path("reconnecting")))
        write("reconnecting", "");
    WScript.Quit(0);
}

if (phase === "connect" || phase === "reconnect") {
    try {
        var notice = serverNotice();
        if (notice && !files.FileExists(path("server-notice"))) write("server-notice", notice);
    } catch (ignored) {
        // Network configuration can continue without an optional notice.
    }
}

if (phase === "reconnect") {
    if (!files.FileExists(path("reconnected")))
        write("reconnected", "");
    WScript.Quit(0);
}

if (phase !== "connect")
    WScript.Quit(0);

write("route-request", [
    "gateway=" + env("VPNGATEWAY"),
    "address4=" + env("INTERNAL_IP4_ADDRESS"),
    "address6=" + env("INTERNAL_IP6_ADDRESS"),
    "includes=" + routes("INC"),
    "excludes=" + routes("EXC"),
    "interface=" + env("TUNDEV"),
    "index=" + env("TUNIDX"),
    "dns=" + env("INTERNAL_IP4_DNS") + " " + env("INTERNAL_IP6_DNS"),
    "dnsSuffix=" + env("CISCO_DEF_DOMAIN"),
    "mtu=" + env("INTERNAL_IP4_MTU")
].join("\r\n"));
WScript.Quit(0);
'@
$script:NetworkSource = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Save-Journal($State) {
    $pending = $request.journal + '.pending'
    $State | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath $pending -Encoding UTF8
    Move-Item -LiteralPath $pending -Destination $request.journal -Force
}

function Remove-Changes($State) {
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($policy in @($State.NamePolicies) | Where-Object { $_ }) {
        try {
            foreach ($rule in @(Get-DnsClientNrptRule | Where-Object DisplayName -eq $policy)) {
                Remove-DnsClientNrptRule -Name $rule.Name -Force -ErrorAction Stop
            }
        } catch { $problems.Add($_.Exception.Message) }
    }
    foreach ($item in @($State.Routes)) {
        if (($request.skipInterface -and $item.Index -eq $State.Index) -or
            ($request.keepUnderlay -and $item.Index -ne $State.Index)) { continue }
        try {
            Get-NetRoute -InterfaceIndex $item.Index -DestinationPrefix $item.Destination -NextHop $item.NextHop -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
                Remove-NetRoute -Confirm:$false -ErrorAction Stop
        } catch { $problems.Add($_.Exception.Message) }
    }
    if ($State.Dns -and !$request.skipInterface) {
        try {
            if (Get-DnsClient -InterfaceIndex $State.Index -ErrorAction SilentlyContinue) {
                if (@($State.Dns.Servers).Count -gt 0) {
                    Set-DnsClientServerAddress -InterfaceIndex $State.Index -ServerAddresses $State.Dns.Servers
                } else {
                    Set-DnsClientServerAddress -InterfaceIndex $State.Index -ResetServerAddresses
                }
                if ($State.Dns.Suffix) {
                    Set-DnsClient -InterfaceIndex $State.Index -ConnectionSpecificSuffix $State.Dns.Suffix
                } else {
                    Set-DnsClient -InterfaceIndex $State.Index -ResetConnectionSpecificSuffix
                }
            }
        } catch { $problems.Add($_.Exception.Message) }
    }
    foreach ($item in @($State.Addresses) | Where-Object { !$request.skipInterface }) {
        try {
            Get-NetIPAddress -InterfaceIndex $State.Index -IPAddress $item -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
                Remove-NetIPAddress -Confirm:$false -ErrorAction Stop
        } catch { $problems.Add($_.Exception.Message) }
    }
    foreach ($item in @($State.Interfaces) | Where-Object { !$request.skipInterface }) {
        try {
            if (Get-NetIPInterface -InterfaceIndex $State.Index -AddressFamily $item.Family -PolicyStore ActiveStore -ErrorAction SilentlyContinue) {
                $parameters = @{
                    InterfaceIndex = $State.Index; AddressFamily = $item.Family; PolicyStore = 'ActiveStore'
                    NlMtuBytes = $item.Mtu; AutomaticMetric = $item.AutoMetric
                }
                if ($item.Family -eq 'IPv4') { $parameters.Dhcp = $item.Dhcp }
                if ($item.AutoMetric -eq 'Disabled') { $parameters.InterfaceMetric = $item.Metric }
                Set-NetIPInterface @parameters
            }
        } catch { $problems.Add($_.Exception.Message) }
    }
    if ($problems.Count -gt 0) { throw ($problems -join [Environment]::NewLine) }
    if ($request.keepUnderlay) {
        $retained = @($State.Routes | Where-Object { $_.Index -ne $State.Index })
        if ($retained.Count) {
            $State.Routes=$retained; $State.NamePolicies=@(); $State.Addresses=@(); $State.Interfaces=@(); $State.Dns=$null
            Save-Journal $State
            return
        }
    }
    Remove-Item -LiteralPath $request.journal -Force
}

function Add-Destinations($State) {
    foreach ($prefix in @($request.routes)) {
        if ($request.addresses -contains $prefix) { continue }
        $nextHop = if ($prefix.Contains(':')) { '::' } else { '0.0.0.0' }
        Add-Route $State $prefix $request.index $nextHop
    }
    foreach ($prefix in @($request.hosts) | Where-Object { $_ }) {
        $route = Find-NetRoute -RemoteIPAddress $prefix.Split('/')[0] |
            Where-Object { $_.CimClass.CimClassName -eq 'MSFT_NetRoute' } | Select-Object -First 1
        if (-not $route -or $route.InterfaceIndex -ne $request.index) {
            throw "Windows selected a different interface for $prefix."
        }
    }
}

function Add-Route($State, [string]$Destination, [int]$Index, [string]$NextHop) {
    if (Get-NetRoute -InterfaceIndex $Index -DestinationPrefix $Destination -NextHop $NextHop -PolicyStore ActiveStore -ErrorAction SilentlyContinue) {
        return
    }
    New-NetRoute -DestinationPrefix $Destination -InterfaceIndex $Index -NextHop $NextHop -RouteMetric 1 -PolicyStore ActiveStore | Out-Null
    $State.Routes += @{ Destination = $Destination; Index = $Index; NextHop = $NextHop }
    Save-Journal $State
}

function Wait-LocalAddress([string]$Address, [string]$Prefix, [int]$Index) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $assigned = Get-NetIPAddress -InterfaceIndex $Index -IPAddress $Address -PolicyStore ActiveStore -ErrorAction SilentlyContinue
        if ($assigned.AddressState -eq 'Duplicate') { throw "Windows detected a duplicate VPN address $Address." }
        if ($assigned.AddressState -eq 'Preferred') {
            $localRoute = Get-NetRoute -InterfaceIndex $Index -DestinationPrefix $Prefix -Protocol Local `
                -PolicyStore ActiveStore -ErrorAction SilentlyContinue
            if ($localRoute) { return }
        }
        Start-Sleep -Milliseconds 250
    } while ($timer.ElapsedMilliseconds -lt 10000)
    throw "Windows did not activate VPN address $Address and its local route $Prefix."
}

try {
    $request = [Console]::ReadLine() | ConvertFrom-Json
    if ($request.action -eq 'resolve') {
        $answers = @()
        foreach ($delay in @(0, 500, 1500, 3000)) {
            if ($delay) { Start-Sleep -Milliseconds $delay }
            foreach ($server in @($request.servers)) {
                foreach ($type in @($request.types)) {
                    try {
                        $answers += @(Resolve-DnsName -Name $request.name -Type $type -Server $server `
                            -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop |
                            Where-Object IPAddress | ForEach-Object IPAddress)
                    } catch {
                        # A refusal or Windows resolver failure on one server does not invalidate the tunnel.
                        $failure = "DNS $server ($type), $($request.name): $($_.FullyQualifiedErrorId) $($_.Exception.Message)"
                    [Console]::Error.WriteLine($failure)
                    }
                }
                if ($answers.Count -gt 0) { break }
            }
            if ($answers.Count -gt 0) { break }
        }
        [Console]::WriteLine((ConvertTo-Json -InputObject @($answers | Select-Object -Unique) -Compress))
        exit 0
    }
    if ($request.action -eq 'finish') {
        $state = Get-Content -LiteralPath $request.journal -Raw | ConvertFrom-Json
        Add-Destinations $state
        if ($request.names.Count -gt 0) {
            $existing = @(Get-DnsClientNrptRule)
            foreach ($name in $request.names) {
                if ($existing | Where-Object { $_.Namespace -contains $name }) {
                    throw "A Windows DNS rule for $name already exists."
                }
                $displayName = 'VPN Tray ' + [Guid]::NewGuid().ToString()
                $state.NamePolicies += $displayName
                Save-Journal $state
                Add-DnsClientNrptRule -Namespace $name -NameServers ([string[]]$request.servers) -DisplayName $displayName | Out-Null
            }
        }
        exit 0
    }
    if (Test-Path -LiteralPath $request.journal) {
        Remove-Changes (Get-Content -LiteralPath $request.journal -Raw | ConvertFrom-Json)
    }
    if ($request.action -eq 'cleanup') { exit 0 }

    foreach ($prefix in @($request.addresses)) {
        $existing = Get-NetRoute -DestinationPrefix $prefix -PolicyStore ActiveStore -ErrorAction SilentlyContinue |
            Where-Object { $_.InterfaceIndex -ne $request.index } | Select-Object -First 1
        if ($existing) { throw "Route $prefix already exists on Windows interface $($existing.InterfaceIndex)." }
    }

    $gatewayIp = $request.gateway.Split('/')[0]
    $underlay = Find-NetRoute -RemoteIPAddress $gatewayIp | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_NetRoute' } | Select-Object -First 1
    if (-not $underlay -or $underlay.InterfaceIndex -eq $request.index) {
        throw 'No separate Windows route to the VPN gateway was found.'
    }

    $state = @{ Index = $request.index; Routes = @(); Addresses = @(); Interfaces = @(); Dns = $null; NamePolicies = @() }
    Save-Journal $state
    try {
        Add-Route $state $request.gateway $underlay.InterfaceIndex $underlay.NextHop
        foreach ($prefix in @($request.addresses)) {
            $address, $length = $prefix.Split('/')
            $family = if ($address.Contains(':')) { 'IPv6' } else { 'IPv4' }
            $prior = Get-NetIPInterface -InterfaceIndex $request.index -AddressFamily $family -PolicyStore ActiveStore
            $state.Interfaces += @{ Family = $family; Mtu = $prior.NlMtu; AutoMetric = [string]$prior.AutomaticMetric
                Metric = $prior.InterfaceMetric; Dhcp = [string]$prior.Dhcp }
            Save-Journal $state
            $parameters = @{ InterfaceIndex = $request.index; AddressFamily = $family; PolicyStore = 'ActiveStore' }
            if ($request.mtu -ge 576 -and ($family -eq 'IPv4' -or $request.mtu -ge 1280)) { $parameters.NlMtuBytes = $request.mtu }
            if ($request.routes.Count -gt 0) { $parameters.AutomaticMetric = 'Disabled'; $parameters.InterfaceMetric = 1 }
            if ($parameters.Count -gt 3) { Set-NetIPInterface @parameters }
            if (-not (Get-NetIPAddress -InterfaceIndex $request.index -IPAddress $address -PolicyStore ActiveStore -ErrorAction SilentlyContinue)) {
                New-NetIPAddress -InterfaceIndex $request.index -IPAddress $address -PrefixLength ([int]$length) -PolicyStore ActiveStore | Out-Null
                $state.Addresses += $address
                Save-Journal $state
            }
            # Windows must own this host route for TCP/IP to deliver packets to the assigned address.
            Wait-LocalAddress $address $prefix $request.index
        }
        Add-Destinations $state
        if (@($request.dns).Count -gt 0) {
            $priorDns = Get-DnsClient -InterfaceIndex $request.index
            $priorServers = @(Get-DnsClientServerAddress -InterfaceIndex $request.index | ForEach-Object ServerAddresses)
            $state.Dns = @{ Suffix = $priorDns.ConnectionSpecificSuffix; Servers = $priorServers }
            Save-Journal $state
            Set-DnsClientServerAddress -InterfaceIndex $request.index -ServerAddresses $request.dns
            if ($request.dnsSuffix) { Set-DnsClient -InterfaceIndex $request.index -ConnectionSpecificSuffix $request.dnsSuffix }
        }
    } catch {
        $applyProblem = "[$($request.action) $($_.InvocationInfo.MyCommand) $($_.FullyQualifiedErrorId)] $($_.Exception.Message)"
        try { Remove-Changes $state }
        catch { $applyProblem += [Environment]::NewLine + $_.Exception.Message }
        throw $applyProblem
    }
} catch {
    [Console]::WriteLine("[$($request.action) $($_.InvocationInfo.MyCommand) $($_.FullyQualifiedErrorId)] $($_.Exception.Message)")
    exit 1
}
'@

$ConfigPath = Resolve-MultiVpnProjectPath $ConfigPath

switch ($Mode) {
    'Library' { return }
    'Network' { & ([scriptblock]::Create($script:NetworkSource)); return }
    'Console' { exit (Invoke-MultiVpnOpenConnectConsole $Value) }
    'Check' { Invoke-MultiVpnChecks; return }
    'Import' {
        if (!$Value) { throw 'Укажите каталог старой переносимой сборки через -Value.' }
        if (Test-Path -LiteralPath $ConfigPath) { throw 'config.json уже существует. Выберите другой -ConfigPath для импорта.' }
        Write-MultiVpnJson $ConfigPath (Import-MultiVpnPreviousConfig $Value); return
    }
    'InstallLauncher' { Install-MultiVpnLauncher; return }
    'Tray' {
        if (![Environment]::Is64BitProcess) { throw 'Для OpenConnect x64 нужен 64-битный Windows PowerShell. Запустите MultiVPN.cmd рядом со скриптом.' }
        if ($PSVersionTable.PSEdition -ne 'Desktop') { throw 'Запустите MultiVPN в Windows PowerShell 5.1.' }
        if (!(Test-Path -LiteralPath $ConfigPath)) { Write-MultiVpnJson $ConfigPath (New-MultiVpnConfig) }
        $config = Read-MultiVpnJson $ConfigPath
        try { Install-MultiVpnOpenConnect $config }
        catch {
            Add-Type -AssemblyName PresentationFramework
            $message = "Не удалось подготовить OpenConnect.$([Environment]::NewLine)$($_.Exception.Message)$([Environment]::NewLine)$([Environment]::NewLine)Перезапустите MultiVPN для повтора или укажите путь к установленному OpenConnect в приложении."
            $null = [Windows.MessageBox]::Show($message,'MultiVPN','OK','Warning')
        }
        Open-MultiVpnTray $config $ConfigPath
    }
}
