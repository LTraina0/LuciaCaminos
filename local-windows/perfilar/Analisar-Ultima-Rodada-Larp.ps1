[CmdletBinding()]
param(
    [ValidatePattern('^\d{8}-\d{6}$')]
    [string]$RunId
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$invariant = [Globalization.CultureInfo]::InvariantCulture

function Get-NewestRunId([string]$LogDirectory) {
    $file = Get-ChildItem -LiteralPath $LogDirectory -Filter 'larp-play-*.log' -File |
        Where-Object { $_.BaseName -cmatch '^larp-play-\d{8}-\d{6}$' } |
        Sort-Object Name -Descending | Select-Object -First 1
    if ($file) { return $file.BaseName.Substring('larp-play-'.Length) }
}

function Get-LarpQuantile {
    param([double[]]$Sorted, [double]$Fraction)
    $index = ($Sorted.Length - 1) * $Fraction
    $lo = [int][math]::Floor($index)
    $hi = [int][math]::Ceiling($index)
    $Sorted[$lo] + ($Sorted[$hi] - $Sorted[$lo]) * ($index - $lo)
}

function Get-LarpSummary {
    param([double[]]$Values)
    if ($null -eq $Values -or $Values.Length -eq 0) { return }
    $sorted = [double[]]$Values.Clone()
    [array]::Sort($sorted)
    $sum = 0.0
    foreach ($value in $sorted) { $sum += $value }
    [pscustomobject]@{
        Count = $sorted.Length
        Mean = $sum / $sorted.Length
        P50 = Get-LarpQuantile $sorted 0.50
        P95 = Get-LarpQuantile $sorted 0.95
        P99 = Get-LarpQuantile $sorted 0.99
        Min = $sorted[0]
        Max = $sorted[-1]
        Sorted = $sorted
    }
}

function Format-LarpNumber([double]$Value) {
    $Value.ToString('0.###', [Globalization.CultureInfo]::InvariantCulture)
}

function Add-LarpMetricRow {
    param($Report, [string]$Label, [double[]]$Values)
    $stats = Get-LarpSummary $Values
    if ($null -eq $stats) {
        $Report.Add("| $Label | 0 | N/D | N/D | N/D | N/D | N/D |")
        return
    }
    $cells = foreach ($metric in 'Mean','P50','P95','Min','Max') {
        Format-LarpNumber $stats.$metric
    }
    $Report.Add("| $Label | $($stats.Count) | $($cells -join ' | ') |")
}

function Write-LarpMetrics {
    param([string[]]$LogLines, [System.Collections.Generic.List[string]]$Report, [switch]$Combined)
    $series = [ordered]@{}
    foreach ($key in 'Fps','Frame','Prep','Busy','Graphics','Between','Unsent','CopyWait','Readback','Local','Budget','Resident') {
        $series[$key] = New-Object 'System.Collections.Generic.List[double]'
    }
    # O host imprime o resumo da janela, logo depois DXGI, cardzones e o
    # working set ocasional. O início de qualquer bloco invalida o anterior.
    $zones = [ordered]@{
        Between = 'between lists'
        Unsent = 'between lists: a submission not yet sent'
        CopyWait = 'between lists: a submission sent and not begun, behind a wait for the copy queue'
        Readback = "between lists: the lists' read-backs of their timestamps, by one in \d+ measured"
    }
    $windows = New-Object 'System.Collections.Generic.List[object]'
    $begin = $end = $previousFrame = $block = $null
    $nativeCount = 0
    $num = '\d+(?:\.\d+)?'
    foreach ($line in $LogLines) {
        $stamp = $null
        if ($line -match '^\s*(?<utc>\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?Z)\s') {
            $stamp = [DateTimeOffset]::Parse($Matches.utc, [Globalization.CultureInfo]::InvariantCulture)
            if ($null -eq $begin -or $stamp -lt $begin) { $begin = $stamp }
            if ($null -eq $end -or $stamp -gt $end) { $end = $stamp }
        }
        if ($line -match 'times between presents over (\d+) frames') {
            $block = $null
            continue
        }
        if ($line -match "($num) fps, ($num) ms/frame .*?, (\d+) draws/frame;") {
            $nativeCount++
            $fps = [double]$Matches[1]
            $ms = [double]$Matches[2]
            $draws = [int]$Matches[3]
            $block = $null
            if ($draws -ge 500) {
                $block = [pscustomobject]@{ StartUtc = $previousFrame; EndUtc = $stamp }
                $windows.Add($block)
                $series.Frame.Add($ms)
                $series.Fps.Add($fps)
                if ($line -match "\(($num) ms preparing:") { $series.Prep.Add([double]$Matches[1]) }
                if ($line -match "the card about ($num)% busy") { $series.Busy.Add([double]$Matches[1]) }
            }
            $previousFrame = $stamp
            continue
        }
        if ($null -eq $block) { continue }
        if ($line -match "card's own in use (\d+) MB of a budget of (\d+) MB") {
            $series.Local.Add([double]$Matches[1])
            $series.Budget.Add([double]$Matches[2])
        }
        elseif ($line -match "the card's time by what ran .*?graphics queue ($num) ms") {
            $series.Graphics.Add([double]$Matches[1])
            foreach ($key in $zones.Keys) {
                # O relatório cardzones lista apenas os quarenta maiores termos.
                # Um termo ausente (ou apenas de compute) fica sem amostra.
                $pattern = '(?:; |: )' + $zones[$key] + " ($num) \("
                if ($line -match $pattern) { $series[$key].Add([double]$Matches[1]) }
            }
        }
        elseif ($line -match 'memory: process (\d+) MB private and resident') {
            $series.Resident.Add([double]$Matches[1])
        }
    }
    $Report.Add('## Gameplay no log nativo')
    $Report.Add('')
    $Report.Add("Janelas com pelo menos 500 draws/frame: $($windows.Count) de $nativeCount. Cada amostra representa uma janela. Os percentis usam interpolação linear e preservam os picos.")
    $Report.Add('')
    if ($Combined) {
        $Report.Add('Nesta build o host acumula tempo, quadros e draws desde o resumo anterior. A publicação ocorre em geral a cada 5 s. O filtro de 500 draws/frame usa a média publicada de cada janela.')
        $durations = @(foreach ($window in $windows) {
            if ($window.StartUtc -and $window.EndUtc -gt $window.StartUtc) {
                ($window.EndUtc - $window.StartUtc).TotalSeconds
            }
        })
        if ($durations.Count) {
            $duration = Get-LarpSummary $durations
            $Report.Add(('Gameplay com os dois limites UTC observados: {0} de {1} janelas. Tempo entre publicações em segundos: mín {2}, p50 {3}, máx {4}.' -f $duration.Count,$windows.Count,(Format-LarpNumber $duration.Min),(Format-LarpNumber $duration.P50),(Format-LarpNumber $duration.Max)))
        } else { $Report.Add('Duração observada entre publicações de gameplay: N/D.') }
    } else {
        $Report.Add('O host publica a cada cerca de 5 s. FPS e draws medem o último intervalo de pelo menos 1 s. As zonas gráficas e as amostras externas são associadas ao bloco entre publicações pelo valor final de draws.')
    }
    $Report.Add('')
    $Report.Add('| Métrica | Amostras | Média | p50 | p95 | Mín | Máx |')
    $Report.Add('|---|---:|---:|---:|---:|---:|---:|')
    $names = [ordered]@{
        Fps = 'FPS da janela'
        Frame = 'Tempo de quadro da janela (ms)'
        Prep = 'CPU preparando (ms)'
        Busy = 'GPU ocupada, estimativa nativa (%)'
        Graphics = 'Dentro das listas gráficas (ms)'
        Between = 'Entre listas gráficas (ms)'
        Unsent = 'Submissão ainda não enviada (ms)'
        CopyWait = 'Após espera da fila de cópia (ms)'
        Readback = 'Readback de timestamps, estimativa (ms)'
        Local = 'VRAM dedicada DXGI em uso (MiB)'
        Budget = 'Orçamento dedicado DXGI (MiB)'
        Resident = 'RAM privada residente, amostras esparsas do log (MiB)'
    }
    foreach ($key in $names.Keys) { Add-LarpMetricRow $Report $names[$key] $series[$key].ToArray() }
    if ($series.Graphics.Count -gt 0) {
        $over30 = 0
        $over25 = 0
        foreach ($ms in $series.Graphics) {
            if ($ms -gt 1000.0/30) { $over30++ }
            if ($ms -gt 1000.0/25) { $over25++ }
        }
        $Report.Add('')
        $Report.Add("Listas gráficas acima de 1000/30 ms: $over30/$($series.Graphics.Count). Acima de 40 ms: $over25/$($series.Graphics.Count).")
    }
    $Report.Add('')
    $Report.Add('Graphics queue já exclui between lists. Os componentes das lacunas podem se sobrepor. N/D indica ausência de medição publicada para a janela.')
    $Report.Add('')
    [pscustomobject]@{ Windows = $windows.ToArray(); StartUtc = $begin; EndUtc = $end }
}

function ConvertFrom-PresentMonNumber([string]$Text) {
    [double]$value = 0
    if ([double]::TryParse($Text, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value) -and
        -not [double]::IsNaN($value) -and -not [double]::IsInfinity($value) -and $value -ge 0) {
        return $value
    }
}

function Write-PresentMonDistribution($Main, $Report, [switch]$BusyPercentiles) {
    $stats = Get-LarpSummary $main.Frame.ToArray()
    $tailCount = [int][math]::Ceiling($stats.Count / 100.0)
    $tailMs = 0.0
    for ($i = $stats.Count - $tailCount; $i -lt $stats.Count; $i++) { $tailMs += $stats.Sorted[$i] }
    $Report.Add("FPS médio: $(Format-LarpNumber (1000.0 / $stats.Mean)). Frametime (ms): p50 $(Format-LarpNumber $stats.P50), p95 $(Format-LarpNumber $stats.P95), p99 $(Format-LarpNumber $stats.P99).")
    $Report.Add("1% Low: $(Format-LarpNumber (1000.0 * $tailCount / $tailMs)) FPS (inverso do frametime médio da cauda mais lenta, $tailCount de $($stats.Count) quadros, arredondando 1% para cima).")
    foreach ($threshold in 18,25,30) {
        $n = 0
        foreach ($ms in $main.Frame) { if ($ms -le 1000.0/$threshold) { $n++ } }
        $Report.Add("Quadros >= $threshold FPS: $n/$($stats.Count) ($(Format-LarpNumber (100.0*$n/$stats.Count))%).")
    }
    foreach ($kind in 'CPU','GPU') {
        $busyStats = Get-LarpSummary $main.$kind.ToArray()
        if ($null -ne $busyStats) {
            $Report.Add("$kind Busy médio: $(Format-LarpNumber $busyStats.Mean) ms ($($busyStats.Count) amostras).")
            if ($BusyPercentiles) {
                $Report.Add("$kind Busy (ms): p50 $(Format-LarpNumber $busyStats.P50), p95 $(Format-LarpNumber $busyStats.P95), p99 $(Format-LarpNumber $busyStats.P99).")
            }
        } else {
            $Report.Add("$kind Busy médio: N/D (coluna ausente ou sem amostras válidas).")
        }
    }
}

function Write-PresentMonGameplay($Path, $Cols, $Main, $ProcessId, $CpuCol, $GpuCol, $Windows, $TimeZoneId, $RunClock, $Report) {
    $Report.Add('')
    $Report.Add('### Gameplay por intervalos entre presents')
    $Report.Add('')
    if ('TimeInDateTime' -notin $Cols -or 'MsBetweenPresents' -notin $Cols -or 'SwapChainAddress' -notin $Cols) {
        $Report.Add('N/D. O recorte exige TimeInDateTime, MsBetweenPresents e SwapChainAddress. Relógios relativos não fornecem UTC.')
        return
    }
    try { $zone = [TimeZoneInfo]::FindSystemTimeZoneById($TimeZoneId) }
    catch { $Report.Add('N/D. Identificador de fuso horário do launcher ausente, conflitante ou inválido.'); return }

    if (!$RunClock -or !$RunClock.Start -or !$RunClock.End) {
        $Report.Add('N/D. Faltam os limites da sessão para verificar o relógio do coletor.')
        return
    }
    $offset = [TimeSpan]::Zero
    if ($RunClock.LocalOrigin) {
        # PresentMon v2.3.1, sessão ETW ao vivo/QPC: mStartFileTime já está em
        # hora local antes de TimestampToLocalSystemTime aplicar o fuso outra vez.
        $offset = $zone.GetUtcOffset($RunClock.Start)
        if ($zone.GetUtcOffset($RunClock.End) -ne $offset) {
            $Report.Add('N/D. O deslocamento UTC mudou durante a sessão do PresentMon 2.3.1.')
            return
        }
        $Report.Add("PresentMon 2.3.1/QPC. Deslocamento adicional removido da origem local: $offset.")
    }
    # Só o encontro de limites idênticos permite unir duas janelas observadas.
    $starts = [Collections.Generic.List[long]]::new()
    $ends = [Collections.Generic.List[long]]::new()
    foreach ($window in $Windows) {
        if (!$window.StartUtc -or $window.EndUtc -le $window.StartUtc) { continue }
        $start = $window.StartUtc.UtcTicks
        $end = $window.EndUtc.UtcTicks
        if ($ends.Count -and $start -lt $ends[$ends.Count - 1]) {
            $Report.Add('N/D. As janelas UTC nativas se sobrepõem ou recuam no tempo.')
            return
        }
        if ($ends.Count -and $start -eq $ends[$ends.Count - 1]) { $ends[$ends.Count - 1] = $end }
        else { $starts.Add($start); $ends.Add($end) }
    }
    if (!$starts.Count) { $Report.Add('N/D. Nenhuma janela de gameplay com início e fim UTC observados.'); return }
    $kept = @{
        Frame = [Collections.Generic.List[double]]::new()
        CPU = [Collections.Generic.List[double]]::new()
        GPU = [Collections.Generic.List[double]]::new()
    }
    $previous = $null
    $firstClock = $lastClock = $null
    $invalidClock = 0
    $mismatches = 0
    $rangesHit = [Collections.Generic.HashSet[int]]::new()
    # Relê só a série escolhida pela medição da sessão, sem guardar linhas do CSV na memória.
    Import-Csv -LiteralPath $Path -ErrorAction Stop | ForEach-Object {
        $row = $_
        if ($row.ProcessID -ne [string]$ProcessId -or !$row.SwapChainAddress -or
            "PID $ProcessId / $($row.SwapChainAddress)" -ne $Main.Key -or
            ('Application' -in $Cols -and ($row.Application -split '[\\/]')[-1] -ne 'larp.exe')) { return }
        $local = [datetime]::MinValue
        $clock = $row.TimeInDateTime
        # PresentMon 2.3.1 publica a hora civil sem offset, com nove dígitos de fração.
        if ($clock -notmatch '^\d{4}-\d{1,2}-\d{1,2} \d{1,2}:\d{2}:\d{2}\.\d{9}$' -or
            ![datetime]::TryParseExact($clock.Substring(0,$clock.Length-2), 'yyyy-M-d H:mm:ss.fffffff',
                $invariant,[Globalization.DateTimeStyles]::None,[ref]$local) -or
            $zone.IsAmbiguousTime($local) -or $zone.IsInvalidTime($local)) {
            $invalidClock++
            $previous = $null
            return
        }
        $end = [TimeZoneInfo]::ConvertTimeToUtc($local,$zone).Ticks - $offset.Ticks
        if ($null -eq $firstClock) { $firstClock = $end }
        $lastClock = $end
        $start = $previous
        $previous = $end
        $ms = ConvertFrom-PresentMonNumber $row.MsBetweenPresents
        if ($null -eq $start -or $null -eq $ms -or $ms -le 0) { return }
        # Resolução do DateTime: 100 ns. Tolera 1 microssegundo entre as duas representações.
        if ($end -le $start -or [math]::Abs(($end - $start) / 10000.0 - $ms) -gt 0.001) { $mismatches++; return }
        $range = $starts.BinarySearch($start)
        if ($range -ge 0) { return } # início exatamente na borda externa
        $range = (-bnot $range) - 1
        if ($range -lt 0 -or $end -ge $ends[$range]) { return }
        [void]$rangesHit.Add($range)
        $kept.Frame.Add($ms)
        if ($CpuCol) {
            $busy = ConvertFrom-PresentMonNumber $row.$CpuCol
            if ($null -ne $busy) { $kept.CPU.Add($busy) }
        }
        if ($GpuCol) {
            $busy = ConvertFrom-PresentMonNumber $row.$GpuCol
            if ($null -ne $busy) { $kept.GPU.Add($busy) }
        }
    }
    if ($null -eq $firstClock -or $firstClock -lt $RunClock.Start.UtcTicks -or $lastClock -gt $RunClock.End.UtcTicks) {
        $Report.Add('N/D. Os extremos do CSV não conferem com a vida do processo nesta rodada.')
        return
    }
    $Report.Add("Série $($Main.Key). Fuso gravado: $TimeZoneId. As duas apresentações consecutivas devem cair estritamente dentro de uma faixa UTC com média nativa >= 500 draws/frame. Janelas contíguas formam uma faixa.")
    $Report.Add("Cobertura: $($kept.Frame.Count) de $($Main.Frame.Count) intervalos positivos da série e $($rangesHit.Count) de $($starts.Count) faixas UTC. Linhas com hora inválida ou ambígua: $invalidClock. Pares com relógio divergente de MsBetweenPresents: $mismatches.")
    if (!$kept.Frame.Count) { $Report.Add('N/D. Nenhum intervalo pareado.'); return }
    Write-PresentMonDistribution $kept $Report -BusyPercentiles
    return $kept.Frame.Count
}

function Write-PresentMonMetrics {
    param([string]$Path, [System.Collections.Generic.List[string]]$Report, [int]$ProcessId = 0, [switch]$Combined, $Windows, [string]$TimeZoneId, $RunClock, [ref]$GameplayCount)
    $Report.Add('## PresentMon')
    $Report.Add('')
    $Report.Add("CSV da rodada: $Path")
    if ($Combined -and $ProcessId -le 0) {
        $Report.Add('N/D. O log do teste conjunto não identifica o PID do launcher.')
        return 0
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $Report.Add('N/D. O CSV do PresentMon desta rodada está ausente.')
        return 0
    }
    try {
        $header = Get-Content -LiteralPath $Path -TotalCount 1 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($header)) {
            $Report.Add('N/D. O CSV está vazio.')
            return 0
        }
        # Le um cabeçalho CSV real, inclusive campos entre aspas e arquivo sem linhas.
        $probe = @([string]$header,'0') | ConvertFrom-Csv -ErrorAction Stop
        $cols = $probe.PSObject.Properties.Name
        $timeCol = @('MsBetweenPresents','FrameTime','CPUFrameTime') | Where-Object { $_ -in $cols } | Select-Object -First 1
        $cpuCol = @('CPUBusy','MsCPUBusy') | Where-Object { $_ -in $cols } | Select-Object -First 1
        $gpuCol = @('GPUBusy','MsGPUBusy') | Where-Object { $_ -in $cols } | Select-Object -First 1
        if (-not $timeCol -or ($ProcessId -gt 0 -and 'ProcessID' -notin $cols)) {
            $Report.Add('N/D. Cabeçalho inválido. Falta a coluna de frametime ou o PID necessário para identificar o processo.')
            return 0
        }
        $flipCounts = @{}
        $flipCols = @('PresentMode','SyncInterval','PresentFlags','AllowsTearing')
        $readFlip = $Combined -and $ProcessId -gt 0 -and @($flipCols | Where-Object { $_ -notin $cols }).Count -eq 0
        $streams = @{}
        $rowCount = 0
        $valid = 0
        Import-Csv -LiteralPath $Path -ErrorAction Stop | ForEach-Object {
            $rowCount++
            $matchProcess = ($ProcessId -eq 0 -or $_.ProcessID -eq [string]$ProcessId)
            if ('Application' -in $cols -and (($_.Application -split '[\\/]')[-1] -ne 'larp.exe')) { $matchProcess = $false }
            if ($matchProcess) {
                $ms = ConvertFrom-PresentMonNumber $_.$timeCol
                if ($null -ne $ms -and $ms -gt 0) {
                    $key = 'principal'
                    if ('ProcessID' -in $cols) { $key = "PID $($_.ProcessID)" }
                    if ('SwapChainAddress' -in $cols) { $key += " / $($_.SwapChainAddress)" }
                    if (-not $streams.ContainsKey($key)) {
                        $streams[$key] = [pscustomobject]@{
                            Key = $key
                            Frame = New-Object 'System.Collections.Generic.List[double]'
                            CPU = New-Object 'System.Collections.Generic.List[double]'
                            GPU = New-Object 'System.Collections.Generic.List[double]'
                        }
                    }
                    $stream = $streams[$key]
                    $stream.Frame.Add($ms)
                    $valid++
                    if ($readFlip -and $_.PresentMode -match '\S' -and $_.SyncInterval -match '^\d+$' -and
                        $_.PresentFlags -match '^(?:\d+|0x[0-9a-f]+)$' -and $_.AllowsTearing -match '^[01]$') {
                        $flip = '{0} / {1} / {2} / {3}' -f $_.PresentMode,$_.SyncInterval,$_.PresentFlags,$_.AllowsTearing
                        $flipCounts[$flip]++
                    }
                    if ($cpuCol) {
                        $busy = ConvertFrom-PresentMonNumber $_.$cpuCol
                        if ($null -ne $busy) { $stream.CPU.Add($busy) }
                    }
                    if ($gpuCol) {
                        $busy = ConvertFrom-PresentMonNumber $_.$gpuCol
                        if ($null -ne $busy) { $stream.GPU.Add($busy) }
                    }
                }
            }
        }
    } catch {
        $Report.Add("N/D. Falha lendo o CSV do PresentMon: $($_.Exception.Message)")
        return 0
    }
    if ($valid -eq 0) {
        $Report.Add("N/D. Cabeçalho lido. $rowCount linhas e zero quadros válidos do processo.")
        return 0
    }
    # Não misturar intervalos de cadências independentes em uma distribuição.
    $main = $streams.Values | Sort-Object @{Expression={$_.Frame.Count};Descending=$true}, Key | Select-Object -First 1
    $Report.Add("Cabeçalho válido. $rowCount linhas, $valid quadros positivos do processo, $($main.Frame.Count) na série com mais quadros ($($main.Key)). Coluna: $timeCol. Escopo: sessão do processo, incluindo menus.")
    Write-PresentMonDistribution $main $Report
    if ($Combined) {
        $Report.Add('')
        $Report.Add("Apresentações do PID $ProcessId em todas as cadeias. Agrupamento por modo / SyncInterval / PresentFlags / AllowsTearing.")
        if (!$flipCounts.Count) {
            $Report.Add('N/D. Campos de apresentação ausentes ou sem valores válidos.')
        } else {
            $reported = 0
            foreach ($item in ($flipCounts.GetEnumerator() | Sort-Object Name)) {
                $Report.Add(('- {0} — {1} quadros' -f $item.Key,$item.Value))
                $reported += $item.Value
            }
            $Report.Add("Cobertura de apresentação: $reported de $valid quadros com frametime positivo. O CSV não identifica a tela física.")
        }
        try { $GameplayCount.Value = [int](Write-PresentMonGameplay $Path $cols $main $ProcessId $cpuCol $gpuCol $Windows $TimeZoneId $RunClock $Report) }
        catch { $Report.Add("N/D. Falha ao cruzar as janelas de gameplay: $($_.Exception.Message)") }
    }
    return $valid
}

function Write-CombinedSignals([string[]]$LogLines, $Report) {
    $Report.Add('## Evidências do teste conjunto')
    $Report.Add('')
    # A sequência nativa preserva a troca de saída mesmo quando os parâmetros não mudam.
    $dlssSizes = @{}
    $audioCount = $displayCount = $intervals = $queueSamples = $queueUnavailable = 0
    [long]$budgetDenied = 0
    [long]$arenaDenied = 0
    [long]$rollbacks = 0
    [long]$budgetMin = [long]::MaxValue
    [long]$budgetMax = 0
    [long]$usedMax = 0
    [long]$queuedMax = 0
    [long]$runningMax = 0
    [long]$ageMax = 0
    foreach ($line in $LogLines) {
        if ($line -match '^launcher binary_sha256=([0-9a-f]{64})$') {
            $Report.Add("- SHA-256 do executável: $($Matches[1])")
        } elseif ($line -match 'larp_gpu::dlss: DLSS: feature made render=([1-9]\d*)x([1-9]\d*) output=([1-9]\d*)x([1-9]\d*)\b') {
            $sizes = '{0}x{1} para {2}x{3}' -f $Matches[1],$Matches[2],$Matches[3],$Matches[4]
            if (!$dlssSizes.ContainsKey($sizes)) {
                $scaleX = Format-LarpNumber (100 * [double]$Matches[1] / [double]$Matches[3])
                $scaleY = Format-LarpNumber (100 * [double]$Matches[2] / [double]$Matches[4])
                $Report.Add("- DLSS criado: $sizes (renderização para saída). Escala por eixo: $scaleX% horizontal e $scaleY% vertical.")
                $dlssSizes[$sizes] = $true
            }
        } elseif ($line -match 'larp_hle::modules::apu: audio decoder connected streams=(\d+) memory=(\d+) options=(\d+) workers=(\d+)') {
            $audioCount++
            $Report.Add(('- XAPU: {0} workers criados, {1} streams configurados, {2} bytes, options={3}.' -f $Matches[4],$Matches[1],$Matches[2],$Matches[3]))
        } elseif ($line -match '^(?<utc>\S+)\s+INFO\s+larp_gpu::present_policy:\s+(?<decision>(?:presenting window moved to output|presentation policy for window output|native present parameters)\s+.+)$') {
            $displayCount++
            $Report.Add(('- {0} {1}' -f $Matches.utc,$Matches.decision))
        } elseif ($line -match 'stream diagnostic: pager interval\b.*?\brefused_budget=(\d+) maps_undone=(\d+) refused_room=(\d+) pool_used_bytes=(\d+) pool_budget_bytes=(\d+)\b') {
            $intervals++
            $budgetDenied += [long]$Matches[1]
            $rollbacks += [long]$Matches[2]
            $arenaDenied += [long]$Matches[3]
            $usedMax = [math]::Max($usedMax,[long]$Matches[4])
            $budgetMin = [math]::Min($budgetMin,[long]$Matches[5])
            $budgetMax = [math]::Max($budgetMax,[long]$Matches[5])
        } elseif ($line -match 'stream diagnostic: submitted storage reads waiting=(\d+) running=(\d+) oldest_wait_ms=(\d+)') {
            $queueSamples++
            $queuedMax = [math]::Max($queuedMax,[long]$Matches[1])
            $runningMax = [math]::Max($runningMax,[long]$Matches[2])
            $ageMax = [math]::Max($ageMax,[long]$Matches[3])
        } elseif ($line -match 'stream diagnostic: storage snapshot unavailable\b') {
            $queueUnavailable++
        }
    }
    if (!$dlssSizes.Count) { $Report.Add('- DLSS: dimensões N/D. Nenhuma criação de recurso DLSS com renderização e saída publicada.') }
    $Report.Add('- Compare FPS com a mesma resolução interna e de saída. A R4 registrou 1728x720 para 3440x1440.')
    if (!$audioCount) { $Report.Add('- XAPU: N/D. Nenhuma conexão com contagem de workers publicada.') }
    if (!$displayCount) { $Report.Add('- Apresentação por monitor: N/D. Nenhuma transição ou política publicada.') }
    if ($intervals) {
        $Report.Add("- Pager, $intervals intervalos na sessão. Tentativas recusadas por orçamento: $budgetDenied. Por espaço na arena: $arenaDenied. Mapas desfeitos: $rollbacks.")
        $Report.Add(('- Pool do título. Teto observado de {0} a {1} MiB. Pico de uso amostrado: {2} MiB.' -f (Format-LarpNumber ($budgetMin / 1MB)),(Format-LarpNumber ($budgetMax / 1MB)),(Format-LarpNumber ($usedMax / 1MB))))
    } else { $Report.Add('- Pager: N/D. Nenhum intervalo completo com contadores publicado.') }
    if ($queueSamples) {
        $Report.Add("- DirectStorage, $queueSamples amostras válidas. Máximos amostrados: $queuedMax leituras aguardando, $runningMax em execução, $ageMax ms de espera da leitura submetida mais antiga.")
    } else { $Report.Add('- DirectStorage: N/D. Nenhuma amostra válida de fila publicada.') }
    if ($queueUnavailable) { $Report.Add("- DirectStorage: $queueUnavailable amostras indisponíveis por disputa pelo lock.") }
    $Report.Add('')
    $Report.Add('Os contadores cobrem intervalos publicados na sessão e podem incluir pedidos repetidos. A observação em jogo indica se houve distorção sonora, fragmentação visível ou bloqueio na saída do banco.')
    $Report.Add('')
}

function Get-PipelineOverlapUs($Intervals, [long]$Start, [long]$End) {
    [long]$covered = 0
    [long]$cursor = $Start
    foreach ($span in ($Intervals | Sort-Object Start,End)) {
        $from = [math]::Max($cursor,[long]$span.Start)
        $to = [math]::Min($End,[long]$span.End)
        if ($to -gt $from) { $covered += $to-$from; $cursor = $to }
    }
    $covered
}

function Write-TypedBufferAudit([string[]]$LogLines, $Report) {
    if (-not ($LogLines -match '^launcher typed_buffer_audit=1(?: |$)')) { return }
    $Report.Add('## Formatos tipados e PR #4179')
    $Report.Add('')
    $events = @($LogLines -match 'typed buffer audit: observed')
    $rows = @(
        foreach ($line in $events) {
            $plain = $line -replace '\x1b\[[0-9;]*m',''
            if ($plain -match '(?<stamp>\S+).*typed buffer audit: observed\s+view="?(?<view>SRV|UAV)"?\s+guest_format=(?<guest>\d+)\s+host_format=(?<host>\d+)\s+status=(?<status>-?\d+)\s+support1=(?<support>-?\d+)\s+would_block=(?<block>true|false)') {
                [pscustomobject]@{
                    Stamp=$Matches.stamp; View=$Matches.view; Guest=$Matches.guest; Format=$Matches.host
                    Status=[int]$Matches.status; Support=$Matches.support; Block=($Matches.block -eq 'true')
                }
            }
        }
    )
    if (!$rows.Count) {
        $Report.Add('Sem cobertura confirmada. Nenhum registro válido de buffer tipado nesta rodada.')
        $Report.Add('')
        return
    }
    $blocked = @($rows | Where-Object Block)
    $Report.Add("Primeiros pedidos por par tipo/formato D3D12: $($rows.Count). Pares que o PR barraria: $($blocked.Count).")
    $unread = $events.Count - $rows.Count
    if ($unread) { $Report.Add("Registros ilegíveis: $unread. Conclusão parcial.") }
    $Report.Add('Cobertura: views tipadas que passaram nas validações atuais de SRV/UAV de buffer. Cada par tipo/formato do host aparece uma vez por processo.')
    $Report.Add('')
    if ($blocked.Count) {
        $Report.Add('| Primeiro registro | View | DXGI original → D3D12 | HRESULT | Support1 |')
        $Report.Add('|---|---|---|---:|---:|')
        foreach ($row in $blocked) {
            $Report.Add(('| {0} | {1} | {2} → {3} | 0x{4:X8} | {5} |' -f $row.Stamp,$row.View,$row.Guest,$row.Format,$row.Status,$row.Support))
        }
        $Report.Add('')
    }
}

function Write-PipelinePhases([string[]]$LogLines, $Report) {
    $Report.Add('## Espera dos três pipelines')
    $Report.Add('')
    $keys = @('8c8e4be949f602e662aa75367bfafad7','bc7b1368f8b5c89223c140a68bf86d64','2fc9fe033521b46a4a3558e4ee3b7fdd')
    $events = [Collections.Generic.List[object]]::new()
    $invalid = 0
    foreach ($line in $LogLines) {
        if ($line -notmatch '\bpso_phase\b') { continue }
        $fields = @{}
        foreach ($m in [regex]::Matches($line,'\b(pso|phase|instance|attempt|start_us|end_us|thread)="?([a-zA-Z0-9_()]+)"?')) {
            $fields[$m.Groups[1].Value] = $m.Groups[2].Value
        }
        if ($fields.pso -notin $keys -or !$fields.phase -or !$fields.thread -or
            $fields.instance -notmatch '^[1-9]\d*$' -or $fields.attempt -notmatch '^\d+$' -or
            $fields.start_us -notmatch '^\d+$' -or $fields.end_us -notmatch '^\d+$' -or
            [long]$fields.end_us -lt [long]$fields.start_us) {
            $invalid++
            continue
        }
        $detail = if ($line -match '\bdetail=(.*)$') { $Matches[1].Replace('|','\|') } else { '' }
        $events.Add([pscustomobject]@{ Key=$fields.pso; Instance=$fields.instance; Attempt=$fields.attempt
            Phase=$fields.phase; Thread=$fields.thread; Start=[long]$fields.start_us; End=[long]$fields.end_us; Detail=$detail })
    }
    $Report.Add('Tempos no relógio monotônico do processo. As fases do driver e do shader podem estar dentro da mesma espera do título. Compare os intervalos pela origem em microssegundos e pela instância.')
    $Report.Add('')
    foreach ($key in $keys) {
        $Report.Add("### PSO $key")
        $Report.Add('')
        $perKey = @($events | Where-Object Key -eq $key)
        if (!$perKey.Count) { $Report.Add('Sem evento observado para esta chave.'); $Report.Add(''); continue }
        foreach ($instance in ($perKey | Group-Object Instance)) {
            $queueStart = $requested = $null
            $queueSpans = [Collections.Generic.List[object]]::new()
            $Report.Add("| Instância $($instance.Name) · fase | Tentativa | Thread | Início (µs) | Fim (µs) | Duração (ms) | Detalhe |")
            $Report.Add('|---|---:|---|---:|---:|---:|---|')
            foreach ($e in ($instance.Group | Sort-Object Start,End,@{Expression={ switch ($_.Phase) { 'queue_enqueued' {0} 'queue_requested' {1} default {2} } }})) {
                $Report.Add(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} |' -f $e.Phase,$e.Attempt,$e.Thread,$e.Start,$e.End,(Format-LarpNumber (($e.End-$e.Start)/1000.0)),$e.Detail))
                if ($e.Phase -in 'queue_enqueued','queue_requested' -and $null -eq $queueStart) { $queueStart = $e.Start }
                if ($e.Phase -eq 'queue_requested') { $requested = $e.Start }
                if ($e.Phase -in 'queue_take_worker','queue_take_title') {
                    foreach ($mark in 'queueStart','requested') {
                        $start = if ($mark -eq 'queueStart') { $queueStart } else { $requested }
                        if ($null -eq $start -or $start -gt $e.Start) { continue }
                        if ($mark -eq 'queueStart') { $queueSpans.Add([pscustomobject]@{Phase='queue'; Start=$start; End=$e.Start}) }
                        $label = if ($mark -eq 'queueStart') { 'Entrada até tomada' } else { 'Pedido prioritário até tomada' }
                        $Report.Add(('| {0} | | | {1} | {2} | {3} | |' -f $label,$start,$e.Start,(Format-LarpNumber (($e.Start-$start)/1000.0))))
                    }
                    $queueStart = $requested = $null
                }
            }
            $Report.Add('')
            # An interval belongs to the visible hitch only while the requesting thread is waiting.
            # Disjoint attempts with the same key have different instance IDs.
            $intervals = @($queueSpans.ToArray()) + @($instance.Group)
            $families = [ordered]@{
                'Fila' = @('queue')
                'Mutex da fila' = @('queue_start_lock','queue_claim_lock')
                'Tradutor' = @('shader_translate')
                'Espera por outro shader' = @('shader_wait')
                'Leitura de shader' = @('shader_disk_read')
                'Criação de PSO no driver' = @('driver_blob','driver_compile')
                'Extração do blob no driver' = @('driver_get_blob')
                'Root signature' = @('root_signature')
                'Leitura de blob' = @('blob_read')
            }
            foreach ($wait in ($instance.Group | Where-Object Phase -eq 'title_wait' | Sort-Object Start)) {
                $Report.Add("Espera do título em $($wait.Thread), $($wait.Detail), total $(Format-LarpNumber (($wait.End-$wait.Start)/1000.0)) ms.")
                $observed = [Collections.Generic.List[object]]::new()
                foreach ($family in $families.Keys) {
                    $spans = @($intervals | Where-Object { $_.Phase -in $families[$family] -and $_.End -gt $wait.Start -and $_.Start -lt $wait.End } | Sort-Object Start,End)
                    if (!$spans.Count) { continue }
                    foreach ($span in $spans) { $observed.Add($span) }
                    $covered = Get-PipelineOverlapUs $spans $wait.Start $wait.End
                    $Report.Add("- $family durante a espera: $(Format-LarpNumber ($covered/1000.0)) ms.")
                }
                $union = Get-PipelineOverlapUs $observed.ToArray() $wait.Start $wait.End
                $uncovered = $wait.End-$wait.Start-$union
                $Report.Add("União das fases observadas: $(Format-LarpNumber ($union/1000.0)) ms. Tempo sem fase identificada: $(Format-LarpNumber ($uncovered/1000.0)) ms.")
                $Report.Add('')
            }
        }
    }
    if ($invalid) { $Report.Add("Eventos incompletos ignorados: $invalid."); $Report.Add('') }
}

function Write-RunCrash {
    param(
        [string]$Root,
        [string[]]$LogLines,
        [string]$RunId,
        [Nullable[DateTimeOffset]]$StartUtc,
        [Nullable[DateTimeOffset]]$EndUtc,
        [System.Collections.Generic.List[string]]$Report
    )

    $Report.Add('## Crash da rodada')
    $Report.Add('')
    $contextDir = Join-Path $Root 'data\7952987A\temp'
    $crashLog = Join-Path $Root 'data\7952987A\crashes.log'
    $contextName = 'game_scarlett_master-(?<local>\d{8}-\d{6})-(?<pid>\d+)\.crash\.log'
    $contextRef = "Added file 'crashcontext\.log'\s+\([^)]*[\\/](?<name>$contextName)\)\s*$"
    $terminal = '^(?:larp: (?:unhandled exception|host GPU failure|unimplemented import|panic on thread)\b|host abort \(the process exits with code \d+\))'

    $launcherPid = $null
    $fatalLines = @()
    $contexts = @{}
    foreach ($line in $LogLines) {
        if ($line -match '^launcher run_id=(\d{8}-\d{6}) process_id=(\d+)\b' -and $Matches[1] -eq $RunId) {
            $launcherPid = [long]$Matches[2]
        } elseif ($line -match $contextRef) {
            $contexts[$Matches['name']] = [long]$Matches['pid']
        } elseif ($line -match $terminal) {
            $fatalLines += $line.Trim()
        }
    }
    if ($null -ne $launcherPid) {
        foreach ($name in @($contexts.Keys)) {
            if ($contexts[$name] -ne $launcherPid) { $contexts.Remove($name) }
        }
    }
    $contextPids = @($contexts.Values | Sort-Object -Unique)
    if ($contexts.Count -gt 1) {
        $Report.Add('- Ha mais de um contexto de crash citado. A associacao e ambigua.')
        return
    }
    $knownPid = $launcherPid
    if ($null -eq $knownPid -and $contextPids.Count -eq 1) { $knownPid = $contextPids[0] }

    $matchedBlocks = @()
    # crashes.log is append-only and timestamps have one-second resolution. Compare
    # Unix seconds to avoid rejecting a block in the first second of the log.
    $hasTimeRange = $null -ne $StartUtc -and $null -ne $EndUtc -and $StartUtc -le $EndUtc
    if ($hasTimeRange -and ($null -ne $knownPid -or $fatalLines.Count) -and (Test-Path -LiteralPath $crashLog -PathType Leaf)) {
        $firstSecond = $StartUtc.ToUnixTimeSeconds()
        $lastSecond = $EndUtc.ToUnixTimeSeconds()
        $raw = [IO.File]::ReadAllText($crashLog)
        foreach ($block in [regex]::Split($raw, '(?m)(?=^unix time \d+, process \d+\s*$)')) {
            $blockLines = @($block -split '\r?\n')
            if ($blockLines.Count -lt 2 -or $blockLines[0] -notmatch '^unix time (?<t>\d+), process (?<p>\d+)$') { continue }
            $second = [long]$Matches['t']
            $blockPid = [long]$Matches['p']
            if ($null -ne $knownPid -and $blockPid -ne $knownPid) { continue }
            $signatureMatch = $fatalLines -contains $blockLines[1].Trim()
            # With a confirmed terminal marker the durable write can follow the
            # final timestamped telemetry. PID alone never receives this grace.
            $grace = if ($signatureMatch -or $contexts.Count) { 5 } else { 0 }
            if ($second -lt $firstSecond -or $second -gt ($lastSecond + $grace)) { continue }
            if (($null -eq $knownPid -or $fatalLines.Count) -and -not $signatureMatch) { continue }
            if ($blockLines[1] -notmatch $terminal) { continue }
            $matchedBlocks += [pscustomobject]@{ Pid = $blockPid; Lines = $blockLines; Second = $second }
        }
    }
    $matchedPids = @($matchedBlocks | ForEach-Object { $_.Pid } | Sort-Object -Unique)
    if ($matchedPids.Count -gt 1) {
        $Report.Add('- A falha foi registrada no log da rodada. Mais de um PID apresenta a mesma assinatura no intervalo; detalhes externos ambiguos.')
        return
    }
    if (-not ($fatalLines.Count -or $matchedBlocks.Count -or $contexts.Count)) {
        $Report.Add('- Nenhum crash identificado nesta rodada.')
        return
    }

    # Legacy runs without a context reference can still identify one by the
    # confirmed crash PID and its timestamp, never by the newest file on disk.
    if ($contexts.Count -eq 0 -and $matchedBlocks.Count -and (Test-Path -LiteralPath $contextDir -PathType Container)) {
        $pidAtCrash = $matchedPids[0]
        foreach ($file in Get-ChildItem -LiteralPath $contextDir -Filter "game_scarlett_master-*-$pidAtCrash.crash.log" -File) {
            if ($file.Name -notmatch "^$contextName$") { continue }
            $localTime = [datetime]::MinValue
            if (-not [datetime]::TryParseExact($Matches['local'], 'yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$localTime)) { continue }
            $contextSecond = ([DateTimeOffset]$localTime).ToUnixTimeSeconds()
            if (@($matchedBlocks | Where-Object { [Math]::Abs($_.Second - $contextSecond) -le 5 }).Count) {
                $contexts[$file.Name] = $pidAtCrash
            }
        }
    }
    if ($matchedBlocks.Count) {
        foreach ($entry in $matchedBlocks) {
            $Report.Add(('- crashes.log, PID {0}, UTC {1}.' -f $entry.Pid, [DateTimeOffset]::FromUnixTimeSeconds($entry.Second).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss')))
            # Only the signature and stack belong in this report. Other lines in
            # the append-only block may include debug output of the title.
            $Report.Add('~~~text')
            if ($entry.Lines[1] -match '^larp: unhandled exception 0x[0-9a-f]+ at [\w.+-]+$') {
                $Report.Add($entry.Lines[1])
            } else {
                $Report.Add([regex]::Match($entry.Lines[1], $terminal).Value)
            }
            foreach ($frame in $entry.Lines) {
                if ($frame -match '^\s*#\d+\s+\S+(?:\s*$)' -and $frame -notmatch '://') { $Report.Add($frame.TrimEnd()) }
            }
            $Report.Add('~~~')
        }
    } else {
        $Report.Add('- Crash registrado no log da rodada. Sem bloco correspondente confirmado em crashes.log.')
        foreach ($fatalLine in ($fatalLines | Select-Object -Unique)) {
            if ($fatalLine -match '^larp: unhandled exception 0x[0-9a-f]+ at [\w.+-]+$') { $Report.Add("- $fatalLine") }
        }
    }
    if ($contexts.Count -ne 1) {
        $Report.Add('- Contexto do titulo ausente ou ambiguo para esta rodada.')
        return
    }
    $fileName = @($contexts.Keys)[0]
    $path = Join-Path $contextDir $fileName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        $Report.Add("- Contexto citado, arquivo ausente: $fileName.")
        return
    }
    $Report.Add("- Contexto do titulo: $fileName")
    $fields = @{}
    foreach ($line in [IO.File]::ReadLines($path)) {
        if ($line -cmatch '^(TileHeap|Streaming Requests|Pool|Current Mission Name|Current Mission Stage|Current SRL Name|Current SRL State|Current Vehicle):\s*(.+)$') {
            $fields[$Matches[1]] = $Matches[2].Trim()
        }
    }
    foreach ($key in 'TileHeap','Streaming Requests','Pool','Current Mission Name','Current Mission Stage','Current SRL Name','Current SRL State','Current Vehicle') {
        $value = if ($fields.ContainsKey($key)) { $fields[$key] } else { 'indisponivel' }
        $Report.Add(('- {0}: {1}' -f $key, $value))
    }
}

function Write-RunMemory($Path, $Windows, [int]$ProcessId, $Report) {
    $Report.Add('## Memória do processo e do Windows durante gameplay')
    $Report.Add('')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        $Report.Add('N/D — CSV de memória ausente nesta rodada. O commit privado não pode ser inferido da RAM residente registrada pelo larp.')
        return 0
    }
    $metrics = @('PrivateWorkingSetMB','PrivateCommitMB','SystemFreeRamMB','SystemCommitFreeMB')
    $samples = @{}
    foreach ($key in $metrics) { $samples[$key] = [Collections.Generic.List[double]]::new() }
    $reportWindows = @($Windows | Where-Object { $_ -and $_.StartUtc -and $_.EndUtc } | Sort-Object StartUtc)
    $range = 0
    $linked = 0
    $complete = 0
    $invalid = 0
    $rows = @(Import-Csv -LiteralPath $Path)
    if (!$rows.Count -or @(@('TimestampUtc','ProcessId') + $metrics | Where-Object { $_ -notin $rows[0].PSObject.Properties.Name }).Count) {
        $Report.Add('N/D — CSV de memória vazio ou sem as colunas esperadas.')
        return 0
    }
    foreach ($row in $rows) {
        $stamp = [DateTimeOffset]::MinValue
        $samplePid = 0
        if (![DateTimeOffset]::TryParse($row.TimestampUtc, $invariant, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$stamp) -or
            ![int]::TryParse($row.ProcessId,[ref]$samplePid) -or $samplePid -le 0 -or ($ProcessId -gt 0 -and $samplePid -ne $ProcessId)) {
            $invalid++
            continue
        }
        # O coletor grava em ordem cronológica. Localizar o intervalo (início, fim] que contém a leitura.
        while ($range -lt $reportWindows.Count -and $stamp -gt $reportWindows[$range].EndUtc) { $range++ }
        if ($range -ge $reportWindows.Count -or $stamp -le $reportWindows[$range].StartUtc) { continue }
        $linked++
        $validFields = 0
        foreach ($key in $metrics) {
            $value = 0.0
            if ([double]::TryParse($row.$key, [Globalization.NumberStyles]::Float, $invariant, [ref]$value) -and
                $value -ge 0 -and ![double]::IsInfinity($value)) {
                $samples[$key].Add($value)
                $validFields++
            }
        }
        if ($validFields -eq $metrics.Count) { $complete++ }
    }
    $Report.Add("CSV $(Split-Path -Leaf $Path) — $($rows.Count) linhas. Amostras de gameplay: $linked. Linhas inválidas ou de outro PID: $invalid.")
    $Report.Add('')
    $Report.Add('| Métrica (MiB) | N | Média | Mínimo | Máximo |')
    $Report.Add('|---|---:|---:|---:|---:|')
    foreach ($key in $metrics) {
        $values = $samples[$key]
        if (!$values.Count) { $Report.Add("| $key | 0 | N/D | N/D | N/D |"); continue }
        $stats = $values | Measure-Object -Average -Minimum -Maximum
        $Report.Add([string]::Format($invariant, '| {0} | {1} | {2:F1} | {3:F1} | {4:F1} |', $key,$values.Count,$stats.Average,$stats.Minimum,$stats.Maximum))
    }
    return $complete
}

function Write-RunThermal($Path, $Report) {
    $Report.Add('## GPU do sistema — toda a coleta térmica')
    $Report.Add('')
    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) { $Report.Add('N/D — CSV térmico ausente nesta rodada.'); return 0 }
    $metrics = [ordered]@{
        'temperature.gpu' = 'Temperatura (°C)'
        'power.draw' = 'Potência (W)'
        'clocks.current.graphics' = 'Clock gráfico (MHz)'
        'clocks.current.memory' = 'Clock de memória (MHz)'
        'utilization.gpu' = 'Uso (%)'
        'memory.used' = 'VRAM total em uso no adaptador (MiB)'
    }
    $rows = @(Import-Csv -LiteralPath $Path)
    $Report.Add("CSV $(Split-Path -Leaf $Path) — $($rows.Count) leituras. A VRAM do adaptador inclui outros processos.")
    if (!$rows.Count) { return 0 }
    $Report.Add('')
    $Report.Add('| Sensor | N | Média | Mínimo | Máximo |')
    $Report.Add('|---|---:|---:|---:|---:|')
    $temperatures = 0
    foreach ($key in $metrics.Keys) {
        $column = $rows[0].PSObject.Properties.Name | Where-Object { ($_.Trim() -split '\s+')[0] -eq $key } | Select-Object -First 1
        $values = [Collections.Generic.List[double]]::new()
        if ($column) {
            foreach ($row in $rows) {
                if ($row.$column -match '^\s*(\d+(?:\.\d+)?)\s*(?:%|MHz|MiB|W|C)?\s*$') {
                    $values.Add([double]::Parse($Matches[1],$invariant))
                }
            }
        }
        if (!$values.Count) { $Report.Add("| $($metrics[$key]) | 0 | N/D | N/D | N/D |"); continue }
        if ($key -eq 'temperature.gpu') { $temperatures = $values.Count }
        $s = $values | Measure-Object -Average -Minimum -Maximum
        $Report.Add([string]::Format($invariant, '| {0} | {1} | {2:F1} | {3:F1} | {4:F1} |', $metrics[$key],$values.Count,$s.Average,$s.Minimum,$s.Maximum))
    }
    return $temperatures
}

function Save-RunReport([string]$Path, [string[]]$Lines) {
    # Gravar no mesmo volume e publicar por rename; leitores nunca veem um relatório pela metade.
    $tempPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllLines($tempPath,$Lines,[Text.UTF8Encoding]::new($true))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($tempPath,$Path,[System.Management.Automation.Language.NullString]::Value)
        } else {
            try { [IO.File]::Move($tempPath,$Path) }
            catch [IO.IOException] {
                if (![IO.File]::Exists($Path)) { throw }
                [IO.File]::Replace($tempPath,$Path,[System.Management.Automation.Language.NullString]::Value)
            }
        }
    } finally {
        if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) }
    }
}

$logsDir = Join-Path $Root 'logs'
if (!$RunId) { $RunId = Get-NewestRunId $logsDir }
if (!$RunId) { throw "Nenhum log larp-play-YYYYMMDD-HHmmss.log em $logsDir." }
$logPath = Join-Path $logsDir "larp-play-$RunId.log"
if (!(Test-Path -LiteralPath $logPath -PathType Leaf)) { throw "Log da rodada ausente: $logPath" }
$ansi = [regex]'\x1b\[[0-9;]*m'
# ReadAllLines reconhece o BOM UTF-16LE dos logs anteriores e o UTF-8 dos novos.
$logLines = [IO.File]::ReadAllLines($logPath)
for ($i = 0; $i -lt $logLines.Count; $i++) { $logLines[$i] = $ansi.Replace($logLines[$i],'') }
$report = [Collections.Generic.List[string]]::new()
$report.Add("# Medição Larp — rodada $RunId")
$report.Add('')
$report.Add("Log: $logPath")
$procIdForRun = 0
$header = $logLines | Where-Object { $_ -match "^launcher run_id=$RunId process_id=\d+" } | Select-Object -First 1
if ($header -and $header -match '\bprocess_id=(\d+)') {
    $procIdForRun = [int]$Matches[1]
    $report.Add($header)
}
$report.Add('')
$combined = [bool]($logLines -match '^launcher profile=(?:WS-01-02-03|WS-04-05)(?:\s|$)')
if ($combined) { Write-CombinedSignals $logLines $report }
Write-TypedBufferAudit $logLines $report
if ($logLines -match '^launcher pso_trace=1\b|\bpso_phase\b') { Write-PipelinePhases $logLines $report }
$period = Write-LarpMetrics -LogLines $logLines -Report $report -Combined:$combined
$pmDir = Join-Path $PSScriptRoot 'presentmon'
$sensorDir = Join-Path $PSScriptRoot 'termica'
$report.Add('')
$timeZoneId = ''
if ($combined) {
    $zones = @($logLines | Where-Object { $_ -match '^launcher presentmon_timezone_id=' } |
        ForEach-Object { $_.Substring('launcher presentmon_timezone_id='.Length).Trim() } | Sort-Object -Unique)
    if ($zones.Count -eq 1) { $timeZoneId = $zones[0] }
}
$pmStatus = Join-Path $pmDir "presentmon-$RunId.err.log"
$pmClock = $null
$gameplayFrames = 0
if ($combined -and $timeZoneId) {
    try {
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($timeZoneId)
        $startLocal = [datetime]::ParseExact($RunId,'yyyyMMdd-HHmmss',$invariant)
        if (!$zone.IsAmbiguousTime($startLocal) -and !$zone.IsInvalidTime($startLocal)) {
            $runStart = [DateTimeOffset][TimeZoneInfo]::ConvertTimeToUtc($startLocal,$zone)
            $runEnd = $period.EndUtc
            $exitLine = $logLines | Where-Object { $_ -match '^launcher exit_code=-?\d+ end_utc=\S+$' } | Select-Object -Last 1
            if ($exitLine) { $runEnd = [DateTimeOffset]::Parse(($exitLine -split 'end_utc=')[1],$invariant) }
            $recorderHeader = if ([IO.File]::Exists($pmStatus)) { Get-Content -LiteralPath $pmStatus -TotalCount 1 }
            $knownOrigin = $recorderHeader -match "^status=starting session=LarpBench-$RunId-$procIdForRun process_id=$procIdForRun admin=\w+ collector=.*[\\/]PresentMon-2\.3\.1-x64\.exe$"
            $pmClock = @{ Start=$runStart; End=$runEnd; LocalOrigin=$knownOrigin }
        }
    } catch { $report.Add("Origem temporal do coletor indisponível: $($_.Exception.Message)") }
}
$pmFrames = Write-PresentMonMetrics -Path (Join-Path $pmDir "presentmon-$RunId.csv") -Report $report -ProcessId $procIdForRun -Combined:$combined -Windows $period.Windows -TimeZoneId $timeZoneId -RunClock $pmClock -GameplayCount ([ref]$gameplayFrames)
$collectionIssues = [Collections.Generic.List[string]]::new()
if (Test-Path -LiteralPath $pmStatus -PathType Leaf) {
    $report.Add("Registro do coletor: $pmStatus")
    try {
        if ($combined) {
            # Um encerramento com código 0 pode seguir um early_exit ocorrido muito antes.
            $allStatus = @(Get-Content -LiteralPath $pmStatus -ErrorAction Stop)
            $failure = $allStatus | Where-Object {
                $_ -match '^(?:status=(?:start_failed|early_exit|failed_flush|invalid_capture)\b|stop_exit_code=(?!0$)-?\d+$|status=exited exit_code=(?!0\b)-?\d+\b)'
            } | Select-Object -First 1
            if ($failure) { $collectionIssues.Add("Falha registrada pelo PresentMon: $failure") }
            if (!($allStatus -match '^status=exited exit_code=0 csv_bytes=[1-9]\d*\s*$')) {
                $collectionIssues.Add('O coletor PresentMon não confirmou a finalização de um CSV com dados.')
            }
            $statusText = @($allStatus | Select-Object -Last 6 | Where-Object { $_.Trim() })
        } else { $statusText = @(Get-Content -LiteralPath $pmStatus -Tail 6 | Where-Object { $_.Trim() }) }
        foreach ($message in $statusText) { $report.Add("    $message") }
    } catch {
        if (!$combined) { throw }
        $collectionIssues.Add("Registro do PresentMon ilegível: $($_.Exception.Message)")
    }
} elseif ($combined) { $collectionIssues.Add('Registro de encerramento do PresentMon ausente.') }
$report.Add('')
$memorySamples = 0
try { $memorySamples = Write-RunMemory (Join-Path $sensorDir "mem-proc-$RunId.csv") $period.Windows $procIdForRun $report } catch { $report.Add("N/D — erro na leitura das amostras de memória: $($_.Exception.Message)") }
$report.Add('')
$thermalSamples = 0
try { $thermalSamples = Write-RunThermal (Join-Path $sensorDir "gpu-termica-$RunId.csv") $report } catch { $report.Add("N/D — erro na leitura das amostras térmicas: $($_.Exception.Message)") }
$report.Add('')
$report.Add('## Capturas')
$report.Add('')
$capDir = Join-Path $Root "capturas\rodada-$RunId"
if (Test-Path -LiteralPath $capDir -PathType Container) {
    $files = @(Get-ChildItem -LiteralPath $capDir -Filter '*.png' -File)
    $report.Add("$($files.Count) PNGs em $capDir")
    foreach ($file in ($files | Sort-Object LastWriteTime | Select-Object -Last 10)) {
        $report.Add("- $($file.Name) ($($file.LastWriteTime.ToString('HH:mm:ss')))")
    }
} else { $report.Add('Sem pasta de capturas nesta rodada.') }
$report.Add('')
Write-RunCrash -Root $Root -LogLines $logLines -RunId $RunId -StartUtc $period.StartUtc -EndUtc $period.EndUtc -Report $report

if ($combined) {
    if (!$pmFrames) { $collectionIssues.Add('PresentMon sem quadros de tempo positivo confirmados para o PID da rodada.') }
    if (!$gameplayFrames) { $collectionIssues.Add('Sem intervalos PresentMon com relógio verificado nas janelas de gameplay.') }
    if (!$memorySamples -or !$procIdForRun) { $collectionIssues.Add('Sem amostra completa de memória do PID em uma janela de gameplay.') }
    if (!$thermalSamples) { $collectionIssues.Add('Sem leitura válida de temperatura da GPU.') }
    $report.Add('')
    $report.Add('## Integridade da coleta conjunta')
    $report.Add('')
    if ($collectionIssues.Count) {
        $report.Add('**Coleta parcial.**')
        foreach ($issue in $collectionIssues) { $report.Add("- $issue") }
    } else {
        $report.Add("Coleta válida. Quadros positivos do PID: $pmFrames. Amostras completas de memória em gameplay: $memorySamples. Leituras de temperatura: $thermalSamples.")
    }
}

$relDir = Join-Path $PSScriptRoot 'relatorios'
[void][IO.Directory]::CreateDirectory($relDir)
$reportPath = Join-Path $relDir "relatorio-larp-$RunId.md"
Save-RunReport $reportPath $report
# Reanalisar uma rodada histórica não deve substituir o atalho da mais recente.
if ($RunId -eq (Get-NewestRunId $logsDir)) {
    Save-RunReport (Join-Path $relDir 'ultimo-relatorio.md') $report
}
Write-Output "Relatório da rodada $RunId salvo em $reportPath"
if ($collectionIssues.Count) {
    Write-Warning "Coleta parcial. Consulte a integridade da medição em $reportPath"
    exit 2
}
