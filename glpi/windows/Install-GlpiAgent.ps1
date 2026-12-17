<#
.SYNOPSIS
    Instala o GLPI Agent (MSI) com TAG por empresa.

.DESCRIPTION
    A TAG e solicitada durante a execucao. Para automacao, -Tag pode ser
    informado como parametro opcional.
    Script autocontido. Sempre instala a ultima versao do GLPI Agent (consulta
    a ultima release no GitHub); se a consulta falhar, usa uma URL de fallback.
    O servidor e o fallback ficam no topo e podem ser sobrescritos por variaveis
    de ambiente (GLPI_MSI_URL fixa uma versao, GLPI_SERVER, GLPI_NO_SSL_CHECK).

.EXAMPLE
    .\Install-GlpiAgent.ps1
.EXAMPLE
    .\Install-GlpiAgent.ps1 -Tag "EMPRESA_X"   # sem perguntar (automacao)
#>
[CmdletBinding()]
param(
    # Opcional: se omitida, a TAG e solicitada durante a execucao
    [string]$Tag
)

# Solicita a TAG durante a execucao (sessao interativa)
if (-not $Tag) {
    if ([Environment]::UserInteractive -and $Host.Name -ne 'Default Host') {
        do {
            $Tag = (Read-Host 'Informe a TAG da empresa').Trim()
            if (-not $Tag) { Write-Warning 'A TAG nao pode ser vazia.' }
            elseif ($Tag -notmatch '^[\w\-\. ]+$') {
                Write-Warning 'TAG contem caracteres invalidos (use letras, numeros, _ - . e espaco).'
                $Tag = $null
            }
        } until ($Tag)
    } else {
        throw 'Sessao nao interativa: informe a TAG com -Tag.'
    }
}

# ---- Padroes embutidos (script autocontido) ----
# Podem ser sobrescritos pelas variaveis de ambiente GLPI_MSI_URL,
# GLPI_SERVER e GLPI_NO_SSL_CHECK. Dominio antigo (.microeetc): ajuste GLPI_SERVER.
# API usada para descobrir o MSI x64 da ultima versao publicada
$ReleaseApiUrl      = 'https://api.github.com/repos/glpi-project/glpi-agent/releases/latest'
# Fallback caso a API esteja indisponivel (ex.: limite de requisicoes)
$DefaultMsiUrl      = 'https://github.com/glpi-project/glpi-agent/releases/download/1.21/GLPI-Agent-1.21-x64.msi'
$DefaultServer      = 'https://help.spkr.com.br/front/inventory.php'
$DefaultNoSslCheck  = '0'
# --------------------------------------------------

$ErrorActionPreference = 'Stop'

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Variavel de ambiente (se definida) sobrescreve o padrao embutido
function Resolve-Setting([string]$Name, [string]$Default) {
    $e = [Environment]::GetEnvironmentVariable($Name)
    if ($e) { return $e }
    return $Default
}

# Requer administrador
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Execute como Administrador.'
}

# GLPI_MSI_URL (se definida) fixa uma versao; senao busca a ultima release
$MsiUrl = [Environment]::GetEnvironmentVariable('GLPI_MSI_URL')
$usedFallback = $false
if (-not $MsiUrl) {
    try {
        $rel = Invoke-RestMethod -Uri $ReleaseApiUrl -UserAgent 'SPKR-GlpiAgentInstaller'
        $asset = $rel.assets | Where-Object { $_.name -match '^GLPI-Agent-[\d\.]+-x64\.msi$' } | Select-Object -First 1
        if (-not $asset) { throw 'MSI x64 nao encontrado na release.' }
        $MsiUrl = $asset.browser_download_url
        Write-Host "Ultima versao encontrada: $($rel.tag_name)"
    } catch {
        Write-Warning "Nao foi possivel consultar a ultima versao ($($_.Exception.Message)). Usando fallback."
        $MsiUrl = $DefaultMsiUrl
        $usedFallback = $true
    }
}
$Server = Resolve-Setting 'GLPI_SERVER'  $DefaultServer
$NoSslCheck = (Resolve-Setting 'GLPI_NO_SSL_CHECK' $DefaultNoSslCheck) -eq '1'
$LogDir = Join-Path $env:ProgramData 'SPKR\GlpiAgentInstall'

foreach ($p in @{GLPI_MSI_URL=$MsiUrl; GLPI_SERVER=$Server; GLPI_TAG=$Tag}.GetEnumerator()) {
    if (-not $p.Value) { throw "Parametro obrigatorio ausente: $($p.Key)" }
}
if ($Tag -notmatch '^[\w\-\. ]+$') { throw 'TAG contem caracteres invalidos.' }

# ---- Deteccao de instalacao existente ----
$regKey = 'HKLM:\SOFTWARE\GLPI-Agent'
$latestVersion = $null
if ($MsiUrl -match 'GLPI-Agent-([\d\.]+)-x64\.msi') { $latestVersion = [version]$Matches[1] }

$installed = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                              'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -like 'GLPI Agent*' } | Select-Object -First 1
$installedVersion = $null
if ($installed -and $installed.DisplayVersion) { [version]::TryParse($installed.DisplayVersion, [ref]$installedVersion) | Out-Null }

$doInstall = $true
$tagChangeOnly = $false
if ($installed) {
    $currentTag = (Get-ItemProperty $regKey -ErrorAction SilentlyContinue).tag
    Write-Host "Agente ja instalado: versao $($installed.DisplayVersion), TAG atual: '$currentTag'."

    if ($currentTag -and $currentTag -ne $Tag) {
        Write-Warning "A TAG atual ('$currentTag') e diferente da informada ('$Tag')."
        $answer = 'M'
        if ([Environment]::UserInteractive -and $Host.Name -ne 'Default Host') {
            do {
                $answer = (Read-Host "Deseja [A]lterar para '$Tag' ou [M]anter '$currentTag'? (A/M)").Trim().ToUpper()
            } until ($answer -in 'A', 'M')
        } else {
            Write-Warning 'Sessao nao interativa: mantendo a TAG atual.'
        }
        if ($answer -eq 'M') { $Tag = $currentTag; Write-Host "TAG mantida: '$Tag'." }
        else { Write-Host "TAG sera alterada para '$Tag'." }
    }

    $upToDate = $installedVersion -and $latestVersion -and ($installedVersion -ge $latestVersion)
    if ($upToDate) {
        $doInstall = $false
        if ($usedFallback) {
            Write-Warning "Nao foi possivel confirmar a ultima versao; a instalada ($($installed.DisplayVersion)) e igual/superior ao fallback ($latestVersion). Instalacao ignorada, mas pode haver versao mais nova."
        } else {
            Write-Host "Versao instalada ja e a mais recente ($($installed.DisplayVersion)). Instalacao ignorada."
        }
        if ($currentTag -ne $Tag) { $tagChangeOnly = $true }
    } else {
        Write-Host 'Versao desatualizada: o agente sera atualizado.'
    }
}

# ---- Pre-cadastro no GLPI (interativo) ----
# Pergunta se a maquina ja existe no GLPI; se sim, exibe serial e UUID para o
# tecnico cadastrar/conferir no GLPI antes da instalacao (para o vinculo).
if ($doInstall -and [Environment]::UserInteractive -and $Host.Name -ne 'Default Host') {
    do {
        $exists = (Read-Host 'Esta maquina ja existe no GLPI? (S/N)').Trim().ToUpper()
    } until ($exists -in 'S', 'N')

    if ($exists -eq 'S') {
        $genericSerials = @('To Be Filled By O.E.M.', 'System Serial Number', 'Default string', 'None',
                            'Not Specified', 'Not Applicable', '0', '123456789', 'SerialNumber', 'Chassis Serial Number')
        $hwSerial = ((Get-CimInstance Win32_BIOS).SerialNumber | Out-String).Trim()
        $hwUuid   = ((Get-CimInstance Win32_ComputerSystemProduct).UUID | Out-String).Trim()

        Write-Host ''
        Write-Host 'Cadastre/confira no GLPI estes valores para que a regra de vinculo funcione:'
        Write-Host "  Nome:   $env:COMPUTERNAME"
        Write-Host "  Serial: $hwSerial"
        Write-Host "  UUID:   $hwUuid"
        Write-Host ''
        if (-not $hwSerial -or $genericSerials -contains $hwSerial) {
            Write-Warning 'Serial ausente ou generico: nao use como criterio de vinculo.'
        }
        if (-not $hwUuid -or $hwUuid -match '^(0{8}-0{4}-0{4}-0{4}-0{12}|F{8}-F{4}-F{4}-F{4}-F{12})$') {
            Write-Warning 'UUID ausente ou invalido: nao use como criterio de vinculo.'
        }

        do {
            $go = (Read-Host 'Cadastro concluido no GLPI. Continuar com a instalacao? (S/N)').Trim().ToUpper()
        } until ($go -in 'S', 'N')
        if ($go -eq 'N') { Write-Host 'Instalacao cancelada pelo tecnico.'; exit 0 }
    }
}

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$stamp   = Get-Date -Format 'yyyyMMddHHmmss'
$msiPath = Join-Path $env:TEMP "glpi-agent-$stamp.msi"
$logPath = Join-Path $LogDir "install-$stamp.log"

try {
    $exitCode = 0
    if ($doInstall) {
        Write-Host "Baixando MSI..."
        Invoke-WebRequest -Uri $MsiUrl -OutFile $msiPath -UseBasicParsing

        $msiArgs = @(
            '/i', "`"$msiPath`"", '/qn', '/norestart', '/L*v', "`"$logPath`"",
            "SERVER=`"$Server`"",
            "TAG=`"$Tag`"",
            'RUNNOW=1',
            'ADD_FIREWALL_EXCEPTION=1',
            'EXECMODE=1',
            'ADDLOCAL=ALL'
        )
        if ($NoSslCheck) { $msiArgs += 'NO_SSL_CHECK=1' }

        Write-Host "Instalando GLPI Agent (TAG: $Tag)..."
        $proc = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
        if ($proc.ExitCode -notin 0, 3010) {
            throw "msiexec retornou codigo $($proc.ExitCode). Log: $logPath"
        }

        $exitCode = $proc.ExitCode
    }
    elseif ($tagChangeOnly) {
        Write-Host "Aplicando nova TAG no registro: '$Tag'..."
        Set-ItemProperty -Path $regKey -Name 'tag' -Value $Tag
        Restart-Service -Name 'glpi-agent' -ErrorAction SilentlyContinue
    }

    $svc = Get-Service -Name 'glpi-agent' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') { Start-Service $svc }
    # Verificacao pos-instalacao: exporta e confere a configuracao no registro
    $regFile = Join-Path $LogDir "glpi-agent-config-$stamp.reg"
    reg export 'HKLM\SOFTWARE\GLPI-Agent' $regFile /y | Out-Null
    # Restringe acesso ao export (pode conter dados sensiveis, ex.: proxy)
    icacls $regFile /inheritance:r /grant:r 'SYSTEM:(F)' 'BUILTIN\Administrators:(F)' | Out-Null

    $cfg = Get-ItemProperty $regKey -ErrorAction SilentlyContinue |
        Select-Object * -ExcludeProperty PS*
    if ($cfg) {
        $cfg | Format-List
        if ($cfg.tag -ne $Tag) {
            Write-Warning "TAG no registro ('$($cfg.tag)') difere da esperada ('$Tag')."
        }
    } else {
        Write-Warning "Chave $regKey nao encontrada apos a instalacao."
    }

    Write-Host "Concluido (codigo $exitCode). Servico: $($svc.Status). Log: $logPath. Config: $regFile"
    exit $exitCode
}
finally {
    Remove-Item -LiteralPath $msiPath -Force -ErrorAction SilentlyContinue
}
