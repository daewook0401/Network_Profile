Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 관리자 권한 체크
$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    [System.Windows.Forms.MessageBox]::Show("관리자 권한으로 실행해야 합니다.", "권한 필요")
    exit
}

if ($PSScriptRoot) {
    $basePath = $PSScriptRoot
} else {
    $basePath = Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
}

$configPath = Join-Path $basePath "network_profiles.json"

# 스크립트 버전
$scriptVersion = "0.2.0"

# 만들 수 있는 프로필 최대 개수
$maxProfiles = 5

function Show-InfoMessage {
    param([string]$Message)
    [System.Windows.Forms.MessageBox]::Show($Message, "완료")
}

function Show-ErrorMessage {
    param([string]$Message)
    [System.Windows.Forms.MessageBox]::Show($Message, "오류")
}

function Get-Adapters {
    # exe 로 실행할 때 Get-NetAdapter 진행률 창이 뜨지 않게
    $ProgressPreference = 'SilentlyContinue'

    try {
        return Get-NetAdapter |
            Where-Object { $_.Status -eq "Up" } |
            Sort-Object Name |
            Select-Object Name, InterfaceDescription
    }
    catch {
        return @([pscustomobject]@{ Name = "이더넷"; InterfaceDescription = "" })
    }
}

# 목록 표시용: "이더넷 (ASIX USB to Gigabit Ethernet ...)"
function Get-AdapterDisplayName {
    param($Adapter)

    if ([string]::IsNullOrWhiteSpace($Adapter.InterfaceDescription)) {
        return [string]$Adapter.Name
    }

    return "$($Adapter.Name) ($($Adapter.InterfaceDescription))"
}

# netsh 에는 표시용 글자가 아닌 어댑터 이름을 넘김
function Get-SelectedAdapterName {
    if ($cmbAdapter.SelectedIndex -lt 0) {
        return ""
    }

    return [string]$script:adapters[$cmbAdapter.SelectedIndex].Name
}

function Select-AdapterByName {
    param([string]$Name)

    for ($i = 0; $i -lt $script:adapters.Count; $i++) {
        if ($script:adapters[$i].Name -eq $Name) {
            $cmbAdapter.SelectedIndex = $i
            return
        }
    }
}

# 어댑터 목록을 다시 받아오고, 선택돼 있던 어댑터가 아직 있으면 그대로 선택
function Update-AdapterList {
    $selectedName = Get-SelectedAdapterName

    $script:adapters = @(Get-Adapters)

    $cmbAdapter.Items.Clear()
    foreach ($adapter in $script:adapters) {
        [void]$cmbAdapter.Items.Add((Get-AdapterDisplayName $adapter))
    }

    if ($cmbAdapter.Items.Count -gt 0) {
        $cmbAdapter.SelectedIndex = 0
    }

    Select-AdapterByName $selectedName
}

function Test-Ipv4Address {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }

    # TryParse 는 "10.1" 같은 축약형이나 IPv6 도 통과시키므로 점 4자리 형식만 허용
    if ($Value.Trim() -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        return $false
    }

    $ip = $null
    return [System.Net.IPAddress]::TryParse($Value.Trim(), [ref]$ip)
}

function Test-SubnetMask {
    param([string]$Mask)

    if (-not (Test-Ipv4Address $Mask)) {
        return $false
    }

    try {
        $octets = $Mask.Trim().Split(".") | ForEach-Object { [int]$_ }
        if ($octets.Count -ne 4) { return $false }

        $binary = ($octets | ForEach-Object { [Convert]::ToString($_, 2).PadLeft(8, '0') }) -join ''
        return ($binary -match '^1*0*$')
    }
    catch {
        return $false
    }
}

function Invoke-Netsh {
    param([string]$Arguments)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "netsh.exe"
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    [void]$process.Start()

    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()

    $output = ($stdout + "`r`n" + $stderr).Trim()

    if ($process.ExitCode -ne 0) {
        throw "netsh 실행 실패 (ExitCode=$($process.ExitCode))`r`n$Arguments`r`n$output"
    }

    return $output
}

function Reset-AdapterIPv4 {
    param([string]$InterfaceAlias)

    try {
        Invoke-Netsh "interface ipv4 set address name=`"$InterfaceAlias`" source=dhcp" | Out-Null
    } catch {}

    try {
        Invoke-Netsh "interface ipv4 set dnsservers name=`"$InterfaceAlias`" source=dhcp" | Out-Null
    } catch {}

    Start-Sleep -Milliseconds 400
}

function Apply-StaticProfile {
    param(
        [string]$InterfaceAlias,
        [string]$Ip,
        [string]$Mask,
        [string]$Gateway,
        [string]$Dns,
        [string]$AltDns
    )

    try {

        # 기존 설정 초기화 (충돌 방지)
        netsh interface ip set address name="$InterfaceAlias" dhcp | Out-Null
        netsh interface ip set dns name="$InterfaceAlias" dhcp | Out-Null

        Start-Sleep -Milliseconds 500

        # IP 수동 설정
        netsh interface ip set address name="$InterfaceAlias" static $Ip $Mask $Gateway 1 | Out-Null

        # DNS 수동 설정
        if (-not [string]::IsNullOrWhiteSpace($Dns)) {
            netsh interface ip set dns name="$InterfaceAlias" static $Dns primary | Out-Null
        }

        # 대체 DNS
        if (-not [string]::IsNullOrWhiteSpace($AltDns)) {
            netsh interface ip add dns name="$InterfaceAlias" $AltDns index=2 | Out-Null
        }

        [System.Windows.Forms.MessageBox]::Show("정적 IP 적용 완료: $InterfaceAlias", "완료")

    }
    catch {
        [System.Windows.Forms.MessageBox]::Show("정적 IP 적용 실패:`r`n$($_.Exception.Message)", "오류")
    }
}

function Apply-DhcpProfile {
    param([string]$InterfaceAlias)

    try {

        # DHCP 설정
        netsh interface ip set address name="$InterfaceAlias" dhcp | Out-Null

        # DNS 자동
        netsh interface ip set dns name="$InterfaceAlias" dhcp | Out-Null

        ipconfig /renew | Out-Null

        [System.Windows.Forms.MessageBox]::Show("DHCP 적용 완료: $InterfaceAlias", "완료")

    }
    catch {
        [System.Windows.Forms.MessageBox]::Show("DHCP 적용 실패:`r`n$($_.Exception.Message)", "오류")
    }
}

function New-ProfileData {
    param(
        [string]$Name,
        [bool]$UseDhcp = $false,
        [string]$Ip = "",
        [string]$Mask = "",
        [string]$Gateway = "",
        [string]$Dns = "",
        [string]$AltDns = ""
    )

    return [ordered]@{
        Name = $Name
        UseDhcp = $UseDhcp
        IP = $Ip
        Mask = $Mask
        Gateway = $Gateway
        DNS = $Dns
        AltDNS = $AltDns
    }
}

function ConvertTo-ProfileData {
    param($Source, [string]$DefaultName)

    $name = [string]$Source.Name
    if ([string]::IsNullOrWhiteSpace($name)) {
        $name = $DefaultName
    }

    return New-ProfileData `
        -Name $name `
        -UseDhcp ([bool]$Source.UseDhcp) `
        -Ip ([string]$Source.IP) `
        -Mask ([string]$Source.Mask) `
        -Gateway ([string]$Source.Gateway) `
        -Dns ([string]$Source.DNS) `
        -AltDns ([string]$Source.AltDNS)
}

function Get-ProfileDisplayName {
    param($Data)

    if ([string]::IsNullOrWhiteSpace($Data.Name)) {
        return "(이름 없음)"
    }

    return $Data.Name
}

function Get-NewProfileName {
    $names = @($script:profiles | ForEach-Object { $_.Name })

    for ($i = 1; $i -le $maxProfiles; $i++) {
        $candidate = "프로필 $i"
        if ($names -notcontains $candidate) {
            return $candidate
        }
    }

    return "새 프로필"
}

function Get-StaticProfileError {
    param($Data)

    if (-not (Test-Ipv4Address $Data.IP)) {
        return "IP 주소가 올바르지 않습니다."
    }

    if (-not (Test-SubnetMask $Data.Mask)) {
        return "서브넷 마스크가 올바르지 않습니다."
    }

    if (-not (Test-Ipv4Address $Data.Gateway)) {
        return "기본 게이트웨이가 올바르지 않습니다."
    }

    if (-not [string]::IsNullOrWhiteSpace($Data.DNS) -and -not (Test-Ipv4Address $Data.DNS)) {
        return "기본 DNS가 올바르지 않습니다."
    }

    if (-not [string]::IsNullOrWhiteSpace($Data.AltDNS)) {
        if ([string]::IsNullOrWhiteSpace($Data.DNS)) {
            return "대체 DNS만 입력할 수는 없습니다. 기본 DNS를 먼저 입력하세요."
        }

        if (-not (Test-Ipv4Address $Data.AltDNS)) {
            return "대체 DNS가 올바르지 않습니다."
        }
    }

    return $null
}

# 편집 칸의 값을 현재 선택된 프로필에 반영
function Save-EditorToProfile {
    if ($script:currentIndex -lt 0 -or $script:currentIndex -ge $script:profiles.Count) {
        return
    }

    $data = $script:profiles[$script:currentIndex]
    $data.Name = $txtName.Text.Trim()
    $data.UseDhcp = $chkDhcp.Checked
    $data.IP = $txtIp.Text.Trim()
    $data.Mask = $txtMask.Text.Trim()
    $data.Gateway = $txtGateway.Text.Trim()
    $data.DNS = $txtDns.Text.Trim()
    $data.AltDNS = $txtAltDns.Text.Trim()
}

function Update-EditorState {
    $enabled = -not $chkDhcp.Checked
    $txtIp.Enabled = $enabled
    $txtMask.Enabled = $enabled
    $txtGateway.Enabled = $enabled
    $txtDns.Enabled = $enabled
    $txtAltDns.Enabled = $enabled
}

function Show-ProfileInEditor {
    param([int]$Index)

    $script:suppressEvents = $true
    try {
        $data = $script:profiles[$Index]
        $txtName.Text = [string]$data.Name
        $chkDhcp.Checked = [bool]$data.UseDhcp
        $txtIp.Text = [string]$data.IP
        $txtMask.Text = [string]$data.Mask
        $txtGateway.Text = [string]$data.Gateway
        $txtDns.Text = [string]$data.DNS
        $txtAltDns.Text = [string]$data.AltDNS
    }
    finally {
        $script:suppressEvents = $false
    }

    $script:currentIndex = $Index
    Update-EditorState
}

function Refresh-ProfileList {
    param([int]$SelectIndex)

    if ($SelectIndex -ge $script:profiles.Count) {
        $SelectIndex = $script:profiles.Count - 1
    }
    if ($SelectIndex -lt 0) {
        $SelectIndex = 0
    }

    $script:suppressEvents = $true
    try {
        $lstProfiles.Items.Clear()
        foreach ($data in $script:profiles) {
            [void]$lstProfiles.Items.Add((Get-ProfileDisplayName $data))
        }
        $lstProfiles.SelectedIndex = $SelectIndex
    }
    finally {
        $script:suppressEvents = $false
    }

    Show-ProfileInEditor $SelectIndex

    $grpProfiles.Text = "프로필 ($($script:profiles.Count)/$maxProfiles)"
    $btnAddProfile.Enabled = ($script:profiles.Count -lt $maxProfiles)
    $btnRemoveProfile.Enabled = ($script:profiles.Count -gt 1)
}

function Save-Config {
    Save-EditorToProfile

    $config = [ordered]@{
        Version = $scriptVersion
        InterfaceAlias = Get-SelectedAdapterName
        Profiles = @($script:profiles)
    }

    try {
        $config | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 $configPath
        [System.Windows.Forms.MessageBox]::Show("설정 저장 완료`r`n$configPath", "저장")
    }
    catch {
        Show-ErrorMessage "설정 저장 실패:`r`n$($_.Exception.Message)"
    }
}

function Load-Config {
    if (-not (Test-Path $configPath)) { return }

    try {
        $config = Get-Content $configPath -Raw | ConvertFrom-Json

        if ($config.InterfaceAlias) {
            Select-AdapterByName ([string]$config.InterfaceAlias)
        }

        $loaded = New-Object System.Collections.ArrayList
        $keys = $config.PSObject.Properties.Name

        if ($keys -contains 'Profiles') {
            foreach ($item in @($config.Profiles)) {
                if ($null -eq $item) { continue }
                if ($loaded.Count -ge $maxProfiles) { break }
                [void]$loaded.Add((ConvertTo-ProfileData $item "프로필 $($loaded.Count + 1)"))
            }
        } else {
            # 호환성: 0.1.0 의 메인/서브(Main/Sub, 그 이전은 Intranet/Gov) 설정을 프로필 2개로 옮김
            if ($keys -contains 'Main') {
                $mainCfg = $config.Main
            } elseif ($keys -contains 'Intranet') {
                $mainCfg = $config.Intranet
            } else {
                $mainCfg = $null
            }

            if ($keys -contains 'Sub') {
                $subCfg = $config.Sub
            } elseif ($keys -contains 'Gov') {
                $subCfg = $config.Gov
            } else {
                $subCfg = $null
            }

            if ($mainCfg) {
                [void]$loaded.Add((ConvertTo-ProfileData $mainCfg "메인"))
            }

            if ($subCfg) {
                [void]$loaded.Add((ConvertTo-ProfileData $subCfg "서브"))
            }
        }

        if ($loaded.Count -eq 0) {
            [void]$loaded.Add((New-ProfileData -Name "프로필 1" -UseDhcp $true))
        }

        $script:profiles = $loaded
        $script:currentIndex = -1
        Refresh-ProfileList 0
    }
    catch {
        Show-ErrorMessage "설정 불러오기 실패:`r`n$($_.Exception.Message)"
    }
}

function Add-LabelTextBox {
    param($parent, $labelText, $x, $y)

    $label = New-Object System.Windows.Forms.Label
    $label.Text = $labelText
    $label.Location = New-Object System.Drawing.Point($x, $y)
    $label.Size = New-Object System.Drawing.Size(110, 20)
    $parent.Controls.Add($label)

    $textbox = New-Object System.Windows.Forms.TextBox
    $textbox.Location = New-Object System.Drawing.Point(($x + 115), ($y - 3))
    $textbox.Size = New-Object System.Drawing.Size(230, 25)
    $parent.Controls.Add($textbox)

    return $textbox
}

# 폼
$form = New-Object System.Windows.Forms.Form
$form.Text = "네트워크 프로필 전환기 v$scriptVersion"
$form.Size = New-Object System.Drawing.Size(650, 462)
$form.StartPosition = "CenterScreen"
$form.TopMost = $false
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false

# 어댑터 선택
$lblAdapter = New-Object System.Windows.Forms.Label
$lblAdapter.Text = "어댑터"
$lblAdapter.Location = New-Object System.Drawing.Point(20, 20)
$lblAdapter.Size = New-Object System.Drawing.Size(80, 20)
$form.Controls.Add($lblAdapter)

$cmbAdapter = New-Object System.Windows.Forms.ComboBox
$cmbAdapter.Location = New-Object System.Drawing.Point(100, 18)
$cmbAdapter.Size = New-Object System.Drawing.Size(425, 25)
$cmbAdapter.DropDownStyle = 'DropDownList'
$form.Controls.Add($cmbAdapter)

$btnRefreshAdapters = New-Object System.Windows.Forms.Button
$btnRefreshAdapters.Text = "새로고침"
$btnRefreshAdapters.Location = New-Object System.Drawing.Point(535, 17)
$btnRefreshAdapters.Size = New-Object System.Drawing.Size(80, 25)
$form.Controls.Add($btnRefreshAdapters)

$script:adapters = @()
Update-AdapterList

# 프로필 목록
$grpProfiles = New-Object System.Windows.Forms.GroupBox
$grpProfiles.Text = "프로필"
$grpProfiles.Location = New-Object System.Drawing.Point(20, 60)
$grpProfiles.Size = New-Object System.Drawing.Size(200, 297)
$form.Controls.Add($grpProfiles)

$lstProfiles = New-Object System.Windows.Forms.ListBox
$lstProfiles.Location = New-Object System.Drawing.Point(15, 25)
$lstProfiles.Size = New-Object System.Drawing.Size(170, 217)
$grpProfiles.Controls.Add($lstProfiles)

$btnAddProfile = New-Object System.Windows.Forms.Button
$btnAddProfile.Text = "추가"
$btnAddProfile.Location = New-Object System.Drawing.Point(15, 252)
$btnAddProfile.Size = New-Object System.Drawing.Size(80, 30)
$grpProfiles.Controls.Add($btnAddProfile)

$btnRemoveProfile = New-Object System.Windows.Forms.Button
$btnRemoveProfile.Text = "삭제"
$btnRemoveProfile.Location = New-Object System.Drawing.Point(105, 252)
$btnRemoveProfile.Size = New-Object System.Drawing.Size(80, 30)
$grpProfiles.Controls.Add($btnRemoveProfile)

# 프로필 설정
$grpEditor = New-Object System.Windows.Forms.GroupBox
$grpEditor.Text = "프로필 설정"
$grpEditor.Location = New-Object System.Drawing.Point(235, 60)
$grpEditor.Size = New-Object System.Drawing.Size(380, 297)
$form.Controls.Add($grpEditor)

$txtName = Add-LabelTextBox -parent $grpEditor -labelText "이름" -x 20 -y 30
$txtName.MaxLength = 30

$chkDhcp = New-Object System.Windows.Forms.CheckBox
$chkDhcp.Text = "DHCP 사용"
$chkDhcp.Location = New-Object System.Drawing.Point(20, 60)
$chkDhcp.Size = New-Object System.Drawing.Size(100, 20)
$grpEditor.Controls.Add($chkDhcp)

$txtIp = Add-LabelTextBox -parent $grpEditor -labelText "IP 주소" -x 20 -y 92
$txtMask = Add-LabelTextBox -parent $grpEditor -labelText "서브넷 마스크" -x 20 -y 124
$txtGateway = Add-LabelTextBox -parent $grpEditor -labelText "기본 게이트웨이" -x 20 -y 156
$txtDns = Add-LabelTextBox -parent $grpEditor -labelText "기본 DNS" -x 20 -y 188
$txtAltDns = Add-LabelTextBox -parent $grpEditor -labelText "대체 DNS" -x 20 -y 220

$btnApply = New-Object System.Windows.Forms.Button
$btnApply.Text = "프로필 연결"
$btnApply.Location = New-Object System.Drawing.Point(20, 252)
$btnApply.Size = New-Object System.Drawing.Size(120, 30)
$grpEditor.Controls.Add($btnApply)

# 하단 버튼
$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = "설정 저장"
$btnSave.Location = New-Object System.Drawing.Point(355, 372)
$btnSave.Size = New-Object System.Drawing.Size(120, 32)
$form.Controls.Add($btnSave)

$btnLoad = New-Object System.Windows.Forms.Button
$btnLoad.Text = "설정 불러오기"
$btnLoad.Location = New-Object System.Drawing.Point(495, 372)
$btnLoad.Size = New-Object System.Drawing.Size(120, 32)
$form.Controls.Add($btnLoad)

# 이벤트
$btnRefreshAdapters.Add_Click({ Update-AdapterList })

$lstProfiles.Add_SelectedIndexChanged({
    if ($script:suppressEvents) { return }
    if ($lstProfiles.SelectedIndex -lt 0) { return }

    Save-EditorToProfile
    Show-ProfileInEditor $lstProfiles.SelectedIndex
})

# 이름은 입력하는 대로 목록에도 반영
$txtName.Add_TextChanged({
    if ($script:suppressEvents) { return }
    if ($script:currentIndex -lt 0) { return }

    $data = $script:profiles[$script:currentIndex]
    $data.Name = $txtName.Text.Trim()

    $script:suppressEvents = $true
    try {
        $lstProfiles.Items[$script:currentIndex] = Get-ProfileDisplayName $data
    }
    finally {
        $script:suppressEvents = $false
    }
})

$chkDhcp.Add_CheckedChanged({ Update-EditorState })

$btnAddProfile.Add_Click({
    if ($script:profiles.Count -ge $maxProfiles) {
        [System.Windows.Forms.MessageBox]::Show("프로필은 최대 ${maxProfiles}개까지 만들 수 있습니다.", "알림")
        return
    }

    Save-EditorToProfile
    [void]$script:profiles.Add((New-ProfileData -Name (Get-NewProfileName)))
    Refresh-ProfileList ($script:profiles.Count - 1)

    [void]$txtName.Focus()
    $txtName.SelectAll()
})

$btnRemoveProfile.Add_Click({
    if ($script:profiles.Count -le 1) {
        [System.Windows.Forms.MessageBox]::Show("프로필은 최소 1개 있어야 합니다.", "알림")
        return
    }

    $index = $script:currentIndex
    $name = Get-ProfileDisplayName $script:profiles[$index]
    $answer = [System.Windows.Forms.MessageBox]::Show(
        "'$name' 프로필을 삭제할까요?",
        "삭제 확인",
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question)

    if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
        return
    }

    $script:profiles.RemoveAt($index)
    $script:currentIndex = -1
    Refresh-ProfileList $index
})

$btnApply.Add_Click({
    $iface = Get-SelectedAdapterName

    if ([string]::IsNullOrWhiteSpace($iface)) {
        [System.Windows.Forms.MessageBox]::Show("어댑터를 선택하세요.", "알림")
        return
    }

    Save-EditorToProfile
    $data = $script:profiles[$script:currentIndex]

    if ($data.UseDhcp) {
        Apply-DhcpProfile -InterfaceAlias $iface
        return
    }

    $validationError = Get-StaticProfileError $data
    if ($validationError) {
        Show-ErrorMessage $validationError
        return
    }

    Apply-StaticProfile `
        -InterfaceAlias $iface `
        -Ip $data.IP `
        -Mask $data.Mask `
        -Gateway $data.Gateway `
        -Dns $data.DNS `
        -AltDns $data.AltDNS
})

$btnSave.Add_Click({ Save-Config })
$btnLoad.Add_Click({ Load-Config })

# 기본값 (설정 파일이 없을 때)
$script:suppressEvents = $false
$script:currentIndex = -1
$script:profiles = New-Object System.Collections.ArrayList
[void]$script:profiles.Add((New-ProfileData -Name "메인" -UseDhcp $true))
[void]$script:profiles.Add((New-ProfileData -Name "서브"))
Refresh-ProfileList 0

Load-Config

[void]$form.ShowDialog()
