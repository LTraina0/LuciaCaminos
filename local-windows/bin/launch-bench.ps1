[CmdletBinding()]
param(
    [switch]$Benchmark,
    [switch]$DryRun,
    [ValidateRange(0,2147483647)][int]$StreamBudget = 2000,
    [switch]$CardTimes,
    [switch]$Capture,
    [switch]$PresentMon = $true,
    [switch]$WorkstepsConjuntos,
    [switch]$TypedBufferAudit,
    [string]$Display = 'Auto',
    [ValidateSet('borderless','windowed')][string]$DisplayMode = 'borderless',
    [switch]$NativePanel,
    [ValidateSet('0.4','off')][string]$Sharpening = '0.4'
)

if (-not $Benchmark) {
    foreach ($name in 'StreamBudget','CardTimes','Capture','PresentMon','WorkstepsConjuntos') {
        if ($PSBoundParameters.ContainsKey($name)) { throw "-$name requer -Benchmark." }
    }
}
function Get-LarpExeSha256([string]$Path) {
    $ErrorActionPreference = 'Stop'
    $stream = [IO.File]::OpenRead($Path)
    $sha = $null
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        $digest = $sha.ComputeHash($stream)
        if ($digest.Length -ne 32) { throw "SHA-256 invalido em $Path." }
        return [BitConverter]::ToString($digest).Replace('-','')
    } finally {
        if ($null -ne $sha) { $sha.Dispose() }
        $stream.Dispose()
    }
}

if ($TypedBufferAudit -and (!$Benchmark -or !$WorkstepsConjuntos -or $Display -ne 'LG')) {
    throw '-TypedBufferAudit requer -Benchmark -WorkstepsConjuntos -Display LG.'
}
Remove-Item Env:LARP_TYPED_BUFFER_AUDIT -ErrorAction SilentlyContinue

$Root = 'D:\Larp-Teste'
$BinExe = Join-Path $Root 'bin\larp.exe'
if ($WorkstepsConjuntos) {
    if (($PSBoundParameters.ContainsKey('StreamBudget') -and $StreamBudget -ne 2200) -or $CardTimes -or $Capture -or -not $PresentMon) {
        throw 'WS-04-05 usa 2200 MiB, PresentMon ligado, sem CardTimes ou Capture.'
    }
    $candidate = $BinExe
    if ($TypedBufferAudit) {
        $auditDir = Join-Path $Root 'perfilar\candidatos\WS-04-05\formatos-pr4179\coleta-lg'
        $BinExe = Join-Path $auditDir 'larp.exe'
        $candidate = $BinExe
        $expectedHash = (Get-Content -LiteralPath (Join-Path $auditDir 'exe.sha256') -Raw -ErrorAction Stop).Trim()
        $env:LARP_TYPED_BUFFER_AUDIT = '1'
    }
    if (-not [IO.File]::Exists($candidate) -or -not [IO.File]::Exists($BinExe)) {
        throw "Teste WS-04-05 indisponivel. Confira a instalacao em $BinExe e a copia em $candidate."
    }
    if (!$TypedBufferAudit) { $expectedHash = 'D91F8B701C26BFF4A5CB60A147FDCF3F8701ADCB486EC9781F972AFA27456E71' }
    if ($expectedHash -notmatch '^[0-9A-F]{64}$' -or (Get-LarpExeSha256 $BinExe) -ne $expectedHash) {
        throw 'O larp.exe instalado difere do candidato WS-04-05. Nenhuma rodada foi iniciada.'
    }
    $StreamBudget = 2200
    $env:LARP_AUDIO_ASYNC = '1'
    $env:LARP_STREAM_DIAG = '1'
    $env:LARP_PSO_TRACE = '1'
    $env:LARP_LOG = 'info'
    foreach ($name in 'LARP_SYNC_INTERVAL','LARP_NO_TEARING','LARP_BORDERLESS_EXACT','LARP_BORDERLESS_COMPOSED','LARP_PIX','LARP_TRACY_FINE','LARP_WAIT_SPIN_US') {
        Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
    }
}
if (!$WorkstepsConjuntos) { Remove-Item Env:LARP_PSO_TRACE -ErrorAction SilentlyContinue }
# Arquivos e contadores de diagnostico herdados nao devem modificar o ensaio.
foreach ($name in 'LARP_CARD_TIMES','LARP_CAPTURE','LARP_CAPTURE_FRAMES','LARP_CAPTURE_WORLD','LARP_CAPTURE_WORLD_EVERY') {
    Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
}

$ErrorActionPreference = 'Continue'
$GameDir = (Get-Content -LiteralPath (Join-Path $Root 'game-dir.txt') -Raw -ErrorAction Stop).Trim()
$GameExe = Join-Path $GameDir 'game_scarlett_master.exe'
if (![IO.File]::Exists($GameExe)) { throw "Executavel do jogo ausente: $GameExe" }
$Ts = Get-Date -Format 'yyyyMMdd-HHmmss'

# Garantir pastas fora do repositorio fonte (.larp-root)
$CacheDir = if ($TypedBufferAudit) { Join-Path $auditDir 'cache-coleta' } else { Join-Path $Root 'cache' }
$DataDir  = Join-Path $Root 'data'
$LogsDir  = Join-Path $Root 'logs'
New-Item -ItemType Directory -Force -Path $LogsDir -ErrorAction Stop | Out-Null

# 0. Auto-deteccao fisica do monitor Principal (LG 3440x1440 21:9 vs Notebook 2560x1600 16:10 vs 16:9)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class LarpDisplayDetect {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode, Size = 220)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra;
        public int dmFields; public int dmPositionX; public int dmPositionY; public int dmDisplayOrientation;
        public int dmDisplayFixedOutput; public short dmColor; public short dmDuplex; public short dmYResolution;
        public short dmTTOption; public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
        public int dmDisplayFlags; public int dmDisplayFrequency;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool EnumDisplaySettingsW(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode);
    public static int[] GetPhysical(string dev) {
        DEVMODE dm = new DEVMODE(); dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
        if (EnumDisplaySettingsW(dev, -1, ref dm)) {
            return new int[] { dm.dmPelsWidth, dm.dmPelsHeight, dm.dmDisplayFrequency };
        }
        return new int[] { 0, 0, 0 };
    }
}
"@ -ErrorAction SilentlyContinue

$screens = @([System.Windows.Forms.Screen]::AllScreens | ForEach-Object {
    $physical = [LarpDisplayDetect]::GetPhysical($_.DeviceName)
    [pscustomobject]@{ Device=$_.DeviceName; Primary=$_.Primary; Width=$physical[0]; Height=$physical[1]; Hz=$physical[2] }
})
$ultrawide = @($screens | Where-Object { $_.Width -eq 3440 -and $_.Height -eq 1440 })
if ($Display -eq 'LG') {
    if ($TypedBufferAudit -and $ultrawide.Count -ne 1) { throw 'Conecte o LG e deixe uma unica saida ativa em 3440x1440 para iniciar a coleta.' }
    if ($ultrawide.Count -ne 1) { throw 'A selecao LG requer uma unica saida ativa em 3440x1440. Use -Display com o nome Win32 para escolher outra saida.' }
    $selected = $ultrawide[0]
} elseif ($Display -eq 'Auto' -or $Display -eq 'Principal') {
    $selected = $screens | Where-Object Primary | Select-Object -First 1
    if ($Display -eq 'Auto' -and $WorkstepsConjuntos -and $ultrawide.Count -eq 1) { $selected = $ultrawide[0] }
} else {
    $selected = $screens | Where-Object Device -eq $Display | Select-Object -First 1
}
if (!$selected) { throw "Monitor indisponivel: $Display. Saidas ativas: $($screens.Device -join ', ')." }
$monW = $selected.Width; $monH = $selected.Height; $monHz = $selected.Hz
if ($NativePanel -and ($monW -ne 2560 -or $monH -ne 1600)) { throw '-NativePanel requer o painel ativo em 2560x1600.' }
if (!$monW -or !$monH) { throw "Falha ao ler o modo fisico da saida $($selected.Device)." }
$aspect = if ($monH -gt 0) { [double]$monW / [double]$monH } else { 1.777 }

if ($aspect -ge 2.1 -and $monW -ge 3400 -and $monH -ge 1400) {
    $chosenRes   = '3440x1440'
    $chosenScale = '0.5'          # 1728x720 interno via DLSS 4.5 (nitido + seguro para 8 GB VRAM)
    $profileTag  = "Ultrawide 21:9 Nativo ($chosenRes @ ${monHz}Hz | DLSS 0.5 = 1728x720)"
} elseif ($NativePanel -and $monW -eq 2560 -and $monH -eq 1600) {
    $chosenRes = '2560x1600'
    $chosenScale = '0.667'
    $profileTag = "Notebook 16:10 nativo ($chosenRes @ ${monHz}Hz)"
} else {
    $chosenRes   = '1920x1080'
    $chosenScale = '0.667'        # 1280x720 interno via DLSS 4.5 Quality (alta nitidez + folga VRAM/GPU)
    $profileTag  = "Padrao 16:9 Fiel ($chosenRes em tela ${monW}x${monH} @ ${monHz}Hz | DLSS Quality 0.667)"
}

Write-Host "[Monitor selecionado] $($selected.Device) -> ${monW}x${monH} @ ${monHz} Hz (aspect $([math]::Round($aspect,2)))" -ForegroundColor Cyan
Write-Host "[Perfil Adaptativo] $profileTag" -ForegroundColor Green

if ($TypedBufferAudit -and $DryRun) {
    Write-Host "Coleta PR #4179 pronta: $chosenRes em $($selected.Device). Cache separado: $CacheDir"
    return
}

# 1. Aplicar/Verificar perfil COMPLETO no Painel de Controle NVIDIA (NVAPI DRS)
$nvcpScript = Join-Path $Root 'bin\configure-nvcp.ps1'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $nvcpScript --check
if ($LASTEXITCODE -ne 0) {
    if ($isAdmin) {
        Write-Host "[Painel NVIDIA] Gravando perfil completo para larp.exe no driver NVIDIA..." -ForegroundColor Yellow
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $nvcpScript
    } else {
        Write-Warning "Perfil completo do Painel NVIDIA ainda nao gravado! Rode 1-Configurar-Painel-NVIDIA-Admin.cmd ou 0-Rodar-Larp-100-Automatico.cmd uma vez."
    }
}
$nvCheck = & $BinExe nv-profile 2>&1 | Out-String
Write-Host "[NV-Profile Atual] $($nvCheck.Trim())" -ForegroundColor Cyan

# 2. Caminhos obrigatorios do runtime Larp
$env:LARP_GAME_DIR       = $GameDir
$env:LARP_CACHE_DIR      = $CacheDir
$env:LARP_DATA_DIR       = $DataDir
$env:LARP_DLSS_PATH      = Join-Path $Root 'bin\dlss'
$env:LARP_SHADER_REPLACE = Join-Path $Root 'bin\shader-replace'

# 3. Qualidade Visual Adaptativa (DXR 1.1 Nativo + 86 Shaders HLSL + DLSS 4.5 Preset M + NIS)
$env:LARP_LANGUAGE           = 'pt-BR'
$env:LARP_PROMPTS            = 'xbox'        # Sempre mostra icones do controle Kapbom (mesmo se plugar depois!)
$env:LARP_DISPLAY_MODE       = $DisplayMode
$env:LARP_DISPLAY_MONITOR    = $selected.Device
$profileSelector = Join-Path $Root 'perfilar\Perfil-Save-Larp.ps1'
if (![IO.File]::Exists($profileSelector)) { throw 'Seletor de save ausente.' }
try { $env:LARP_SAVE_PROFILE = & $profileSelector -Acao Atual } catch { throw "Perfil de save indisponivel: $_" }
$env:LARP_RESOLUTION         = $chosenRes
$env:LARP_STRETCH            = '0'           # Nunca deforma menus/aspecto
Remove-Item Env:LARP_HUD_PLACEMENT -ErrorAction SilentlyContinue
$env:LARP_FRAME_RATE         = '30'
$env:LARP_UPSCALER           = 'dlss'
$env:LARP_UPSCALER_SCALE     = $chosenScale
$env:LARP_SHARPENING         = $Sharpening
$env:LARP_FRAME_GENERATION   = 'off'
$env:LARP_REFLEX             = 'boost'
$env:LARP_TEXTURE_DETAIL     = 'full'

# 4. Otimizacao CPU Hibrida (Core Ultra 7 155H) + Streaming/VRAM + Audio Sync (APENAS flags validadas no Windows!)
# Removidas flags experimentais nao validadas em Windows D3D12 (alteradas em conjunto na Rodada 3):
# LARP_MEMORY_ORPHANS, LARP_COPY_MEMO, LARP_TEXTURE_AT_CACHE, LARP_HOST_RAM_FLOOR_MB=1024 e STAGING=128MB
Remove-Item Env:LARP_PRELOAD_THREADS     -ErrorAction SilentlyContinue
Remove-Item Env:LARP_DSTORAGE_WORKERS    -ErrorAction SilentlyContinue
Remove-Item Env:LARP_DSTORAGE_STAGING_MB -ErrorAction SilentlyContinue
Remove-Item Env:LARP_TEXTURE_AT_CACHE    -ErrorAction SilentlyContinue
Remove-Item Env:LARP_COPY_MEMO           -ErrorAction SilentlyContinue
Remove-Item Env:LARP_MEMORY_ORPHANS      -ErrorAction SilentlyContinue
Remove-Item Env:LARP_HOST_FLOAT          -ErrorAction SilentlyContinue
Remove-Item Env:LARP_HOST_RAM_FLOOR_MB   -ErrorAction SilentlyContinue
$env:LARP_XMA_PRIORITY         = '1'
$env:LARP_CORES               = 'fast'
$env:LARP_PIPELINE_WAIT_MS    = '8'
$env:LARP_AUDIO_LOCK          = '1'    # Trava heap XMA na RAM fisica (zero atraso de audio)

# O launcher possui o processo e o seu PID. Os callbacks .NET drenam ambos os
# pipes mesmo enquanto o PowerShell esta coletando sensores ou esperando a saida.
if (-not ('LarpRunLog' -as [type])) {
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public sealed class LarpRunLog : IDisposable {
    readonly StreamWriter writer;
    readonly bool mirror;
    readonly object gate = new object();
    public Process Child { get; private set; }
    public string LogError { get; private set; }

    public LarpRunLog(string path, bool mirror) {
        this.mirror = mirror;
        writer = new StreamWriter(new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read), new UTF8Encoding(true));
        writer.AutoFlush = true;
    }

    public void Line(string line) {
        if (line == null) return;
        lock (gate) {
            try { writer.WriteLine(line); }
            catch (Exception e) { LogError = e.Message; }
            if (mirror) {
                try { Console.WriteLine(line); }
                catch (IOException) { }
            }
        }
    }

    public void Start(string exe, string args, string cwd, string header) {
        var info = new ProcessStartInfo(exe, args) {
            WorkingDirectory = cwd, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
        };
        var p = new Process { StartInfo = info };
        p.OutputDataReceived += (s, e) => Line(e.Data);
        p.ErrorDataReceived += (s, e) => Line(e.Data);
        try { p.Start(); }
        catch { p.Dispose(); throw; }
        Child = p;
        // WS-03 readers consume the first four lines. Publish the actual PID
        // before either asynchronous child stream can interleave its output.
        if (!String.IsNullOrEmpty(header)) Line(header.Replace("{pid}", p.Id.ToString(CultureInfo.InvariantCulture)));
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
    }

    public void Dispose() {
        if (Child != null) Child.Dispose();
        lock (gate) { writer.Dispose(); }
    }
}

public static class LarpBenchMemory {
    [StructLayout(LayoutKind.Sequential)]
    struct ProcessMemory {
        public uint Size, PageFaults;
        public UIntPtr PeakWorkingSet, WorkingSet, PeakPaged, Paged, PeakNonPaged, NonPaged;
        public UIntPtr PageFile, PeakPageFile, PrivateUsage, PrivateWorkingSet;
        public ulong SharedCommit;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Performance {
        public uint Size;
        public UIntPtr CommitTotal, CommitLimit, CommitPeak, PhysicalTotal, PhysicalAvailable;
        public UIntPtr SystemCache, KernelTotal, KernelPaged, KernelNonPaged, PageSize;
        public uint HandleCount, ProcessCount, ThreadCount;
    }
    [DllImport("psapi.dll", SetLastError = true)]
    static extern bool GetProcessMemoryInfo(IntPtr handle, ref ProcessMemory info, uint size);
    [DllImport("psapi.dll", SetLastError = true)]
    static extern bool GetPerformanceInfo(ref Performance info, uint size);

    public static string Sample(Process process) {
        var m = new ProcessMemory { Size = (uint)Marshal.SizeOf(typeof(ProcessMemory)) };
        var s = new Performance { Size = (uint)Marshal.SizeOf(typeof(Performance)) };
        if (!GetProcessMemoryInfo(process.Handle, ref m, m.Size) || !GetPerformanceInfo(ref s, s.Size))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        const double mib = 1048576.0;
        double pageMiB = s.PageSize.ToUInt64() / mib;
        return String.Format(CultureInfo.InvariantCulture, "{0:o},{1},{2:F2},{3:F2},{4:F2},{5:F2}",
            DateTime.UtcNow, process.Id, m.PrivateWorkingSet.ToUInt64() / mib, m.PrivateUsage.ToUInt64() / mib,
            s.PhysicalAvailable.ToUInt64() * pageMiB, (s.CommitLimit.ToUInt64() - s.CommitTotal.ToUInt64()) * pageMiB);
    }
}
'@
}

# O encerramento pela sessao ETW especifica pede ao gravador que finalize seu
# CSV. WaitForExit() sem timeout, apos a saida, drena inclusive o ultimo stderr.
function Stop-PresentMonRecorder($Recorder, [string]$Executable, [string]$Session, [string]$Csv) {
    $proc = $Recorder.Child
    if ($null -eq $proc) { return }
    if (-not $proc.HasExited) {
        $Recorder.Line("status=stopping session=$Session")
        # No PS 5.1 o aviso normal de --terminate_existing_session em stderr
        # chega como NativeCommandError. O resultado da operacao e o exit code.
        $stopLines = & {
            $ErrorActionPreference = 'Continue'
            & $Executable --session_name $Session --terminate_existing_session 2>&1
        }
        $stopCode = $LASTEXITCODE
        foreach ($line in $stopLines) { $Recorder.Line([string]$line) }
        $Recorder.Line("stop_exit_code=$stopCode")
        if (-not $proc.WaitForExit(15000)) {
            $Recorder.Line("status=failed_flush timeout_ms=15000; CSV may be incomplete")
            $proc.Kill()
            $proc.WaitForExit()
            return
        }
    }
    $proc.WaitForExit()
    $bytes = if ([IO.File]::Exists($Csv)) { ([IO.FileInfo]$Csv).Length } else { 0 }
    $Recorder.Line("status=exited exit_code=$($proc.ExitCode) csv_bytes=$bytes")
    if ($proc.ExitCode -ne 0 -or $bytes -eq 0) {
        $Recorder.Line("status=invalid_capture; inspect ETW permissions, recorder output and target presents")
        Write-Warning "PresentMon nao forneceu uma coleta completa nesta rodada. Consulte o log presentmon."
    }
}

$LogFile = Join-Path $LogsDir "larp-play-$Ts.log"
$gameArgs = 'run "' + $GameExe + '"'
if (-not $DryRun) { $gameArgs += ' --execute' }
$gameArgs += ' --console series-s'
if ($StreamBudget -gt 0) { $gameArgs += " --stream-budget $StreamBudget" }
$budgetText = if ($StreamBudget -eq 0) { 'auto' } else { [string]$StreamBudget }
$mode = if ($Benchmark) { 'benchmark' } else { 'jogo' }

# CLI que produziu quadros com --process_id no Windows deste notebook.
$rtssPresentMon = 'C:\Program Files (x86)\RivaTuner Statistics Server\Plugins\Client\PresentMonDataProvider\PresentMon-2.3.1-x64.exe'
$pmon = $rtssPresentMon
if ($Benchmark -and $PresentMon -and -not [IO.File]::Exists($pmon)) {
    $pmon = 'C:\Program Files\NVIDIA Corporation\FrameView\bin\PresentMon_x64.exe'
}
$presentMonLocalTime = $Benchmark -and $WorkstepsConjuntos -and $PresentMon -and $pmon -eq $rtssPresentMon
$nvsmi = 'C:\Windows\System32\nvidia-smi.exe'
$nvsmiProc = $null
$recorder = $null
$memoryWriter = $null
$game = $null
$runFinished = $false
$gameExit = 1
$memoryWarning = $false
$captureTimer = [bool]$Capture
$thermalEnded = $false
$collectorEnded = $false

try {
    # CreateNew reserva o RunId e evita sobrescrever logs em partidas concorrentes.
    $game = [LarpRunLog]::new($LogFile, $true)
    if ($Benchmark) {
        $pmDir = Join-Path $Root 'perfilar\presentmon'
        $thermDir = Join-Path $Root 'perfilar\termica'
        New-Item -ItemType Directory -Path $thermDir -Force -ErrorAction Stop | Out-Null
        $pmCsv = Join-Path $pmDir "presentmon-$Ts.csv"
        $pmErr = Join-Path $pmDir "presentmon-$Ts.err.log"
        $memCsv = Join-Path $thermDir "mem-proc-$Ts.csv"
        $thermCsv = Join-Path $thermDir "gpu-termica-$Ts.csv"
        $capDir = Join-Path $Root "capturas\rodada-$Ts"
        foreach ($artifact in $pmCsv, $pmErr, $memCsv, $thermCsv, $capDir) {
            if (Test-Path -LiteralPath $artifact) { throw "RunId $Ts ja possui artefato: $artifact" }
        }
        if ($Capture) {
            New-Item -ItemType Directory -Path $capDir -ErrorAction Stop | Out-Null
            $env:LARP_CAPTURE = $capDir
        }
        if ($CardTimes) { $env:LARP_CARD_TIMES = '1' }
        if ($PresentMon) {
            New-Item -ItemType Directory -Path $pmDir -Force -ErrorAction Stop | Out-Null
            $recorder = [LarpRunLog]::new($pmErr, $false)
        }
        $memoryWriter = [IO.StreamWriter]::new($memCsv, $false, [Text.Encoding]::UTF8)
        $memoryWriter.AutoFlush = $true
        $memoryWriter.WriteLine('TimestampUtc,ProcessId,PrivateWorkingSetMB,PrivateCommitMB,SystemFreeRamMB,SystemCommitFreeMB')
    }
    if ($Benchmark) {
        $binaryHash = Get-LarpExeSha256 $BinExe
        if ($WorkstepsConjuntos -and $binaryHash -ne $expectedHash) { throw 'O binario WS-04-05 mudou antes da partida.' }
        $game.Line('launcher binary_sha256=' + $binaryHash)
        if ($TypedBufferAudit) { $game.Line("launcher typed_buffer_audit=1 cache_dir=$CacheDir") }
        if ($WorkstepsConjuntos) {
            $game.Line('launcher profile=WS-04-05 audio_async=1 present_policy=auto stream_diag=1')
            $game.Line("launcher pso_trace=1 display=$($selected.Device) physical=${monW}x${monH} hz=$monHz resolution=$chosenRes mode=$DisplayMode sharpening=$Sharpening")
            if ($presentMonLocalTime) {
                $game.Line('launcher presentmon_timezone_id=' + [TimeZoneInfo]::Local.Id)
            }
        }
    }
    $runHeader = "launcher run_id=$Ts process_id={pid} mode=$mode stream_budget=$budgetText card_times=$([int]($Benchmark -and $CardTimes)) capture=$([int]($Benchmark -and $Capture)) presentmon=$([int]($Benchmark -and $PresentMon))"
    $game.Start($BinExe, $gameArgs, $Root, $runHeader)
    $target = $game.Child
    if ($Benchmark) {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        if ($PresentMon) {
            $session = "LarpBench-$Ts-$($target.Id)"
            $recorder.Line("status=starting session=$session process_id=$($target.Id) admin=$isAdmin collector=$pmon")
            try {
                $recordArgs = "--session_name $session --process_id $($target.Id) --no_console_stats --output_file ""$pmCsv"""
                if ($presentMonLocalTime) { $recordArgs += ' --date_time' }
                $recorder.Start($pmon, $recordArgs, $Root, $null)
                $recorder.Line("status=started recorder_pid=$($recorder.Child.Id)")
            } catch {
                $recorder.Line("status=start_failed error=$($_.Exception.GetBaseException().Message)")
                Write-Warning "PresentMon indisponivel; detalhes em $pmErr"
            }
        }
        try {
            $nvsmiProc = Start-Process -FilePath $nvsmi -ArgumentList @(
                '--query-gpu=timestamp,temperature.gpu,power.draw,clocks.current.graphics,clocks.current.memory,utilization.gpu,memory.used,clocks_event_reasons.active',
                '--format=csv', '-l', '2', '-f', """$thermCsv"""
            ) -WindowStyle Hidden -PassThru -ErrorAction Stop
        } catch {
            $game.Line("launcher thermal_error=$($_.Exception.GetBaseException().Message)")
        }
        $nextSample = 0L
        $nextCapture = 25000L
        while (-not $target.HasExited) {
            $now = $clock.ElapsedMilliseconds
            if ($now -ge $nextSample) {
                try {
                    $memoryWriter.WriteLine([LarpBenchMemory]::Sample($target))
                } catch {
                    if (-not $memoryWarning -and -not $target.HasExited) {
                        $game.Line("launcher memory_error=$($_.Exception.GetBaseException().Message)")
                        $memoryWarning = $true
                    }
                }
                $nextSample = $now + 2000 - ($now % 2000)
            }
            if ($captureTimer -and $now -ge $nextCapture) {
                try { [IO.File]::WriteAllText((Join-Path $capDir 'now'), '') }
                catch { $game.Line("launcher capture_timer_error=$($_.Exception.GetBaseException().Message)"); $captureTimer = $false }
                $nextCapture += 20000
            }
            if ($nvsmiProc -and -not $thermalEnded -and $nvsmiProc.HasExited) {
                $game.Line("launcher thermal_early_exit=$($nvsmiProc.ExitCode)")
                $thermalEnded = $true
            }
            if ($recorder -and $recorder.Child -and -not $collectorEnded -and $recorder.Child.HasExited -and -not $target.HasExited) {
                $recorder.Line("status=early_exit exit_code=$($recorder.Child.ExitCode) target_running=1")
                $collectorEnded = $true
                Write-Warning "PresentMon encerrou antes do alvo; detalhes em $pmErr"
            }
            $deadline = $nextSample
            if ($captureTimer) { $deadline = [Math]::Min($nextSample, $nextCapture) }
            $null = $target.WaitForExit([int][Math]::Max(1L, $deadline - $clock.ElapsedMilliseconds))
        }
    }
    $target.WaitForExit()
    $gameExit = $target.ExitCode
    $game.Line("launcher exit_code=$gameExit end_utc=$([DateTime]::UtcNow.ToString('o'))")
    $runFinished = $true
} finally {
    # Um Ctrl+C no launcher encerra somente o filho que esta sessao iniciou.
    if ($game -and $game.Child -and -not $runFinished) {
        try {
            if (-not $game.Child.HasExited) { $game.Child.Kill() }
            $game.Child.WaitForExit()
        } catch { Write-Warning "Falha ao finalizar o processo desta rodada: $_" }
    }
    if ($memoryWriter) { $memoryWriter.Dispose() }
    if ($nvsmiProc) {
        try {
            if (-not $nvsmiProc.HasExited) { $nvsmiProc.Kill(); $nvsmiProc.WaitForExit() }
        } catch { Write-Warning "nvidia-smi: $_" } finally { $nvsmiProc.Dispose() }
    }
    if ($recorder) {
        try { Stop-PresentMonRecorder $recorder $pmon $session $pmCsv }
        finally {
            if ($recorder.LogError) { Write-Warning "Erro no log PresentMon: $($recorder.LogError)" }
            $recorder.Dispose()
        }
    }
    if ($game) {
        if ($game.LogError) { Write-Warning "Erro no log do jogo: $($game.LogError)" }
        $game.Dispose()
    }
}
if ($Benchmark -and $runFinished) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'perfilar\Analisar-Ultima-Rodada-Larp.ps1') -RunId $Ts
    if ($LASTEXITCODE -ne 0) {
        $reportExit = $LASTEXITCODE
        Write-Warning "Falha no relatorio da rodada $Ts (codigo $reportExit)."
        if ($WorkstepsConjuntos -and $gameExit -eq 0) { exit $reportExit }
    }
}
exit $gameExit
