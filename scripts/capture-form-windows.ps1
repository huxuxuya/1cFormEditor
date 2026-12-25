<#
.SYNOPSIS
  Opens a 1C FormEditor file IB on Windows, switches pages inside a single
  1C:Enterprise session (when supported via FormEditorCapture=), resizes the
  window to target resolutions, waits adaptively for frame stabilization, and
  captures PNG screenshots for CI visual regression comparisons.
.NOTES
  Compatible with Windows PowerShell 5.1.
  Non-fatal if the runner has no interactive desktop session.
#>
param(
  [Parameter(Mandatory = $true)][string]$V8Exe,
  [Parameter(Mandatory = $true)][string]$IbPath,
  [Parameter(Mandatory = $true)][string]$OutDir,
  [int]$StartupTimeoutSeconds = 90,
  [int]$RenderWaitSeconds = 5,
  [int]$ResizeMaxWaitMs = 2000,
  [int]$PollIntervalMs = 150,
  [string[]]$Sizes = @("1280x720", "1440x900"),
  [string[]]$Pages = @(
    "fields",
    "commands",
    "summary",
    "dynamic-list",
    "tests"
  )
)

$ErrorActionPreference = "Stop"
$totalSw = [Diagnostics.Stopwatch]::StartNew()

if (-not (Test-Path $V8Exe)) { throw "1cv8.exe not found: $V8Exe" }
if (-not (Test-Path $IbPath)) { throw "File IB not found: $IbPath" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
if (-not ("Win32Shot" -as [type])) {
  Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class Win32Shot {
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT {
    public int Left;
    public int Top;
    public int Right;
    public int Bottom;
  }

  [DllImport("user32.dll")]
  public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

  [DllImport("user32.dll")]
  public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

  [DllImport("user32.dll")]
  public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

  [DllImport("user32.dll")]
  public static extern bool SetForegroundWindow(IntPtr hWnd);

  [DllImport("user32.dll")]
  public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);

  public const int SW_RESTORE = 9;
  public const uint SWP_NOZORDER = 0x0004;
  public const uint SWP_SHOWWINDOW = 0x0040;
  public const uint PW_RENDERFULLCONTENT = 0x00000002;
}
"@
}

function Capture-WindowBitmap([IntPtr]$hwnd) {
  $rect = New-Object Win32Shot+RECT
  if (-not [Win32Shot]::GetWindowRect($hwnd, [ref]$rect)) { return $null }
  $capW = [Math]::Max(1, $rect.Right - $rect.Left)
  $capH = [Math]::Max(1, $rect.Bottom - $rect.Top)
  if ($capW -lt 200 -or $capH -lt 200) { return $null }

  $bmp = New-Object System.Drawing.Bitmap($capW, $capH)
  $gfx = [System.Drawing.Graphics]::FromImage($bmp)
  try {
    $hdc = $gfx.GetHdc()
    $printed = $false
    try {
      $printed = [Win32Shot]::PrintWindow($hwnd, $hdc, [Win32Shot]::PW_RENDERFULLCONTENT)
    } finally {
      $gfx.ReleaseHdc($hdc)
    }
    if (-not $printed) {
      $capX = [Math]::Max(0, $rect.Left)
      $capY = [Math]::Max(0, $rect.Top)
      $gfx.CopyFromScreen($capX, $capY, 0, 0, (New-Object System.Drawing.Size($capW, $capH)))
    }
    return [PSCustomObject]@{ Bitmap = $bmp; Width = $capW; Height = $capH; Printed = $printed }
  } catch {
    $bmp.Dispose()
    return $null
  } finally {
    $gfx.Dispose()
  }
}

function Get-FrameSignature($bmp) {
  $sample = New-Object System.Drawing.Bitmap(64, 36)
  $g = [System.Drawing.Graphics]::FromImage($sample)
  try {
    $g.DrawImage($bmp, 0, 0, 64, 36)
    $rect = New-Object System.Drawing.Rectangle(0, 0, 64, 36)
    $data = $sample.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
      $bytes = New-Object byte[] ($data.Stride * $data.Height)
      [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
      $sha = [System.Security.Cryptography.SHA1]::Create()
      try {
        return [BitConverter]::ToString($sha.ComputeHash($bytes))
      } finally {
        $sha.Dispose()
      }
    } finally {
      $sample.UnlockBits($data)
    }
  } finally {
    $g.Dispose()
    $sample.Dispose()
  }
}

function Wait-ForStableFrame([IntPtr]$hwnd, [int]$maxWaitMs, [int]$minWaitMs = 200) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  if ($minWaitMs -gt 0) { Start-Sleep -Milliseconds $minWaitMs }
  $prevSig = $null
  $lastCap = $null
  while ($true) {
    $cap = Capture-WindowBitmap -hwnd $hwnd
    if ($cap) {
      $sig = Get-FrameSignature -bmp $cap.Bitmap
      if ($lastCap) { $lastCap.Bitmap.Dispose() }
      $lastCap = $cap
      if ($prevSig -and $sig -eq $prevSig) {
        return $lastCap
      }
      $prevSig = $sig
    }
    if ($sw.ElapsedMilliseconds -ge $maxWaitMs) {
      return $lastCap
    }
    Start-Sleep -Milliseconds $PollIntervalMs
  }
}

function Save-WindowScreenshot([IntPtr]$hwnd, [int]$width, [int]$height, [string]$filePath, [int]$maxWaitMs) {
  [void][Win32Shot]::ShowWindow($hwnd, [Win32Shot]::SW_RESTORE)
  [void][Win32Shot]::SetWindowPos(
    $hwnd,
    [IntPtr]::Zero,
    0,
    0,
    $width,
    $height,
    ([Win32Shot]::SWP_NOZORDER -bor [Win32Shot]::SWP_SHOWWINDOW)
  )
  [void][Win32Shot]::SetForegroundWindow($hwnd)

  $cap = Wait-ForStableFrame -hwnd $hwnd -maxWaitMs $maxWaitMs -minWaitMs 200
  if (-not $cap) {
    Write-Warning "Failed to capture frame for $filePath"
    return $false
  }
  try {
    $cap.Bitmap.Save($filePath, [System.Drawing.Imaging.ImageFormat]::Png)
    Write-Host "Saved screenshot: $filePath ($($cap.Width)x$($cap.Height), printWindow=$($cap.Printed))"
    return $true
  } catch {
    Write-Warning "Screenshot save failed for ${filePath}: $($_.Exception.Message)"
    return $false
  } finally {
    $cap.Bitmap.Dispose()
  }
}

function Capture-AllSingleSession() {
  $ctrlDir = Join-Path $OutDir "_capture_ctrl"
  if (Test-Path $ctrlDir) { Remove-Item $ctrlDir -Recurse -Force -ErrorAction SilentlyContinue }
  New-Item -ItemType Directory -Force -Path $ctrlDir | Out-Null

  $cmdFile = Join-Path $ctrlDir "cmd.txt"
  $readyFile = Join-Path $ctrlDir "ready.txt"
  $utf8NoBom = [System.Text.UTF8Encoding]::new($false)

  $args = @(
    "ENTERPRISE",
    "/F`"$IbPath`"",
    "/DisableStartupDialogs",
    "/DisableStartupMessages",
    "/C`"FormEditorCapture=$ctrlDir`""
  )

  Write-Host "Starting single 1C:Enterprise session for $($Pages.Count) page(s)..."
  $proc = Start-Process -FilePath $V8Exe -ArgumentList $args -PassThru
  try {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $hwnd = [IntPtr]::Zero
    while ($sw.Elapsed.TotalSeconds -lt $StartupTimeoutSeconds) {
      if ($proc.HasExited) {
        Write-Warning "1cv8.exe exited early (code=$($proc.ExitCode))"
        return $false
      }
      $proc.Refresh()
      if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
        $hwnd = $proc.MainWindowHandle
        break
      }
      Start-Sleep -Milliseconds 100
    }
    if ($hwnd -eq [IntPtr]::Zero) {
      Write-Warning "No main window handle appeared within ${StartupTimeoutSeconds}s (runner may be non-interactive); skipping screenshots."
      return $true
    }
    Write-Host ("Main window detected ($hwnd) in {0:N1}s" -f $sw.Elapsed.TotalSeconds)

    for ($i = 0; $i -lt $Pages.Count; $i++) {
      $pageSpec = $Pages[$i]
      $parts = $pageSpec -split '=', 2
      $pageName = $parts[0].Trim()
      $pageSlug = if ($parts.Count -ge 2 -and $parts[1].Trim()) { $parts[1].Trim() } else { $pageName }

      if (Test-Path $readyFile) { Remove-Item $readyFile -Force -ErrorAction SilentlyContinue }
      [System.IO.File]::WriteAllText($cmdFile, $pageName, $utf8NoBom)

      $waitReadyMs = if ($i -eq 0) { 10000 } else { 4000 }
      $rsw = [Diagnostics.Stopwatch]::StartNew()
      $ready = $false
      while ($rsw.ElapsedMilliseconds -lt $waitReadyMs) {
        if ($proc.HasExited) {
          Write-Warning "1cv8.exe exited during page switch ($pageName)"
          return $false
        }
        if (Test-Path $readyFile) {
          $ready = $true
          break
        }
        Start-Sleep -Milliseconds 80
      }

      if (-not $ready) {
        if ($i -eq 0) {
          Write-Warning "Single-session capture handshake not supported by IB; falling back to per-page mode."
          return $false
        }
        Write-Warning "Timed out waiting for ready.txt on page=$pageName; capturing anyway."
      }

      $pageMaxWait = if ($i -eq 0) { $RenderWaitSeconds * 1000 } else { $ResizeMaxWaitMs }
      foreach ($sizeSpec in $Sizes) {
        if ($sizeSpec -match '^(\d+)x(\d+)$') {
          $w = [int]$Matches[1]
          $h = [int]$Matches[2]
          $outPath = Join-Path $OutDir "form-${pageSlug}-${w}x${h}.png"
          [void](Save-WindowScreenshot -hwnd $hwnd -width $w -height $h -filePath $outPath -maxWaitMs $pageMaxWait)
          $pageMaxWait = $ResizeMaxWaitMs
        } else {
          Write-Warning "Ignoring invalid size spec: $sizeSpec"
        }
      }
    }

    # Request clean exit from 1C
    [System.IO.File]::WriteAllText($cmdFile, "DONE", $utf8NoBom)
    if (-not $proc.WaitForExit(3000)) {
      Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
      [void]$proc.WaitForExit(2000)
    }
    return $true
  } finally {
    if ($proc -and -not $proc.HasExited) {
      Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
      [void]$proc.WaitForExit(3000)
    }
    if (Test-Path $ctrlDir) { Remove-Item $ctrlDir -Recurse -Force -ErrorAction SilentlyContinue }
  }
}

function Capture-PerPageFallback() {
  foreach ($pageSpec in $Pages) {
    $parts = $pageSpec -split '=', 2
    $pageName = $parts[0].Trim()
    $pageSlug = if ($parts.Count -ge 2 -and $parts[1].Trim()) { $parts[1].Trim() } else { $pageName }

    $args = @(
      "ENTERPRISE",
      "/F`"$IbPath`"",
      "/DisableStartupDialogs",
      "/DisableStartupMessages",
      "/C`"FormEditorPage=$pageName`""
    )

    Write-Host "Starting 1C:Enterprise (fallback) for page=$pageName..."
    $proc = Start-Process -FilePath $V8Exe -ArgumentList $args -PassThru
    try {
      $sw = [Diagnostics.Stopwatch]::StartNew()
      $hwnd = [IntPtr]::Zero
      while ($sw.Elapsed.TotalSeconds -lt $StartupTimeoutSeconds) {
        if ($proc.HasExited) {
          Write-Warning "1cv8.exe exited early (code=$($proc.ExitCode)) for page=$pageName; skipping."
          break
        }
        $proc.Refresh()
        if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
          $hwnd = $proc.MainWindowHandle
          break
        }
        Start-Sleep -Milliseconds 150
      }

      if ($hwnd -eq [IntPtr]::Zero) {
        Write-Warning "No main window handle appeared within ${StartupTimeoutSeconds}s (runner may be non-interactive); skipping remaining screenshots."
        return
      }

      $first = $true
      foreach ($sizeSpec in $Sizes) {
        if ($sizeSpec -match '^(\d+)x(\d+)$') {
          $w = [int]$Matches[1]
          $h = [int]$Matches[2]
          $waitMs = if ($first) { $RenderWaitSeconds * 1000 } else { $ResizeMaxWaitMs }
          $outPath = Join-Path $OutDir "form-${pageSlug}-${w}x${h}.png"
          [void](Save-WindowScreenshot -hwnd $hwnd -width $w -height $h -filePath $outPath -maxWaitMs $waitMs)
          $first = $false
        }
      }
    } finally {
      if ($proc -and -not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        [void]$proc.WaitForExit(3000)
      }
    }
  }
}

$ok = Capture-AllSingleSession
if (-not $ok) {
  Capture-PerPageFallback
}
Write-Host ("Total screenshot capture time: {0:N1}s" -f $totalSw.Elapsed.TotalSeconds)
