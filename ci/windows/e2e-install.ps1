#Requires -Version 5.1
<#
  NOVACORE — e2e على ويندوز نضيف: بناء المثبّت → تسطيب صامت → سيرفر حقيقي →
  دخول وصفحات → أجنت من NETLOGON → ترقية من مجلد قديم → إلغاء تسطيب صامت.

  كل خطوة بتطبع STEP، وأول فشل بيطبع:
      FAILED at step: <اسم الخطوة> — <السبب>
  وبينسخ اللوجات لمجلد -OutDir (بيترفع كـartifact).

  الاستخدام:
      powershell -ExecutionPolicy Bypass -File ci\windows\e2e-install.ps1
      powershell ... -Installer D:\a\...\NOVACORE-Setup-4.2.0.exe   # مثبّت جاهز
#>
param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [string]$Installer = "",
    [string]$OutDir = "",
    [string]$ProjectZip = "",
    [switch]$SkipBuild,
    # 4.3.5: على جهاز شخصي — لازم إذن صريح لو فيه تسطيب NOVACORE حقيقي.
    [switch]$ForceOnDirtyHost,
    # 4.3.4: افتراضيًا المسار الافتراضي بس (من غير تذكرة ولا بصمة يدوية).
    # التبديل ده للتشخيص فقط — أي نجاح بالمسارات البديلة بيفضل فشل.
    [switch]$AllowFallbacks
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}


$script:Cur = '(بداية)'
$script:Port = 8090
$script:Base = ''
$script:InstallDir = Join-Path $env:ProgramFiles 'NOVACORE'
$script:DataDir = 'C:\ProgramData\NOVACORE'
$script:LegacyDir = 'C:\ProgramData\NetUsage'
$script:TaskName = 'NOVACORE Server'

# ---------------------------------------------------------------- عزل الجهاز الشخصي
# كل حاجة الاختبار بيكتبها تحت C:\novacore-e2e. الشير المحلي بتاعه اسمه
# NOVACORE-E2E-NETLOGON — مش NETLOGON الحقيقي. ومفيش أي لمس لأي تسطيب
# NOVACORE موجود قبل الرن (الحارس تحت بيرفض يكمل لو لقى واحد).
# 4.3.5: الباني هيضيف /DATADIR= و/TASKPREFIX= للمثبّت. أول ما يوصلوا،
# املأ السطرين دول بأسمائهم بالظبط (وكمان $script:InstallDir و$script:DataDir
# و$script:TaskName فوق) عشان الاختبار يبقى معزول تمامًا على الجهاز الشخصي.
$script:InstallerDataDirArg    = ''   # مثال: /DATADIR=C:\novacore-e2e\data
$script:InstallerTaskPrefixArg = ''   # مثال: /TASKPREFIX=NOVACORE-E2E-
$script:E2ERoot = 'C:\novacore-e2e'
$script:ShareName = 'NOVACORE-E2E-NETLOGON'
$script:ShareDir = Join-Path $script:E2ERoot 'NETLOGON'
$script:MarkerFile = Join-Path $script:E2ERoot 'run-state.json'
New-Item -ItemType Directory -Force -Path $script:E2ERoot | Out-Null
if (-not $OutDir) { $OutDir = Join-Path $script:E2ERoot 'logs' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$script:PreExisting = @{}
foreach ($pp in @('C:\ProgramData\NOVACORE', 'C:\ProgramData\NOVACOREAgent',
                  'C:\ProgramData\NetUsage', $script:InstallDir)) {
    $script:PreExisting[$pp] = (Test-Path $pp)
}
$preTasks = @{}
foreach ($tn in @('NOVACORE Server', 'NOVACORE Ollama', 'NOVACOREAgent', 'NOVACORE Agent')) {
    try { $preTasks[$tn] = [bool](Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue) } catch { $preTasks[$tn] = $false }
}
try {
    @{ started = (Get-Date).ToString('s'); host = $env:COMPUTERNAME;
       preexisting = $script:PreExisting; preexisting_tasks = $preTasks;
       install_dir = $script:InstallDir; data_dir = $script:DataDir;
       share = $script:ShareName } | ConvertTo-Json -Depth 4 |
        Set-Content -Path $script:MarkerFile -Encoding UTF8
} catch {}

$dirty = @()
try { if (Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue) { $dirty += ('مهمة «' + $script:TaskName + '»') } } catch {}
foreach ($pp in @('C:\ProgramData\NOVACORE', $script:InstallDir)) {
    if ($script:PreExisting[$pp]) { $dirty += $pp }
}
if ($dirty.Count -gt 0 -and -not $ForceOnDirtyHost) {
    Write-Host ''
    Write-Host 'FAILED at step: (بداية) — الجهاز ده فيه تسطيب NOVACORE حقيقي بالفعل:' -ForegroundColor Red
    $dirty | ForEach-Object { Write-Host ('  - ' + $_) -ForegroundColor Red }
    Write-Host 'الاختبار مش هيمسّ أي حاجة موجودة. شيل التسطيب الحقيقي أو شغّل بـ -ForceOnDirtyHost لو متأكد.' -ForegroundColor Red
    exit 2
}

$probe = Join-Path $RepoRoot 'ci\windows\e2e_probe.py'
if (-not (Test-Path $probe)) { $probe = Join-Path (Get-Location) 'ci\windows\e2e_probe.py' }
if (-not (Test-Path $probe)) { Write-Host "FAILED at step: (بداية) — مش لاقي e2e_probe.py"; exit 1 }

function Say($msg) { Write-Host $msg }
function Step($name) { $script:Cur = $name; Write-Host "`n=== STEP: $name ===" }
function Ok($what) { Write-Host "  [ok] $what" }

# ---------------------------------------------------------------- 4.3.5: نداء برامج خارجية
# قاعدة: الحكم على كود الخروج بس. stderr بيتحفظ كـ«مخرجات» مش كخطأ، عشان
# PyInstaller وpip وschtasks بيكتبوا INFO/تحذيرات على stderr ومش المفروض
# تفشّل الخطوة. كل نداء بيتسجل في native-calls.log (الأمر + الكود + آخر 10 سطور stderr).
$script:NativeLog = $null
function Invoke-Native {
    param(
        [Parameter(Mandatory=$true)][string]$Exe,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 900,
        [string]$Tag = '',
        [switch]$Quiet
    )
    if (-not $script:NativeLog) {
        $script:NativeLog = Join-Path $OutDir 'native-calls.log'
        Set-Content -Path $script:NativeLog -Encoding UTF8 -Value ("# native calls — " + (Get-Date).ToString('s'))
    }
    $id = [guid]::NewGuid().ToString('N').Substring(0,8)
    $so = Join-Path ([System.IO.Path]::GetTempPath()) ("native-$id.out")
    $se = Join-Path ([System.IO.Path]::GetTempPath()) ("native-$id.err")
    $cmdLine = ($Exe + ' ' + ($Arguments -join ' '))
    $started = Get-Date
    $rc = 1
    $outTxt = ''
    $errTxt = ''
    try {
        # 4.3.8: Start-Process -PassThru بيرجّع ExitCode = $null كتير (خصوصًا مع
        # الـredirection)، فبنستخدم System.Diagnostics.Process مباشرة — ده بيضمن
        # إن ExitCode مقروء بعد WaitForExit، والمخرجات بتتقرا async عشان ما يحصلش
        # deadlock لو المخرجات كبيرة.
        $argLine = ($Arguments | ForEach-Object {
            $a = [string]$_
            if ($a -match '\s' -or $a -match '"') { '"' + ($a -replace '"', '\"') + '"' } else { $a }
        }) -join ' '
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Exe
        $psi.Arguments = $argLine
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch {}
            $rc = 124
        } else {
            $rc = $proc.ExitCode
        }
        try { $outTxt = [string]$outTask.Result } catch {}
        try { $errTxt = [string]$errTask.Result } catch {}
        try { $proc.Dispose() } catch {}
    } catch {
        $errTxt = ("تعذّر تشغيل $Exe : " + $_)
        $rc = 1
    }
    if (Test-Path $so) { $outTxt = [string](Get-Content $so -Raw -ErrorAction SilentlyContinue) }
    if (Test-Path $se) { $errTxt = $errTxt + [string](Get-Content $se -Raw -ErrorAction SilentlyContinue) }
    Remove-Item $so,$se -Force -ErrorAction SilentlyContinue
    $secs = [int]((Get-Date) - $started).TotalSeconds
    $head = "[{0}] {1}: {2}" -f (Get-Date -Format 'HH:mm:ss'), $Tag, $cmdLine
    Add-Content -Path $script:NativeLog -Encoding UTF8 -Value $head
    Add-Content -Path $script:NativeLog -Encoding UTF8 -Value ("    exit={0} duration={1}s stdout={2}B stderr={3}B" -f $rc, $secs, $outTxt.Length, $errTxt.Length)
    if ($rc -ne 0) {
        $tail = (($errTxt -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 10) -join "`n"
        Add-Content -Path $script:NativeLog -Encoding UTF8 -Value ("    stderr (last 10):`n" + $tail)
        Write-Host ("  [native] {0} exit={1} ({2}s)" -f $Exe, $rc, $secs)
        if ($tail) { Write-Host ("  [native][stderr] " + ($tail -replace "`r?`n", ' | ')) }
    } elseif (-not $Quiet) {
        Write-Host ("  [native] {0} exit=0 ({1}s)" -f $Exe, $secs)
    }
    return [pscustomobject]@{ ExitCode = $rc; StdOut = $outTxt; StdErr = $errTxt }
}

function Get-FailureHint {
    # استخراج مركّز: أول 5 سطور + كل سطر فيه علامة خطأ (بحد 15) + netstat.
    $out = @()
    $pat = 'Traceback|ERROR|CRITICAL|Exception|خطأ|تحذير|فشل|could not|failed|WinError|refused|schtasks|Register-ScheduledTask|Get-ScheduledTask|LogonType|تسجيل المهمة|enroll|تسجيل|pending|موافقة|boot waiting|boot stage|ready'
    $logs = @()
    foreach ($d in @($script:DataDir, $script:LegacyDir, 'C:\ProgramData\NOVACOREAgent')) {
        Get-ChildItem $d -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { $logs += $_ }
    }
    foreach ($lg in $logs) {
        if ($lg.Name -notmatch 'server|https|install|agent|boot') { continue }
        $all = Get-Content $lg.FullName -ErrorAction SilentlyContinue
        if (-not $all) { continue }
        $out += ("== {0} — أول 5 سطور ==" -f $lg.Name)
        $out += ($all | Select-Object -First 5)
        $hits = @($all | Select-String -Pattern $pat -ErrorAction SilentlyContinue | ForEach-Object { $_.Line })
        if ($hits.Count -gt 0) {
            $out += ("== {0} — سطور الخطأ (آخر {1} من {2}) ==" -f $lg.Name, [Math]::Min(15, $hits.Count), $hits.Count)
            $out += ($hits | Select-Object -Last 15)
        } else {
            $out += ("== {0} — مفيش سطر فيه علامة خطأ ==" -f $lg.Name)
        }
    }
    # 4.3.11: حالة الإقلاع والنسخ — بتتحط في الملخص عشان لوج الجوب بيتقطع
    try {
        $srvs = @(Get-Process -Name 'NOVACOREServer' -ErrorAction SilentlyContinue)
        $out += ("== نسخ NOVACOREServer: {0} ==" -f $srvs.Count)
        foreach ($sp in $srvs) {
            $stt = ''
            try { $stt = $sp.StartTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { $stt = '?' }
            $out += ("  pid={0} start={1}" -f $sp.Id, $stt)
        }
    } catch {}
    $ilk2 = Join-Path $script:DataDir 'server.instance.lock'
    if (Test-Path $ilk2) {
        $raw2 = ((Get-Content $ilk2 -Raw -ErrorAction SilentlyContinue) -replace "`r?`n", ' ')
        $out += ("== server.instance.lock: " + ("$raw2").Trim())
    }
    $blg2 = Join-Path $script:DataDir 'boot.log'
    if (Test-Path $blg2) {
        $out += '== boot.log — آخر 20 سطر =='
        $out += (Get-Content $blg2 -Tail 20 -ErrorAction SilentlyContinue)
    }
    $out += '== netstat =='
    try {
        $out += (netstat -ano 2>&1 | Select-String -Pattern (":" + $script:Port) | ForEach-Object { $_.Line })
    } catch { $out += "  (netstat فشل: $_)" }
    return ($out | Where-Object { $_ -ne $null -and "$_".Trim() -ne '' })
}

function Fail($why) {
    $hint = @()
    try { $hint = @(Get-FailureHint) } catch {}
    Write-Host "FAILED at step: $($script:Cur) — $why"
    if ($hint.Count -gt 0) { $hint | ForEach-Object { Write-Host "  $_" } }
    if ($env:GITHUB_STEP_SUMMARY) {
        try {
            Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("## FAILED at step: " + $script:Cur)
            Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("**السبب:** " + $why)
            if ($hint.Count -gt 0) {
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
                $hint | ForEach-Object { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value "$_" }
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
            }
            # 4.3.1: تقرير الفحص (فيه صف الجهاز) ولوج الأجنت نفسه — لوج الجوب
            # بيتقطع في المتصفح، والملخص هو اللي بيتقري.
            foreach ($rf in @('probe-agent.txt', 'probe-modules.txt', 'probe-upgrade.txt', 'upgrade-run.txt', 'upgrade-run.txt.err', 'probe-second-pre.txt', 'probe-second-post.txt')) {
                $rp = Join-Path $OutDir $rf
                if (Test-Path $rp) {
                    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("### " + $rf)
                    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
                    Get-Content $rp -ErrorAction SilentlyContinue | ForEach-Object { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value "$_" }
                    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
                }
            }
            # 4.3.2: حالة الأجنت الموثّقة + مقارنة مفتاح التسجيل (أول 6 حروف بس)
            $st = 'C:\ProgramData\NOVACOREAgent\agent-status.json'
            if (Test-Path $st) {
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '### agent-status.json'
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
                Get-Content $st -ErrorAction SilentlyContinue | Select-Object -First 40 | ForEach-Object { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value "$_" }
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
            }
            try {
                $shared = Join-Path $script:ShareDir 'Install-NOVACOREAgent.ps1'
                if (Test-Path $shared) {
                    $kl = (Select-String -Path $shared -Pattern "^\`$EnrollKey\s*=\s*'([^']*)'" | Select-Object -First 1)
                    if ($kl) {
                        $kv = $kl.Matches[0].Groups[1].Value
                        $masked = if ($kv.Length -gt 6) { $kv.Substring(0, 6) + '…(' + $kv.Length + ')' } else { $kv }
                        Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("مفتاح التسجيل في سكربت الشير: " + $masked)
                    }
                }
                $srvPy = Join-Path $RepoRoot 'novacore_server.py'
                if (-not (Test-Path $srvPy)) { $srvPy = Join-Path $RepoRoot 'novacore_server.py' }
                if (Test-Path $srvPy) {
                    $nr = Invoke-Native -Exe 'python' -Arguments @($srvPy, '--config', (Join-Path $script:DataDir 'config.json'), '--show-enroll-key') -TimeoutSec 180 -Tag 'show-enroll-key' -Quiet
                    $out = ($nr.StdOut + "`n" + $nr.StdErr)
                    $sk = ($out -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
                    if ($sk) {
                        $sk = $sk.Trim()
                        $m2 = if ($sk.Length -gt 6) { $sk.Substring(0, 6) + '…(' + $sk.Length + ')' } else { $sk }
                        Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("مفتاح التسجيل عند السيرفر: " + $m2)
                    }
                }
            } catch { }
            $agLogs = @(Get-ChildItem 'C:\ProgramData\NOVACOREAgent' -Filter '*.log' -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'trace' })
            foreach ($al in $agLogs) {
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value ("### " + $al.Name + " (آخر 25 سطر)")
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
                Get-Content $al.FullName -ErrorAction SilentlyContinue | Select-Object -Last 25 | ForEach-Object { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value "$_" }
                Add-Content -Path $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value '```'
            }
        } catch {}
    }
    Write-Host "== لوجات في $OutDir =="
    Get-ChildItem $OutDir -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "  $($_.Name) ($([int]($_.Length/1024)) KB)"
    }
    exit 1
}

function Run-Capture($exe, $argList, $outFile, $timeoutSec = 900) {
    # 4.3.5: بيعدّي على Invoke-Native (كود الخروج بس) وبيكتب المخرجات في ملف
    $r = Invoke-Native -Exe $exe -Arguments $argList -TimeoutSec $timeoutSec -Tag 'capture' -Quiet
    Set-Content -Path $outFile -Encoding UTF8 -Value ($r.StdOut + $r.StdErr)
    Set-Content -Path ($outFile + '.err') -Encoding UTF8 -Value $r.StdErr
    return $r.ExitCode
}

function Run($exe, $argList, $timeoutSec = 900) {
    # 4.3.5: بيعدّي على Invoke-Native — كود الخروج هو الحكم، وstderr مش استثناء
    return (Invoke-Native -Exe $exe -Arguments $argList -TimeoutSec $timeoutSec -Tag 'run' -Quiet).ExitCode
}

function Get-Health($base) {
    try {
        $p = @{ Uri = "$base/api/health"; UseBasicParsing = $true; TimeoutSec = 5 }
        if ($PSVersionTable.PSVersion.Major -ge 6) {
            $p['SkipCertificateCheck'] = $true          # شهادة ذاتية التوقيع في المعمل
        } else {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            [Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        }
        $r = Invoke-WebRequest @p
        if ($r.StatusCode -eq 200) { return $r.Content }
    } catch {}
    return $null
}

function Health-IsReady($h) {
    # 4.3.11: /api/health بيرد 200 وهو لسه بيقلع (liveness=true, ready=false).
    # الرد نفسه مش دليل إن السيرفر جاهز — لازم ready=true (أو stage=ready).
    # نسخة قديمة (مفيش ready خالص) بتتعامل كجاهزة زي الأول.
    if (-not $h) { return $false }
    try { $j = $h | ConvertFrom-Json } catch { return $true }
    if ($null -eq $j.ready) { return $true }
    return [bool]$j.ready
}

function Health-Stage($h) {
    try { $j = $h | ConvertFrom-Json } catch { return '?' }
    $s = "$($j.stage)"
    if (-not $s) { return '?' }
    if ($j.boot_ms -ne $null) { return ("{0} (+{1} ms)" -f $s, $j.boot_ms) }
    return $s
}

function Wait-Health($timeoutSec = 180) {
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    $schemes = @("http", "https")   # 4.2.x: ممكن السيرفر يقوم على HTTPS بعد الترحيل
    $lastStage = ''
    $seen = $null
    while ((Get-Date) -lt $deadline) {
        foreach ($sc in $schemes) {
            foreach ($port in @($script:Port, 8090) | Select-Object -Unique) {
                $b = "${sc}://127.0.0.1:$port"
                $h = Get-Health $b
                if ($h) {
                    $script:Base = $b
                    if (Health-IsReady $h) { return $h }
                    $seen = $h
                    $st = Health-Stage $h
                    if ($st -ne $lastStage) {
                        Write-Host ("  /api/health بيرد بس لسه مش جاهز — stage=$st")
                        $lastStage = $st
                    }
                }
            }
        }
        Start-Sleep -Seconds 3
    }
    if ($seen) { Write-Host ("  آخر /api/health (مش جاهز): " + $seen) }
    return $null
}

function Try-ExeDirect {
    # 4.2.x: تشغيل الـexe مباشرة (مش عن طريق المهمة) والتقاط stdout+stderr —
    # ده بيقول السبب فورًا: موديول ناقص، خطأ استيراد، بورت مشغول، شهادة ناقصة.
    $exe = Join-Path $script:InstallDir 'NOVACOREServer.exe'
    if (-not (Test-Path $exe)) { Write-Host "  (مفيش $exe)"; return }
    foreach ($args2 in @(@('--version'), @('--selfcheck'))) {
        Write-Host ("  ----- {0} {1} -----" -f (Split-Path $exe -Leaf), ($args2 -join ' '))
        try {
            $p = Start-Process -FilePath $exe -ArgumentList $args2 -NoNewWindow -PassThru `
                 -RedirectStandardOutput (Join-Path $OutDir 'exe-out.txt') `
                 -RedirectStandardError  (Join-Path $OutDir 'exe-err.txt')
            if (-not $p.WaitForExit(60000)) { try { $p.Kill() } catch {}; Write-Host '  (لسه شغال بعد 60 ث — اتقفل)' }
            else { Write-Host ("  exit={0}" -f $p.ExitCode) }
            foreach ($f in @('exe-out.txt','exe-err.txt')) {
                $fp = Join-Path $OutDir $f
                if ((Test-Path $fp) -and (Get-Item $fp).Length -gt 0) {
                    Write-Host "  --- $f ---"
                    Get-Content $fp -Tail 30 | ForEach-Object { Write-Host "    $_" }
                }
            }
        } catch { Write-Host "  (فشل التشغيل: $_)" }
    }
}

function Dump-ServerState {
    Write-Host '== حالة المهمة =='
    $q = Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Query','/TN',$script:TaskName,'/V','/FO','LIST') -TimeoutSec 60 -Tag 'dump-task' -Quiet
    (($q.StdOut + "`n" + $q.StdErr) -split "`r?`n" | Select-Object -First 25) | ForEach-Object { Write-Host "  $_" }
    Write-Host '== بورتات مستمعة =='
    try {
        Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalPort -in @(8090, 443, $script:Port) } |
            ForEach-Object { Write-Host ("  {0}:{1} pid={2}" -f $_.LocalAddress, $_.LocalPort, $_.OwningProcess) }
    } catch { Write-Host "  (تعذر قراءة البورتات: $_)" }
    Write-Host '== عمليات =='
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match 'NOVACORE|python' } |
        ForEach-Object { Write-Host ("  {0} pid={1}" -f $_.ProcessName, $_.Id) }
    # 4.3.11: كام نسخة سيرفر شغالة وبدأت إمتى (قفل النسخة الواحدة)
    try {
        $srvs = @(Get-Process -Name 'NOVACOREServer' -ErrorAction SilentlyContinue)
        Write-Host ("== نسخ NOVACOREServer: {0} ==" -f $srvs.Count)
        $srvs | ForEach-Object {
            $st = ''
            try { $st = $_.StartTime.ToString('yyyy-MM-dd HH:mm:ss') } catch { $st = '?' }
            Write-Host ("  pid={0} start={1}" -f $_.Id, $st)
        }
    } catch { Write-Host "  (تعذر قراءة العمليات: $_)" }
    $ilk = Join-Path $script:DataDir 'server.instance.lock'
    if (Test-Path $ilk) {
        $raw = (Get-Content $ilk -Raw -ErrorAction SilentlyContinue)
        Write-Host ("== server.instance.lock: " + (("$raw") -replace "`r?`n", ' ').Trim())
    } else { Write-Host '== server.instance.lock: مفيش ملف ==' }
    $blg = Join-Path $script:DataDir 'boot.log'
    if (Test-Path $blg) {
        Write-Host '== boot.log — آخر 20 سطر =='
        Get-Content $blg -Tail 20 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" }
    } else { Write-Host '== boot.log: مفيش ملف ==' }
    foreach ($dir in @($script:DataDir, $script:LegacyDir)) {
        Write-Host "== ملفات $dir =="
        Get-ChildItem $dir -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host ("  {0} ({1} KB)" -f $_.Name, [int]($_.Length/1KB))
        }
        Get-ChildItem $dir -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object {
            Copy-Item $_.FullName (Join-Path $OutDir ("{0}-{1}" -f (Split-Path $dir -Leaf), $_.Name)) -Force -ErrorAction SilentlyContinue
            Write-Host ("----- {0} (آخر 40 سطر) -----" -f $_.FullName)
            Get-Content $_.FullName -Tail 40 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    $_" }
        }
    }
    $cfgFile = Join-Path $script:DataDir 'config.json'
    if (Test-Path $cfgFile) {
        Write-Host '== config.json النهائي (بعد الترحيل) =='
        Get-Content $cfgFile -Raw | ForEach-Object { Write-Host "  $_" }
        Copy-Item $cfgFile (Join-Path $OutDir 'config-final.json') -Force -ErrorAction SilentlyContinue
    }
    Write-Host '== تشغيل الـexe مباشرة =='
    Try-ExeDirect
    Write-Host '== Windows Event Log (Application, آخر 30) =='
    try {
        Get-WinEvent -LogName Application -MaxEvents 30 -ErrorAction Stop |
            Where-Object { $_.Message -match 'NOVACORE|novacore' } |
            Select-Object -First 8 |
            ForEach-Object { Write-Host ("  [{0}] {1}: {2}" -f $_.TimeCreated, $_.ProviderName, ($_.Message -replace "`r?`n", ' ').Substring(0, [Math]::Min(220, $_.Message.Length))) }
    } catch { Write-Host "  (تعذر قراءة الـEvent Log: $_)" }
    foreach ($f in @((Join-Path $OutDir 'setup.log'))) {
        if (Test-Path $f) {
            Write-Host '----- setup.log (آخر 40 سطر) -----'
            Get-Content $f -Tail 40 | ForEach-Object { Write-Host "    $_" }
        }
    }
}

# ---------------------------------------------------------------- 1) المثبّت
Step 'بناء/تحديد المثبّت'
if (-not $Installer) {
    if ($SkipBuild) { Fail 'مفيش -Installer و-SkipBuild متحدد' }
    if (-not (Get-Command ISCC.exe -ErrorAction SilentlyContinue)) {
        Say '  تثبيت Inno Setup…'
        $rc = Run 'choco' @('install', 'innosetup', '-y', '--no-progress') 600
        if ($rc -ne 0) { Fail "choco install innosetup فشل (rc=$rc)" }
    }
    $buildPs1 = Join-Path $RepoRoot 'build-all.ps1'
    if (-not (Test-Path $buildPs1)) { Fail "مفيش build-all.ps1 في $RepoRoot" }
    Say '  تشغيل build-all.ps1…'
    $log = Join-Path $OutDir 'build.log'
    $b = Invoke-Native -Exe 'powershell.exe' -Arguments @('-NoProfile','-ExecutionPolicy','Bypass','-File',$buildPs1) -TimeoutSec 3600 -Tag 'build-all' -Quiet
    Set-Content -Path $log -Encoding UTF8 -Value (($b.StdOut + "`n--- stderr ---`n" + $b.StdErr))
    ($b.StdOut -split "`r?`n" | Select-Object -Last 40) | ForEach-Object { Write-Host "  $_" }
    if ($b.ExitCode -ne 0) { Say ("  [warn] build-all.ps1 رجع exit=" + $b.ExitCode + " — بنفحص المخرجات على أي حال") }
    $cand = Get-ChildItem (Join-Path $RepoRoot 'installer\Output') -Filter 'NOVACORE-Setup-*.exe' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $cand) { Fail "البناء ما طلّعش مثبّت في installer\Output (شوف build.log)" }
    $Installer = $cand.FullName
}
if (-not (Test-Path $Installer)) { Fail "المثبّت مش موجود: $Installer" }
Ok "المثبّت: $Installer ($([int]((Get-Item $Installer).Length/1MB)) MB)"

# ---------------------------------------------------------------- 1.5) مجلد قديم
# لازم يتجهّز **قبل** التسطيب: ده اللي بيحاكي جهاز عليه نسخة قديمة (NetPulse)
# وبيتأكد إن الترقية بتاعة المثبّت بتنقل بياناته.
Step 'تجهيز مجلد بيانات قديم قبل التسطيب'
if (Test-Path $script:LegacyDir) { Remove-Item $script:LegacyDir -Recurse -Force -ErrorAction SilentlyContinue }
$legacyPrep = Join-Path $OutDir 'legacy.txt'
$py = Run 'python' @($probe, '--make-legacy', $script:LegacyDir, '--report', $legacyPrep) 300
Get-Content $legacyPrep -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -ne 0) { Fail "تجهيز المجلد القديم فشل (rc=$py)" }
Ok "مجلد قديم جاهز في $($script:LegacyDir)"

# ---------------------------------------------------------------- 2) تسطيب صامت
Step 'تسطيب صامت'
$setupLog = Join-Path $OutDir 'setup.log'
$instArgs = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=$setupLog")
if ($script:InstallerDataDirArg)    { $instArgs += $script:InstallerDataDirArg }
if ($script:InstallerTaskPrefixArg) { $instArgs += $script:InstallerTaskPrefixArg }
$rc = Run $Installer $instArgs
if ($rc -ne 0) { Fail "المثبّت رجع rc=$rc (شوف setup.log)" }
Ok 'المثبّت خلص برجوع 0'

# ---------------------------------------------------------------- 3) الملفات + المهمة + مجلد البيانات
Step 'التحقق من التسطيب (ملفات + مهمة + ProgramData)'
if (-not (Test-Path $script:InstallDir)) { Fail "مجلد التسطيب مش موجود: $($script:InstallDir)" }
$exes = @(Get-ChildItem $script:InstallDir -Filter '*.exe' -ErrorAction SilentlyContinue)
if ($exes.Count -eq 0) { Fail "مفيش أي exe في $($script:InstallDir)" }
Ok ("exe: " + (($exes | ForEach-Object { $_.Name }) -join ', '))
if (-not (Test-Path $script:DataDir)) { Fail "مجلد البيانات مش موجود: $($script:DataDir)" }
Ok "مجلد البيانات: $($script:DataDir)"
$tq = Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Query','/TN',$script:TaskName,'/FO','LIST') -TimeoutSec 60 -Tag 'task-query' -Quiet
$task = ($tq.StdOut + "`n" + $tq.StdErr)
if ($tq.ExitCode -ne 0) { Fail "المهمة «$($script:TaskName)» مش مسجلة: $task" }
Ok "المهمة مسجلة: $($script:TaskName)"
# البورت من إعدادات المثبّت (لو موجود)
$cfgPath = Join-Path $script:DataDir 'config.json'
if (Test-Path $cfgPath) {
    try {
        $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
        if ($cfg.port) { $script:Port = [int]$cfg.port }
        Ok "config.json: port=$($script:Port)"
    } catch { Say "  [warn] config.json مش مقروء: $_" }
}

# ---------------------------------------------------------------- 4) تشغيل السيرفر
Step 'تشغيل السيرفر وانتظار /api/health'
$tr = Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Run','/TN',$script:TaskName) -TimeoutSec 60 -Tag 'task-run' -Quiet
if ($tr.ExitCode -ne 0) { Fail "schtasks /Run فشل للمهمة $($script:TaskName)" }
$health = Wait-Health 240
if (-not $health) {
    Dump-ServerState
    Fail 'السيرفر ما ردش على /api/health'
}
Ok "/api/health: $($health.Substring(0, [Math]::Min(160, $health.Length)))"

# ---------------------------------------------------------------- 5) أول تشغيل + دخول + صفحات + تسمية
Step 'أول تشغيل + دخول أدمن + الصفحات + فحص التسمية'
$probeOut = Join-Path $OutDir 'probe.txt'
$py = Run 'python' @($probe, '--attach', $script:Base, '--report', $probeOut, '--mode', 'installed') 900
Get-Content $probeOut -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -ne 0) { Fail "فحص الصفحات/الدخول فشل (rc=$py) — شوف probe.txt" }
Ok 'الدخول + الصفحات الأساسية + فحص التسمية عدّوا'

# ---------------------------------------------------------------- 6) الأجنت من NETLOGON
Step 'تسطيب الأجنت من شير NETLOGON (نفس مسار الـGPO)'
$agent = Join-Path $RepoRoot 'Install-NetUsageAgent.ps1'
if (-not (Test-Path $agent)) { Fail "مفيش Install-NetUsageAgent.ps1 في $RepoRoot" }
$share = $script:ShareName
$shareDir = $script:ShareDir
New-Item -ItemType Directory -Force -Path $shareDir | Out-Null
# 4.2.x: Install-NetUsageAgent.ps1 بقى غلاف بيرفض الشغل لو السكربت الجديد
# مش جنبه (exit 2) — فلازم الاتنين على الشير زي ما الـGPO بيعمل.
# 4.2.6: النشر من السيرفر بقى BOM+CRLF زي النشر على NETLOGON — بنستخدمه
# (ده الطريق الحقيقي عند أي عميل)، ولو فشل بنرجع لنسخة الريبو.
$pub = Join-Path $shareDir 'Install-NOVACOREAgent.ps1'
$py = Run 'python' @($probe, '--attach', $script:Base, '--out', $pub, '--report', (Join-Path $OutDir 'publish-agent.txt'),
    '--mode', 'publish-agent') 300
Get-Content (Join-Path $OutDir 'publish-agent.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -eq 0 -and (Test-Path $pub)) { Ok 'سكربت الأجنت المنشور من السيرفر (بمفتاح التسجيل) اتحط على الشير' }
else { Say '  [warn] النشر من السيرفر فشل — هستخدم نسخة الريبو (تسجيل بدون مفتاح)' }
$shareFiles = @('Install-NetUsageAgent.ps1', 'Install-NOVACOREAgent.ps1')
foreach ($f in $shareFiles) {
    $src = Join-Path $RepoRoot $f
    if (Test-Path $src) {
        $dst = Join-Path $shareDir $f
        if (($f -eq 'Install-NOVACOREAgent.ps1') -and (Test-Path $dst)) {
            Ok "سايب النسخة المنشورة من السيرفر: $f"
        } else {
            Copy-Item $src $dst -Force
            Ok "اتنسخ للشير: $f"
        }
    } elseif ($f -eq 'Install-NOVACOREAgent.ps1') {
        Fail 'مفيش Install-NOVACOREAgent.ps1 جنب الغلاف — التسطيب من NETLOGON هيفشل (الغلاف بيرجع 2)'
    }
}
if (-not (Get-SmbShare -Name $share -ErrorAction SilentlyContinue)) {
    New-SmbShare -Name $share -Path $shareDir -ReadAccess 'Everyone' | Out-Null
}
$unc = "\\$env:COMPUTERNAME\$share\Install-NetUsageAgent.ps1"
$agentLog = Join-Path $OutDir 'agent-install.log'
# 4.3.0: السيرفر بيقوم على HTTPS بشهادة ذاتية (CN مش 127.0.0.1)، فالتحقق
# الافتراضي عند الأجنت بيرفضها ("Could not establish trust relationship")،
# والجهاز بيفضل من غير تسجيل. مسار المنتج الموثّق للشهادة الذاتية هو -CertPin
# (نفس اللي الـGPO/الـMSI بيوزّعوه)، فبنحسبها من شهادة السيرفر نفسها.
$certFile = Join-Path $script:DataDir 'netpulse-cert.pem'
$certPin = ''
$pinArgs = @()
if (Test-Path $certFile) {
    try {
        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 ($certFile)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $certPin = [Convert]::ToBase64String($sha.ComputeHash($cert.RawData))
        $pinArgs = @('-CertPin', $certPin)
        try {
            $store = New-Object System.Security.Cryptography.X509Certificates.X509Store ('Root', 'LocalMachine')
            $store.Open('ReadWrite'); $store.Add($cert); $store.Close()
        } catch { Say ('  [warn] تعذّر إضافة الشهادة لـTrusted Root: ' + $_) }
        Ok ('بصمة شهادة السيرفر اتحسبت للاجنت: ' + $certPin.Substring(0, 12) + '…')
    } catch { Say ('  [warn] تعذّر قراءة شهادة السيرفر: ' + $_) }
} else { Say '  [warn] مفيش شهادة سيرفر على الجهاز — هنجرّب من غير بصمة' }
function Invoke-AgentInstall([string[]]$extra) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $unc, '-Server', $script:Base) + $extra + @('-AllowInsecureHttp')
    $rc = Run 'powershell.exe' $a 900
    Copy-Item 'C:\ProgramData\NOVACOREAgent\install.log' (Join-Path $OutDir 'install.log') -ErrorAction SilentlyContinue
    Copy-Item 'C:\ProgramData\NOVACOREAgent\install-trace.log' (Join-Path $OutDir 'install-trace.log') -ErrorAction SilentlyContinue
    return $rc
}
function Approve-AndCheck() {
    $py = Run 'python' @($probe, '--attach', $script:Base, '--report', (Join-Path $OutDir 'probe-approve.txt'), '--mode', 'approve') 300
    Get-Content (Join-Path $OutDir 'probe-approve.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
    if ($py -ne 0) { Say '  [warn] الموافقة التلقائية فشلت — هنجرّب الفحص على أي حال' }
    foreach ($tn in @('NOVACORE Agent','NetUsage Agent','NOVACOREAgent')) {
        $aq = Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Query','/TN',$tn) -TimeoutSec 60 -Tag 'agent-task-query' -Quiet
        if ($aq.ExitCode -eq 0) {
            [void](Invoke-Native -Exe 'schtasks.exe' -Arguments @('/End','/TN',$tn) -TimeoutSec 60 -Tag 'agent-task-end' -Quiet)
            Start-Sleep -Seconds 2
            [void](Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Run','/TN',$tn) -TimeoutSec 60 -Tag 'agent-task-run' -Quiet)
            Ok "أعدت تشغيل مهمة الأجنت: $tn"; break
        }
    }
    Start-Sleep -Seconds 20
    $py = Run 'python' @($probe, '--attach', $script:Base, '--report', (Join-Path $OutDir 'probe-agent.txt'), '--mode', 'agent-check') 900
    Get-Content (Join-Path $OutDir 'probe-agent.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
    return $py
}

# 4.3.1: السكربت المنشور من السيرفر المفروض يحقن البصمة بنفسه. بنجرّب الأول
# من غير أي بصمة يدوية (ده اللي هيحصل عند الأدمن)، ولو ما سجّلش بنعيد
# ببصمة صريحة عشان نعرف إذا كانت المشكلة في الحقن ولا في حاجة تانية.
$rc = Invoke-AgentInstall @()
if ($rc -ne 0) { Fail "تسطيب الأجنت من UNC رجع rc=$rc" }
Ok "الأجنت اتسطّب من $unc (من غير بصمة يدوية — البصمة المفروض محقونة من السيرفر)"
$py = Approve-AndCheck
if ($py -ne 0) {
    if (-not $AllowFallbacks) {
        Fail "التسجيل ما نجحش بالمسار الافتراضي (rc=$py): السكربت المنشور من السيرفر لازم يسجّل لوحده — من غير تذكرة ومن غير بصمة يدوية. (التذاكر/البصمة اليدوية بتتجرّب بس مع -AllowFallbacks، وأي نجاح بيها بيفضل فشل.)"
    }
    Say '  [warn] التسجيل من غير بصمة يدوية فشل — بنعيد التسطيب ببصمة صريحة (تشخيص)'
    if ($pinArgs.Count -gt 0) {
        $rc2 = Invoke-AgentInstall $pinArgs
        if ($rc2 -ne 0) { Fail "إعادة التسطيب بالبصمة رجعت rc=$rc2" }
        $py2 = Approve-AndCheck
        if ($py2 -ne 0) {
            # 4.3.3: شاشة الإعداد الأول بتفعّل require_enroll_ticket، وساعتها
            # السيرفر بيرفض المفتاح الثابت اللي في السكربت المنشور (403 bad
            # enrollment key). مسار المنتج الموثّق للـGPO في الحالة دي هو تذكرة
            # تسجيل مؤقتة — بنعملها ونحطها في سكربت الشير ونجرّب تاني.
            Say '  [warn] لسه 403 — بنعمل تذكرة تسجيل مؤقتة (المسار الموثّق لما require_enroll_ticket مفتوح)'
            $srvPy = Join-Path $RepoRoot 'novacore_server.py'
            $cfgFile = Join-Path $script:DataDir 'config.json'
            $tk = ''
            try {
                $nt = Invoke-Native -Exe 'python' -Arguments @($srvPy, '--config', $cfgFile, '--new-enroll-ticket', '240', '--ticket-uses', '50') -TimeoutSec 180 -Tag 'new-enroll-ticket' -Quiet
                $tko = ($nt.StdOut + "`n" + $nt.StdErr)
                $tm = [regex]::Matches($tko, 'NPT-[A-Za-z0-9_-]+')
                if ($tm.Count -gt 0) { $tk = $tm[$tm.Count - 1].Value }
                else { Say ('  [warn] مفيش كود تذكرة في الرد: ' + ($tko.Trim() -replace "`r?`n", ' | ')) }
            } catch { Say ('  [warn] تعذّر عمل التذكرة: ' + $_) }
            if ($tk) {
                $shared = Join-Path $shareDir 'Install-NOVACOREAgent.ps1'
                $txt = Get-Content $shared -Raw -Encoding UTF8
                $repl = '$$EnrollKey = ' + "'" + $tk + "'"
                $txt = [regex]::Replace($txt, "(?m)^\`$EnrollKey\s*=\s*'[^']*'", $repl, 1)
                [System.IO.File]::WriteAllText($shared, $txt, (New-Object System.Text.UTF8Encoding($true)))
                Ok ('اتحطت تذكرة تسجيل في سكربت الشير (' + $tk.Substring(0, 6) + '…)')
                $rc3 = Invoke-AgentInstall $pinArgs
                if ($rc3 -ne 0) { Fail "إعادة التسطيب بالتذكرة رجعت rc=$rc3" }
                $py3 = Approve-AndCheck
                if ($py3 -ne 0) { Fail "الجهاز ما ظهرش في صفحة الأجهزة حتى بتذكرة تسجيل (rc=$py3)" }
                Fail "الجهاز سجّل بتذكرة التسجيل بس — يعني require_enroll_ticket من الإعداد الأول بيرفض المفتاح الثابت اللي في السكربت المنشور (عيب منتج)، والأجنت ما عملش fallback keyless"
            }
            Fail "الجهاز ما ظهرش في صفحة الأجهزة أو ما رفعش صحة النظام حتى بالبصمة الصريحة (rc=$py2)"
        }
        Fail "الجهاز سجّل بالبصمة الصريحة بس — يعني حقن البصمة في السكربت المنشور من /agent/script مش شغال (rc من غير بصمة=$py)"
    }
    Fail "الجهاز ما ظهرش في صفحة الأجهزة أو ما رفعش صحة النظام (rc=$py) — ومفيش شهادة سيرفر نحسب منها بصمة"
}
Ok 'الجهاز ظهر وبيرفع بيانات صحة النظام (من غير بصمة يدوية — الحقن شغال)'

# ---------------------------------------------------------------- 6.4) ثبات مفتاح التسجيل
# العيب اللي كان بيخلي كل الأجهزة تاخد 403: مفتاح التسجيل بيتغير مع كل تشغيل.
# الاختبار ده بيثبته: جهاز تاني بنفس سكربت الشير قبل الـrestart، وبعديه.
Step 'ثبات مفتاح التسجيل: جهاز تاني قبل وبعد إعادة تشغيل السيرفر'
$sharedScript = Join-Path $shareDir 'Install-NOVACOREAgent.ps1'
$py = Run 'python' @($probe, '--attach', $script:Base, '--enroll-script', $sharedScript,
    '--host', 'SEC-PRE-01', '--report', (Join-Path $OutDir 'probe-second-pre.txt'),
    '--mode', 'enroll-second') 300
Get-Content (Join-Path $OutDir 'probe-second-pre.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -ne 0) { Fail "جهاز تاني ما سجّلش قبل إعادة التشغيل (rc=$py) — مفتاح التسجيل مش شغال" }
Ok 'جهاز تاني قبل الـrestart اتقبل'

[void](Invoke-Native -Exe 'schtasks.exe' -Arguments @('/End','/TN',$script:TaskName) -TimeoutSec 60 -Tag 'restart-end' -Quiet)
Start-Sleep -Seconds 6
[void](Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Run','/TN',$script:TaskName) -TimeoutSec 60 -Tag 'restart-run' -Quiet)
$health = Wait-Health 240
if (-not $health) { Dump-ServerState; Fail 'السيرفر ما رجعش بعد إعادة التشغيل' }
Ok 'السيرفر رجع بعد إعادة التشغيل'

$py = Run 'python' @($probe, '--attach', $script:Base, '--enroll-script', $sharedScript,
    '--host', 'SEC-POST-01', '--report', (Join-Path $OutDir 'probe-second-post.txt'),
    '--mode', 'enroll-second') 300
Get-Content (Join-Path $OutDir 'probe-second-post.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -ne 0) { Fail "جهاز تاني ما سجّلش بعد إعادة التشغيل (rc=$py) — مفتاح التسجيل بيتغير مع كل تشغيل" }
Ok 'جهاز تاني بعد الـrestart اتقبل — مفتاح التسجيل ثابت'

# ---------------------------------------------------------------- 6.5) الموديولات
# كل موديول جديد في المنتج ليه صف في MODULES جوه e2e_probe.py، والخطوة دي
# بتفتح صفحته وتضرب الـAPI بتاعه وتتأكد إن البيانات جاية من تقرير أجنت حقيقي.
Step 'الموديولات الجديدة (صفحة + API + بيانات أجنت حقيقية)'
$py = Run 'python' @($probe, '--attach', $script:Base, '--host', $env:COMPUTERNAME,
    '--report', (Join-Path $OutDir 'probe-modules.txt'), '--mode', 'modules') 600
Get-Content (Join-Path $OutDir 'probe-modules.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -ne 0) { Fail "موديول مش شغال صح (rc=$py) — شوف probe-modules.txt" }
Ok 'كل الموديولات عدّت (صفحة + API + بيانات حقيقية)'

# ---------------------------------------------------------------- 7) الترقية من مجلد قديم
Step 'التحقق من الترقية (بيانات ProgramData\NetUsage)'
$upRun = Join-Path $OutDir 'upgrade-run.txt'
$py = Run-Capture 'python' @($probe, '--attach', $script:Base, '--report', (Join-Path $OutDir 'probe-upgrade.txt'),
    '--mode', 'upgrade-check') $upRun 600
Get-Content $upRun -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
Get-Content ($upRun + '.err') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
Get-Content (Join-Path $OutDir 'probe-upgrade.txt') -ErrorAction SilentlyContinue | ForEach-Object { Say "  $_" }
if ($py -ne 0) { Fail "الترقية ما اتحققتش (rc=$py) — شوف probe-upgrade.txt" }
Ok 'بيانات المجلد القديم وصلت للسيرفر الجديد'

# ---------------------------------------------------------------- 8) إلغاء تسطيب صامت
Step 'إلغاء تسطيب صامت'
$unins = Get-ChildItem $script:InstallDir -Filter 'unins*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $unins) { Fail "مفيش unins*.exe في $($script:InstallDir)" }
$rc = Run $unins.FullName @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART') 900
if ($rc -ne 0) { Fail "إلغاء التسطيب رجع rc=$rc" }
Start-Sleep -Seconds 5
$pq = Invoke-Native -Exe 'schtasks.exe' -Arguments @('/Query','/TN',$script:TaskName) -TimeoutSec 60 -Tag 'post-uninstall-task-query' -Quiet
if ($pq.ExitCode -eq 0) { Fail "المهمة «$($script:TaskName)» لسه موجودة بعد إلغاء التسطيب" }
Ok 'المهمة اتشالت'
$left = @(Get-ChildItem $script:InstallDir -ErrorAction SilentlyContinue)
if ($left.Count -gt 0) { Fail "لسه فيه $($left.Count) عنصر في $($script:InstallDir) بعد إلغاء التسطيب" }
Ok 'مجلد التسطيب اتشال'
# مجلد البيانات: سلوك مصمَّم — بنسجّل حالته بدل ما نفترض
if (Test-Path $script:DataDir) { Ok "مجلد البيانات لسه موجود (سلوك مصمَّم): $($script:DataDir)" }
else { Ok 'مجلد البيانات اتشال' }

Write-Host "`n=== E2E OK — كل الخطوات عدّت ==="
exit 0
