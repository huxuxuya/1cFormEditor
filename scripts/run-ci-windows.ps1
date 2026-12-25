<#
.SYNOPSIS
  Orchestrates the 1C FormEditor CI pipeline on Windows self-hosted runner:
  - Cached tool path resolution & selective run filtering
  - Native BSL Language Server + sonar-scanner-cli in background (parallel!)
  - Sparse ci-previews fetch in background (reused for push)
  - XML & IB (1Cv8.1CD) cache + single DESIGNER invocation on miss
  - 1C regression tests + single-session adaptive screenshot capture + visual diff
#>
param(
  [string]$EventName = $env:EVENT_NAME,
  [string]$BaseSha = $env:BASE_REF,
  [string]$HeadSha = $env:GITHUB_SHA,
  [string]$PrNum = $env:PR_NUM,
  [string]$PrHeadRepo = $env:PR_HEAD_REPO,
  [string]$HeadRef = $env:HEAD_REF,
  [string]$BaseBranch = $env:BASE_BRANCH,
  [string]$BranchName = $env:BRANCH_NAME
)

$ErrorActionPreference = 'Stop'
$pipeSw = [Diagnostics.Stopwatch]::StartNew()
$workDir = $PWD.Path
$repo = $env:GITHUB_REPOSITORY
$runDir = $env:RUN_DIR
$cacheDir = "C:\ci-cache\1cFormEditor"

# 1. Start SonarQube (BSL LS + sonar-scanner) natively in background
$sonarJob = $null
$sonarLog = Join-Path $runDir "reports\sonar.log"
if ($env:RUN_SONAR -eq 'true') {
  $sonarJob = Start-Job -ScriptBlock {
    param($workDir, $java25, $sonarHost, $sonarToken, $eventName, $prNum, $headRef, $baseBranch, $branchName, $sonarLog)
    $ErrorActionPreference = 'Continue'
    $lines = New-Object System.Collections.Generic.List[string]
    function Log([string]$msg) {
      $ts = (Get-Date).ToString("HH:mm:ss.fff")
      $lines.Add("[$ts] $msg")
    }
    $swAll = [Diagnostics.Stopwatch]::StartNew()
    Set-Location $workDir

    $url = "$($sonarHost.TrimEnd('/'))/api/system/status"
    $up = $false
    try {
      $resp = Invoke-RestMethod -Uri $url -TimeoutSec 4
      if ($resp.status -eq 'UP') { Log "SonarQube UP ($($resp.version))"; $up = $true }
    } catch {}
    if (-not $up) {
      Log "SonarQube not UP at $url - starting Docker containers..."
      docker start benchmark-1c-sonar-sonarqube-db-1 benchmark-1c-sonar-sonarqube-1 | Out-Null
      $swWait = [Diagnostics.Stopwatch]::StartNew()
      while ($swWait.Elapsed.TotalSeconds -lt 180) {
        try {
          $resp = Invoke-RestMethod -Uri $url -TimeoutSec 4
          if ($resp.status -eq 'UP') { Log ("SonarQube UP in {0:N1}s" -f $swWait.Elapsed.TotalSeconds); $up = $true; break }
        } catch {}
        Start-Sleep -Seconds 3
      }
      if (-not $up) {
        Log "ERROR: SonarQube did not reach UP within 180s"
        $lines | Set-Content -Path $sonarLog -Encoding UTF8
        return [PSCustomObject]@{ Ok = $false; Elapsed = $swAll.Elapsed.TotalSeconds; BslElapsed = 0; ScanElapsed = 0; Error = "SonarQube down" }
      }
    }

    $deps = "C:\ci-cache\deps"
    New-Item -ItemType Directory -Force -Path "build\sonar", $deps | Out-Null
    $bslVer = "1.0.7"
    $jarPath = Join-Path $deps "bsl-language-server-$bslVer-exec.jar"
    if (-not (Test-Path $jarPath)) {
      $dlUrl = "https://github.com/1c-syntax/bsl-language-server/releases/download/v$bslVer/bsl-language-server-$bslVer-exec.jar"
      Log "Downloading $dlUrl ..."
      Invoke-WebRequest -Uri $dlUrl -OutFile "$jarPath.tmp"
      Move-Item "$jarPath.tmp" $jarPath
    }

    $swBsl = [Diagnostics.Stopwatch]::StartNew()
    $jsaPath = Join-Path $deps "bsl-ls-$bslVer-full.jsa"
    $bslJvmArgs = @("-XX:TieredStopAtLevel=1", "-Dfile.encoding=UTF-8", "-Dsun.jnu.encoding=UTF-8", "--enable-native-access=ALL-UNNAMED")
    if (Test-Path $jsaPath) {
      $bslJvmArgs = @("-XX:SharedArchiveFile=$jsaPath") + $bslJvmArgs
      Log "Starting native BSL LS with AppCDS ($jsaPath)..."
    } else {
      Log "Starting native BSL LS ($java25)..."
    }
    $bslOut = & $java25 @bslJvmArgs `
      -jar $jarPath -a -s "FormEditor/src" -o "build/sonar" -r json -c ".bsl-language-server.json" 2>&1
    $bslRc = $LASTEXITCODE
    $bslSec = $swBsl.Elapsed.TotalSeconds
    Log ("BSL LS exit=$bslRc in {0:N2}s" -f $bslSec)
    foreach ($l in ($bslOut | Select-Object -Last 8)) { Log "  bsl: $l" }
    if ($bslRc -ne 0 -or -not (Test-Path "build\sonar\bsl-json.json")) {
      $lines | Set-Content -Path $sonarLog -Encoding UTF8
      return [PSCustomObject]@{ Ok = $false; Elapsed = $swAll.Elapsed.TotalSeconds; BslElapsed = $bslSec; ScanElapsed = 0; Error = "BSL LS failed (rc=$bslRc)" }
    }

    if (-not $sonarToken) {
      Log "ERROR: Missing SONAR_TOKEN"
      $lines | Set-Content -Path $sonarLog -Encoding UTF8
      return [PSCustomObject]@{ Ok = $false; Elapsed = $swAll.Elapsed.TotalSeconds; BslElapsed = $bslSec; ScanElapsed = 0; Error = "Missing SONAR_TOKEN" }
    }

    $swScan = [Diagnostics.Stopwatch]::StartNew()
    $scannerBat = Join-Path $deps "sonar-scanner\bin\sonar-scanner.bat"
    $scannerArgs = @(
      "-Dsonar.host.url=$($sonarHost.TrimEnd('/'))",
      "-Dsonar.token=$sonarToken",
      "-Dsonar.scanner.skipJreProvisioning=true",
      "-Dsonar.scanner.javaExePath=$java25"
    )
    if ($eventName -eq 'pull_request') {
      $scannerArgs += "-Dsonar.pullrequest.key=$prNum"
      $scannerArgs += "-Dsonar.pullrequest.branch=$headRef"
      $scannerArgs += "-Dsonar.pullrequest.base=$baseBranch"
    } else {
      $scannerArgs += "-Dsonar.branch.name=$branchName"
    }

    if (Test-Path $scannerBat) {
      Log "Starting native sonar-scanner-cli..."
      $env:SONAR_USER_HOME = "C:\ci-cache\sonar-home"
      New-Item -ItemType Directory -Force -Path $env:SONAR_USER_HOME | Out-Null
      $env:JAVA_TOOL_OPTIONS = "-XX:TieredStopAtLevel=1"
      $env:SONAR_SCANNER_OPTS = "-XX:TieredStopAtLevel=1"
      $scanOut = & $scannerBat @scannerArgs 2>&1
      $scanRc = $LASTEXITCODE
    } else {
      Log "Native sonar-scanner not found; falling back to Docker..."
      $workFwd = ($workDir -replace '\\', '/')
      $dockerArgs = $scannerArgs | ForEach-Object { $_ -replace 'http://127\.0\.0\.1:9000', 'http://sonarqube:9000' }
      $scanOut = docker run --rm --network benchmark-1c-sonar_default -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8 `
        -e SONAR_USER_HOME=/opt/sonar-scanner/.sonar `
        -v "C:/ci-cache/sonar:/opt/sonar-scanner/.sonar/cache" `
        -v "${workFwd}:/usr/src" -w /usr/src `
        sonarsource/sonar-scanner-cli:11.2 @dockerArgs 2>&1
      $scanRc = $LASTEXITCODE
    }
    $scanSec = $swScan.Elapsed.TotalSeconds
    Log ("sonar-scanner exit=$scanRc in {0:N2}s" -f $scanSec)
    foreach ($l in ($scanOut | Select-Object -Last 15)) { Log "  scan: $l" }

    $lines | Set-Content -Path $sonarLog -Encoding UTF8
    return [PSCustomObject]@{
      Ok          = ($scanRc -eq 0)
      Elapsed     = $swAll.Elapsed.TotalSeconds
      BslElapsed  = $bslSec
      ScanElapsed = $scanSec
      Error       = if ($scanRc -eq 0) { "" } else { "sonar-scanner failed (rc=$scanRc)" }
    }
  } -ArgumentList $workDir, $env:JAVA25_EXE, $env:SONAR_HOST_URL, $env:SONAR_TOKEN, $EventName, $PrNum, $HeadRef, $BaseBranch, $BranchName, $sonarLog
}

# 2. Sparse fetch ci-previews in background (reused for push!)
$previewsDir = Join-Path $runDir "ci-previews"
$baseDir = Join-Path $runDir "reports\baseline-screenshots"
$fetchJob = $null
if ($env:RUN_1C -eq 'true') {
  $fetchJob = Start-Job -ScriptBlock {
    param($previewsDir, $baseDir, $baseShotsCache, $token, $repo, $prNum)
    $ErrorActionPreference = 'Continue'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    if (Test-Path $previewsDir) { Remove-Item $previewsDir -Recurse -Force -ErrorAction SilentlyContinue }
    $remote = "https://x-access-token:$token@github.com/$repo.git"
    git clone --quiet --depth 1 --filter=blob:none --no-checkout --branch ci-previews $remote $previewsDir 2>$null
    $rc = $LASTEXITCODE
    $hasBranch = ($rc -eq 0)
    if ($hasBranch) {
      Push-Location $previewsDir
      $patterns = @("baseline")
      if ($prNum) { $patterns += "pr-$prNum" }
      git sparse-checkout init --cone 2>$null
      git sparse-checkout set @patterns 2>$null
      git checkout --quiet ci-previews 2>$null
      Pop-Location
      if (Test-Path (Join-Path $previewsDir "baseline")) {
        Copy-Item (Join-Path $previewsDir "baseline\*.png") $baseDir -Force -ErrorAction SilentlyContinue
      }
    } elseif (Test-Path $baseShotsCache) {
      Copy-Item (Join-Path $baseShotsCache "*.png") $baseDir -Force -ErrorAction SilentlyContinue
    }
    $cnt = @(Get-ChildItem $baseDir -Filter "*.png" -ErrorAction SilentlyContinue).Count
    return [PSCustomObject]@{ HasBranch = $hasBranch; Count = $cnt; Elapsed = $sw.Elapsed.TotalSeconds }
  } -ArgumentList $previewsDir, $baseDir, $env:BASE_SHOTS_CACHE, $env:GH_TOKEN, $repo, $PrNum
}

# 3. Foreground: 1C EDT / IB Cache / Regression / Screenshots
$regStatus = 'NOT_RUN'
$regTotal = 0; $regPassed = 0; $regFailed = 0
$edtSec = 0; $ibSec = 0; $regSec = 0; $shotSec = 0; $diffSec = 0; $pubSec = 0
$oneCErr = ""

if ($env:RUN_1C -eq 'true') {
  $ib = Join-Path $runDir "ib"
  if ($env:IB_HIT -eq 'true') {
    $swIb = [Diagnostics.Stopwatch]::StartNew()
    Copy-Item "$($env:IB_CACHE)\*" $ib -Recurse -Force
    $cachedTsv = Join-Path $env:IB_CACHE "edt-validate.tsv"
    if (Test-Path $cachedTsv) { Copy-Item $cachedTsv "$runDir\reports\edt-validate.tsv" -Force }
    $ibSec = $swIb.Elapsed.TotalSeconds
    Write-Host ("[IB CACHE HIT] Restored IB in {0:N2}s" -f $ibSec)
  } else {
    if ($env:XML_HIT -eq 'true') {
      $xml = $env:XML_CACHE
      Write-Host "[XML CACHE HIT] Reading XML directly from $xml"
      $cachedTsv = Join-Path $env:XML_CACHE "edt-validate.tsv"
      if (Test-Path $cachedTsv) { Copy-Item $cachedTsv "$runDir\reports\edt-validate.tsv" -Force }
    } else {
      $swEdt = [Diagnostics.Stopwatch]::StartNew()
      $xml = Join-Path $runDir "xml"
      $rootFwd = ($workDir -replace '\\', '/')
      $runFwd = ($runDir -replace '\\', '/')
      $tsv = "$runFwd/reports/edt-validate.tsv"
      $batchFile = Join-Path $runDir "edt-batch.txt"
      $log = Join-Path $runDir "reports\edt-batch.log"
      $cmds = @(
        "validate --file $tsv --project-list $rootFwd/FormEditor",
        "export --project $rootFwd/FormEditor --configuration-files $runFwd/xml"
      )
      [System.IO.File]::WriteAllText($batchFile, (($cmds -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))

      Push-Location (Split-Path $env:EDT_CLI)
      $prevEAP = $ErrorActionPreference
      $ErrorActionPreference = 'Continue'
      & $env:EDT_CLI -data "$($env:EDT_WS)" -timeout 1800 -file $batchFile *>&1 |
        ForEach-Object { "[{0:N1}s] {1}" -f $swEdt.Elapsed.TotalSeconds, $_ } |
        Tee-Object -FilePath $log
      $edtRc = $LASTEXITCODE
      $ErrorActionPreference = $prevEAP
      Pop-Location
      $edtSec = $swEdt.Elapsed.TotalSeconds
      Write-Host ("EDT Validate & Export finished (rc=$edtRc) in {0:N2}s" -f $edtSec)
      if ($edtRc -ne 0) {
        $metaLog = Join-Path $env:EDT_WS ".metadata\.log"
        if (Test-Path $metaLog) { Get-Content $metaLog -Tail 30 | Write-Host }
        $oneCErr = "EDT CLI failed with exit code $edtRc"
      } elseif (-not (Test-Path "$xml\Configuration.xml")) {
        $oneCErr = "EDT export did not produce Configuration.xml"
      } else {
        New-Item -ItemType Directory -Force -Path $env:XML_CACHE | Out-Null
        Copy-Item "$xml\*" $env:XML_CACHE -Recurse -Force
        if (Test-Path $tsv) { Copy-Item $tsv (Join-Path $env:XML_CACHE "edt-validate.tsv") -Force }
        New-Item -ItemType File -Force -Path (Join-Path $env:XML_CACHE ".complete") | Out-Null
      }
    }

    if (-not $oneCErr) {
      $swIb = [Diagnostics.Stopwatch]::StartNew()
      $logCreate = "$runDir\reports\ib-create.log"
      $logLoad = "$runDir\reports\ib-load.log"
      & $env:V8_EXE CREATEINFOBASE "File=`"$ib`";" /DisableStartupDialogs /Out $logCreate | Out-Null
      if ($LASTEXITCODE -ne 0) {
        $oneCErr = "CREATEINFOBASE failed (exit=$LASTEXITCODE)"
      } else {
        $logCheck = "$runDir\reports\ib-check.log"
        & $env:V8_EXE DESIGNER /F "$ib" /LoadConfigFromFiles "$xml" /UpdateDBCfg /DisableStartupDialogs /Out $logLoad | Out-Null
        $loadRc = $LASTEXITCODE
        Write-Host "DESIGNER load+update exit code: $loadRc"
        if ($loadRc -ne 0) {
          if (Test-Path $logLoad) { Get-Content $logLoad }
          $oneCErr = "LoadConfigFromFiles /UpdateDBCfg failed (exit=$loadRc)"
        } else {
          $prevEAP = $ErrorActionPreference
          $ErrorActionPreference = 'Continue'
          & $env:V8_EXE DESIGNER /F "$ib" /CheckConfig -ThinClient -Server -ExternalConnection /DisableStartupDialogs /Out $logCheck | Out-Null
          $checkRc = $LASTEXITCODE
          $ErrorActionPreference = $prevEAP
          Write-Host "CheckConfig exit code: $checkRc"
          if (Test-Path $logCheck) { Get-Content $logCheck | Select-Object -First 40 }
          New-Item -ItemType Directory -Force -Path $env:IB_CACHE | Out-Null
          Copy-Item "$ib\*" $env:IB_CACHE -Recurse -Force
          $tsvSrc = "$runDir\reports\edt-validate.tsv"
          if (Test-Path $tsvSrc) { Copy-Item $tsvSrc (Join-Path $env:IB_CACHE "edt-validate.tsv") -Force }
          New-Item -ItemType File -Force -Path (Join-Path $env:IB_CACHE ".complete") | Out-Null
        }
      }
      $ibSec = $swIb.Elapsed.TotalSeconds
      Write-Host ("Create IB + Load + CheckConfig took {0:N2}s" -f $ibSec)
    }
  }

  # Regression tests
  if (-not $oneCErr) {
    $swReg = [Diagnostics.Stopwatch]::StartNew()
    $reportJson = "$runDir\reports\regression-results.json"
    $outLog = "$runDir\reports\regression-1c.log"
    $proc = Start-Process -FilePath $env:V8_EXE -ArgumentList @(
      "ENTERPRISE",
      "/F`"$ib`"",
      "/C`"FormEditorRegression=$reportJson`"",
      "/DisableStartupDialogs",
      "/DisableStartupMessages",
      "/Out", "`"$outLog`""
    ) -PassThru
    $regFinished = $proc.WaitForExit(60000)
    if (-not $regFinished) {
      Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
      $oneCErr = "1C regression timed out after 60s"
    }
    $regSec = $swReg.Elapsed.TotalSeconds
    Write-Host ("1C regression finished=$regFinished exit=$($proc.ExitCode) in {0:N2}s" -f $regSec)

    if (-not (Test-Path $reportJson)) {
      $regStatus = 'MISSING'
      $oneCErr = "Regression report was not created"
    } else {
      $raw = (Get-Content $reportJson -Raw -Encoding UTF8).TrimStart([char]0xFEFF).Trim()
      if ($raw.StartsWith('{')) {
        $data = $raw | ConvertFrom-Json
        $regTotal = @($data.results).Count
        $regPassed = @($data.results | Where-Object { $_.status -eq 'PASS' }).Count
        $regFailed = @($data.results | Where-Object { $_.status -ne 'PASS' }).Count
        $regStatus = "$($data.status)"
      } else {
        $lines = $raw -split "\r?\n" | Where-Object { $_ -match '^(PASS|FAIL)\s*\|' }
        $regTotal = @($lines).Count
        $regPassed = @($lines | Where-Object { $_ -match '^PASS\s*\|' }).Count
        $regFailed = @($lines | Where-Object { $_ -match '^FAIL\s*\|' }).Count
        $regStatus = if ($regTotal -eq 0) { 'EMPTY' } elseif ($regFailed -eq 0) { 'PASS' } else { 'FAIL' }
      }
      Write-Host "Regression: status=$regStatus, passed=$regPassed/$regTotal, failed=$regFailed"
    }
  }

  # Single-session adaptive screenshots
  if (Test-Path (Join-Path $ib "1Cv8.1CD")) {
    $swShot = [Diagnostics.Stopwatch]::StartNew()
    $shotDir = "$runDir\reports\screenshots"
    try {
      & "$workDir\scripts\capture-form-windows.ps1" -V8Exe $env:V8_EXE -IbPath $ib -OutDir $shotDir -Sizes @("1280x720", "1440x900")
    } catch {
      Write-Warning "Screenshot capture failed: $($_.Exception.Message)"
    }
    $shotSec = $swShot.Elapsed.TotalSeconds
    Write-Host ("Screenshot capture step took {0:N2}s" -f $shotSec)
  }

  # Wait for ci-previews sparse fetch
  if ($fetchJob) {
    $fetchRes = Receive-Job -Job $fetchJob -Wait -AutoRemoveJob
    Write-Host ("ci-previews fetch: count=$($fetchRes.Count), elapsed={0:N2}s (overlapped)" -f $fetchRes.Elapsed)
  }

  # Visual Diff
  $swDiff = [Diagnostics.Stopwatch]::StartNew()
  $outDir = "$runDir\reports\visual-diff"
  $previewBase = if ($PrNum) { "https://raw.githubusercontent.com/$repo/ci-previews/pr-$PrNum" } else { "" }
  $prevEAP = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  & $env:PYTHON_EXE -c "import PIL" 2>$null
  $hasPil = ($LASTEXITCODE -eq 0)
  $ErrorActionPreference = $prevEAP
  if (-not $hasPil) { & $env:PYTHON_EXE -m pip install --quiet pillow }
  $diffArgs = @("$workDir\scripts\compare_screenshots.py", "--baseline-dir", $baseDir, "--current-dir", "$runDir\reports\screenshots", "--output-dir", $outDir)
  if ($previewBase) { $diffArgs += @("--preview-base-url", $previewBase) }
  & $env:PYTHON_EXE @diffArgs
  $mdPath = Join-Path $outDir "visual-diff.md"
  if ($previewBase -and (Test-Path $mdPath)) {
    $shaShort = $HeadSha.Substring(0, [Math]::Min(7, $HeadSha.Length))
    $mdText = [IO.File]::ReadAllText($mdPath, [Text.UTF8Encoding]::new($false))
    $mdText = $mdText -replace '(https://raw\.githubusercontent\.com/[^)\s]+\.png)(?!\?v=)', "`$1?v=$shaShort"
    [IO.File]::WriteAllText($mdPath, $mdText, [Text.UTF8Encoding]::new($false))
  }
  $diffSec = $swDiff.Elapsed.TotalSeconds
  Write-Host ("Visual diff took {0:N2}s" -f $diffSec)

  # Reuse ci-previews repo to publish screenshots (skip push if unchanged)
  $canPublish = ($EventName -eq 'push' -and $env:GITHUB_REF -eq 'refs/heads/master') -or
                ($EventName -eq 'pull_request' -and $PrHeadRepo -eq $repo)
  $pngs = @(Get-ChildItem "$runDir\reports\screenshots" -Filter "*.png" -ErrorAction SilentlyContinue)
  if ($canPublish -and $pngs.Count -gt 0) {
    $swPub = [Diagnostics.Stopwatch]::StartNew()
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $remote = "https://x-access-token:$($env:GH_TOKEN)@github.com/$repo.git"
    if (-not (Test-Path (Join-Path $previewsDir ".git"))) {
      New-Item -ItemType Directory -Force -Path $previewsDir | Out-Null
      Push-Location $previewsDir
      git init -q
      git remote add origin $remote
      git checkout -q --orphan ci-previews
    } else {
      Push-Location $previewsDir
      git remote set-url origin $remote
    }
    try {
      git config user.name "github-actions[bot]"
      git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
      if ($PrNum) {
        $dst = Join-Path $previewsDir "pr-$PrNum"
        if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
        New-Item -ItemType Directory -Force -Path "$dst\baseline", "$dst\current", "$dst\diff" | Out-Null
        Copy-Item "$runDir\reports\screenshots\*.png" "$dst\current" -Force -ErrorAction SilentlyContinue
        Copy-Item "$baseDir\*.png" "$dst\baseline" -Force -ErrorAction SilentlyContinue
        Copy-Item "$outDir\diff\*.png" "$dst\diff" -Force -ErrorAction SilentlyContinue
        git add "pr-$PrNum"
        $msg = "ci(previews): update screenshots for PR #$PrNum"
      } else {
        $dst = Join-Path $previewsDir "baseline"
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        Copy-Item "$runDir\reports\screenshots\*.png" $dst -Force -ErrorAction SilentlyContinue
        git add "baseline"
        $msg = "ci(baseline): update master screenshots ($($HeadSha.Substring(0,7)))"
        New-Item -ItemType Directory -Force -Path $env:BASE_SHOTS_CACHE | Out-Null
        Copy-Item "$runDir\reports\screenshots\*.png" $env:BASE_SHOTS_CACHE -Force -ErrorAction SilentlyContinue
      }
      git diff --cached --quiet
      if ($LASTEXITCODE -ne 0) {
        git commit -q -m $msg
        git push --quiet origin ci-previews
        if ($LASTEXITCODE -ne 0) { git push --quiet -f origin ci-previews }
        Write-Host "Published updated screenshots to ci-previews."
      } else {
        Write-Host "No screenshot changes to push to ci-previews."
      }
    } finally {
      Pop-Location
      $ErrorActionPreference = $prevEAP
      $global:LASTEXITCODE = 0
    }
    $pubSec = $swPub.Elapsed.TotalSeconds
    Write-Host ("Publish ci-previews took {0:N2}s" -f $pubSec)
  }
}

# 4. Wait for SonarQube background job
$sonarOk = $true
$sonarSec = 0; $bslSec = 0; $scanSec = 0
$sonarErr = ""
if ($sonarJob) {
  $sRes = Receive-Job -Job $sonarJob -Wait -AutoRemoveJob
  $sonarOk = $sRes.Ok
  $sonarSec = $sRes.Elapsed
  $bslSec = $sRes.BslElapsed
  $scanSec = $sRes.ScanElapsed
  $sonarErr = $sRes.Error
  Write-Host "=== SonarQube Background Job Log ==="
  if (Test-Path $sonarLog) { Get-Content $sonarLog | Write-Host }
  Write-Host ("Sonar total: {0:N2}s (BSL LS: {1:N2}s, sonar-scanner: {2:N2}s)" -f $sonarSec, $bslSec, $scanSec)
}

$totalSec = $pipeSw.Elapsed.TotalSeconds
$timings = ("wall={0:N1}s|edt={1:N1}s|ib={2:N1}s|reg={3:N1}s|shots={4:N1}s|diff={5:N1}s|pub={6:N1}s|sonar={7:N1}s(bsl={8:N1}s,scan={9:N1}s)" -f $totalSec,$edtSec,$ibSec,$regSec,$shotSec,$diffSec,$pubSec,$sonarSec,$bslSec,$scanSec)
Write-Host "=== Pipeline wall-clock: $timings ==="

"reg_status=$regStatus" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
"reg_total=$regTotal" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
"reg_passed=$regPassed" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
"reg_failed=$regFailed" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
"sonar_ok=$($sonarOk.ToString().ToLower())" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
"timings=$timings" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8

if ($oneCErr) { throw $oneCErr }
if (-not $sonarOk) { throw "SonarQube job failed: $sonarErr" }
