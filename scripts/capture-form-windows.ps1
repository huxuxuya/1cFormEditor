<#
.SYNOPSIS
  Opens a 1C FormEditor file IB on Windows, resizes the window to target
  resolutions, and captures PNG screenshots of the rendered form for CI
  visual regression comparisons.
.NOTES
  Compatible with Windows PowerShell 5.1.
  Non-fatal if the runner has no interactive desktop session.
#>
param(
  [Parameter(Mandatory = $true)][string]$V8Exe,
  [Parameter(Mandatory = $true)][string]$IbPath,
  [Parameter(Mandatory = $true)][string]$OutDir,
  [int]$StartupTimeoutSeconds = 90,
  [int]$RenderWaitSeconds = 8,
  [string[]]$Sizes = @("1280x720", "1440x900"),
  [string[]]$Pages = @(
    "ПерваяСтраница=fields",
    "СтраницаКомандыИДекорации=commands",
    "ВтораяСтраница=summary",
    "СтраницаДинамическийСписок=dynamic-list",
    "СтраницаПротоколАвтотестов=tests"
  )
)

$ErrorActionPreference = "Stop"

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

function Save-WindowScreenshot([IntPtr]$hwnd, [int]$width, [int]$height, [string]$filePath) {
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
  Start-Sleep -Seconds 2

  $rect = New-Object Win32Shot+RECT
  $ok = [Win32Shot]::GetWindowRect($hwnd, [ref]$rect)
  if (-not $ok) {
    Write-Warning "GetWindowRect failed for $filePath"
    return $false
  }

  $capW = [Math]::Max(1, $rect.Right - $rect.Left)
  $capH = [Math]::Max(1, $rect.Bottom - $rect.Top)
  if ($capW -lt 200 -or $capH -lt 200) {
    Write-Warning "Window too small (${capW}x${capH}) for $filePath"
    return $false
  }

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
    $bmp.Save($filePath, [System.Drawing.Imaging.ImageFormat]::Png)
    Write-Host "Saved screenshot: $filePath (${capW}x${capH}, printWindow=$printed)"
    return $true
  } catch {
    Write-Warning "Screenshot capture failed for ${filePath}: $($_.Exception.Message)"
    return $false
  } finally {
    $gfx.Dispose()
    $bmp.Dispose()
  }
}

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

  Write-Host "Starting 1C:Enterprise for screenshot capture (page=$pageName, slug=$pageSlug)..."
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
      Start-Sleep -Milliseconds 500
    }

    if ($hwnd -eq [IntPtr]::Zero) {
      Write-Warning "No main window handle appeared within ${StartupTimeoutSeconds}s (runner may be non-interactive); skipping remaining screenshots."
      exit 0
    }

    Write-Host "Main window detected ($hwnd) for page=$pageName; waiting ${RenderWaitSeconds}s for form render..."
    Start-Sleep -Seconds $RenderWaitSeconds

    foreach ($sizeSpec in $Sizes) {
      if ($sizeSpec -match '^(\d+)x(\d+)$') {
        $w = [int]$Matches[1]
        $h = [int]$Matches[2]
        $outPath = Join-Path $OutDir "form-${pageSlug}-${w}x${h}.png"
        [void](Save-WindowScreenshot -hwnd $hwnd -width $w -height $h -filePath $outPath)
      } else {
        Write-Warning "Ignoring invalid size spec: $sizeSpec"
      }
    }
  } finally {
    if ($proc -and -not $proc.HasExited) {
      Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
      [void]$proc.WaitForExit(5000)
    }
  }
}
