# Enables the Windows wired 802.1X supplicant on every NIC except the
# containerlab management NIC (the first adapter QEMU enumerates).
# -Install copies this script into the image and registers it as a
# machine startup script so later lab boots pick up eth1+ adapters.
param(
    [switch]$Install
)

$ErrorActionPreference = 'Continue'
$dest = 'C:\ProgramData\clab'
$log = Join-Path $dest 'dot1x.log'
New-Item -ItemType Directory -Force -Path $dest | Out-Null

function Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'o'), $Message
    Add-Content -Path $log -Value $line
}

$profileXml = @'
<?xml version="1.0"?>
<LANProfile xmlns="http://www.microsoft.com/networking/LAN/profile/v1">
  <MSM>
    <security>
      <OneXEnforced>false</OneXEnforced>
      <OneXEnabled>true</OneXEnabled>
      <OneX xmlns="http://www.microsoft.com/networking/OneX/v1">
        <authMode>user</authMode>
        <EAPConfig>
          <EapHostConfig xmlns="http://www.microsoft.com/provisioning/EapHostConfig">
            <EapMethod>
              <Type xmlns="http://www.microsoft.com/provisioning/EapCommon">25</Type>
              <VendorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorId>
              <VendorType xmlns="http://www.microsoft.com/provisioning/EapCommon">0</VendorType>
              <AuthorId xmlns="http://www.microsoft.com/provisioning/EapCommon">0</AuthorId>
            </EapMethod>
            <Config xmlns="http://www.microsoft.com/provisioning/EapHostConfig">
              <Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1">
                <Type>25</Type>
                <EapType xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV1">
                  <ServerValidation>
                    <DisableUserPromptForServerValidation>true</DisableUserPromptForServerValidation>
                    <ServerNames></ServerNames>
                  </ServerValidation>
                  <FastReconnect>true</FastReconnect>
                  <InnerEapOptional>false</InnerEapOptional>
                  <Eap xmlns="http://www.microsoft.com/provisioning/BaseEapConnectionPropertiesV1">
                    <Type>26</Type>
                    <EapType xmlns="http://www.microsoft.com/provisioning/MsChapV2ConnectionPropertiesV1">
                      <UseWinLogonCredentials>false</UseWinLogonCredentials>
                    </EapType>
                  </Eap>
                  <EnableQuarantineChecks>false</EnableQuarantineChecks>
                  <RequireCryptoBinding>false</RequireCryptoBinding>
                  <PeapExtensions>
                    <PerformServerValidation xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">false</PerformServerValidation>
                    <AcceptServerName xmlns="http://www.microsoft.com/provisioning/MsPeapConnectionPropertiesV2">false</AcceptServerName>
                  </PeapExtensions>
                </EapType>
              </Eap>
            </Config>
          </EapHostConfig>
        </EAPConfig>
      </OneX>
    </security>
  </MSM>
</LANProfile>
'@

function Install-StartupScript {
    $policy = 'C:\Windows\System32\GroupPolicy'
    $startup = Join-Path $policy 'Machine\Scripts\Startup'
    New-Item -ItemType Directory -Force -Path $startup | Out-Null
    Copy-Item -Force $PSCommandPath (Join-Path $dest 'enable-dot1x.ps1')
    Set-Content -Path (Join-Path $dest 'lan-profile.xml') -Value $profileXml -Encoding Ascii
    $cmd = "@echo off`r`npowershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\ProgramData\clab\enable-dot1x.ps1`r`n"
    Set-Content -Path (Join-Path $startup 'enable-dot1x.cmd') -Value $cmd -Encoding Ascii
    $scriptsIni = "[Startup]`r`n0CmdLine=enable-dot1x.cmd`r`n0Parameters=`r`n"
    [System.IO.File]::WriteAllText(
        (Join-Path $policy 'Machine\Scripts\scripts.ini'),
        $scriptsIni,
        [System.Text.Encoding]::Unicode
    )
    $gpt = "[General]`r`ngPCMachineExtensionNames=[{42B5FAAE-6536-11D2-AE5A-0000F87571E3}{40B6664F-4972-11D1-A7CA-0000F87571E3}]`r`nVersion=2`r`n"
    Set-Content -Path (Join-Path $policy 'gpt.ini') -Value $gpt -Encoding Ascii
    Log 'installed startup script'
}

function Enable-RemoteDesktop {
    Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name 'fDenyTSConnections' -Value 0
    netsh advfirewall firewall set rule group="remote desktop" new enable=Yes | Out-Null
    Log 'remote desktop enabled'
}

if ($Install) {
    Install-StartupScript
    Enable-RemoteDesktop
}

Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\dot3svc' -Name 'Start' -Value 2 -ErrorAction SilentlyContinue
Set-Service -Name dot3svc -StartupType Automatic -ErrorAction SilentlyContinue
Start-Service -Name dot3svc -ErrorAction SilentlyContinue

$deadline = (Get-Date).AddSeconds(90)
do {
    $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.HardwareInterface -and $_.InterfaceDescription -notmatch 'Bluetooth|Wi-Fi|Wireless|WAN Miniport'
    })
    if ($adapters.Count -ge 1) { break }
    Start-Sleep -Seconds 3
} while ((Get-Date) -lt $deadline)

if (-not $adapters -or $adapters.Count -lt 1) {
    Log 'no Ethernet adapters yet'
    exit 0
}

$adapters = $adapters | Sort-Object ifIndex
$mgmt = $adapters[0]
Log ("management adapter {0}" -f $mgmt.Name)
$profilePath = Join-Path $dest 'lan-profile.xml'
if (-not (Test-Path $profilePath)) {
    Set-Content -Path $profilePath -Value $profileXml -Encoding Ascii
}

foreach ($nic in @($adapters | Select-Object -Skip 1)) {
    netsh lan add profile filename="$profilePath" interface="$($nic.Name)" | Out-Null
    Log ("802.1X enabled on {0}" -f $nic.Name)
}

exit 0
