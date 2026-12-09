[CmdletBinding()]
param(
    [ValidateSet('Atual','Novo','Original','Retomar')]
    [string]$Acao = 'Atual',
    [ValidatePattern('^[0-9a-f]{32}$')]
    [string]$Id
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$TitleDir = Join-Path $Root 'data\7952987A'
$Profiles = Join-Path $TitleDir 'save-profiles'
$Marker = Join-Path $PSScriptRoot 'perfil-save-ativo.txt'

function Get-ProfileSaves([string]$ProfileId) {
    if ($ProfileId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Identificador de perfil de save invalido.' }
    Join-Path (Join-Path $Profiles $ProfileId) 'saves'
}

function Set-ActiveProfile([string]$Value) {
    $temporary = "$Marker.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temporary, $Value, [Text.Encoding]::ASCII)
        if ([IO.File]::Exists($Marker)) {
            [IO.File]::Replace($temporary, $Marker, [NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Marker)
        }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

if ($Id -and $Acao -ne 'Retomar') { throw '-Id se aplica a Retomar.' }
if ($Acao -eq 'Atual') {
    try { $value = [IO.File]::ReadAllText($Marker).Trim() }
    catch [IO.FileNotFoundException] { return }
    if ($value -ceq 'original') { return }
    if (-not [IO.Directory]::Exists((Get-ProfileSaves $value))) { throw 'Perfil de save selecionado indisponivel.' }
    return $value
}
if ($Acao -eq 'Original') {
    Set-ActiveProfile 'original'
    Write-Output 'O proximo inicio usara o progresso original.'
    return
}
if ($Acao -eq 'Retomar') {
    if (-not [IO.Directory]::Exists((Get-ProfileSaves $Id))) { throw 'Perfil de save solicitado indisponivel.' }
    Set-ActiveProfile $Id
    Write-Output "Perfil para o proximo inicio: $Id"
    return
}
if (Get-Process -Name larp -ErrorAction SilentlyContinue) {
    throw 'Feche o Larp antes de criar um perfil e copiar as preferencias.'
}
if (-not [IO.Directory]::Exists($TitleDir)) { throw 'Diretorio do titulo indisponivel.' }

# Keep the original campaign and every alternate in place. Each fresh
# campaign receives just the in-game preferences for the existing user.
$idNovo = [Guid]::NewGuid().ToString('N')
$fresh = Get-ProfileSaves $idNovo
[void][IO.Directory]::CreateDirectory($fresh)
$provider = '0009000000000001\00000000-0000-0000-0000-00007952987a'
$source = Join-Path (Join-Path $TitleDir 'saves') $provider
foreach ($name in 'SettingsProfileSettings~0b4e25fca06268d0','SettingsProfileSettings') {
    $container = Join-Path $source $name
    if (Test-Path -LiteralPath $container -PathType Container) {
        $destination = Join-Path $fresh $provider
        [void][IO.Directory]::CreateDirectory($destination)
        Copy-Item -LiteralPath $container -Destination $destination -Recurse -Force
        break
    }
}
Set-ActiveProfile $idNovo
Write-Output "Perfil novo para o proximo inicio: $idNovo"
Write-Output 'Para restaurar o progresso anterior, use -Acao Original. Para voltar a este perfil, use -Acao Retomar -Id com o identificador acima.'
