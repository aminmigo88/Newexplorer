# CI only: installs the Companion with its setup file, runs it against a stand-in iPhone
# (Scripts/mock_iphone.py) and saves pictures of each page to output-screenshots.
$ErrorActionPreference = 'Stop'
$out = Join-Path (Get-Location) 'output-screenshots'
New-Item -ItemType Directory -Force -Path $out | Out-Null

Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int a, out RECT r, int s);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
'@
[Win]::SetProcessDPIAware() | Out-Null

function Shot($name) {
  Start-Sleep -Seconds 4
  $p = Get-Process NewExplorerCompanion -ErrorAction Stop | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
  [Win]::SetForegroundWindow($p.MainWindowHandle) | Out-Null
  Start-Sleep -Milliseconds 800
  $r = New-Object Win+RECT
  [Win]::DwmGetWindowAttribute($p.MainWindowHandle, 9, [ref]$r, 16) | Out-Null
  $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
  $bmp = New-Object System.Drawing.Bitmap $w, $h
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.CopyFromScreen($r.Left, $r.Top, 0, 0, $bmp.Size)
  $bmp.Save((Join-Path $out "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
  # Also print a JPEG copy in the log, so the pictures can be checked without downloading the artifact.
  $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
  $params = New-Object System.Drawing.Imaging.EncoderParameters 1
  $params.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter ([System.Drawing.Imaging.Encoder]::Quality), 80L
  $ms = New-Object System.IO.MemoryStream
  $bmp.Save($ms, $codec, $params)
  $b64 = [Convert]::ToBase64String($ms.ToArray())
  $ms.Dispose()
  Write-Host "===SHOT $name==="
  for ($i = 0; $i -lt $b64.Length; $i += 3000) { Write-Host $b64.Substring($i, [Math]::Min(3000, $b64.Length - $i)) }
  Write-Host "===END $name==="
  $g.Dispose(); $bmp.Dispose()
  Write-Host "Saved $name.png ($w x $h)"
}

# 1. Install for the current user, silently, without Start with Windows.
$setup = Get-Item 'output-companion/NewExplorer-Companion-Setup.exe'
$p = Start-Process $setup.FullName -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/TASKS=""' -PassThru -Wait
if ($p.ExitCode -ne 0) { throw "Setup failed with code $($p.ExitCode)" }
$app = Join-Path $env:LOCALAPPDATA 'Programs\NewExplorer Companion'
foreach ($f in 'NewExplorerCompanion.exe', 'newexplorer-companion.exe') {
  if (-not (Test-Path (Join-Path $app $f))) { throw "$f was not installed" }
}
Write-Host "Installed to $app"

# 2. A stand-in iPhone and the engine talking to it over loopback instead of USB.
python -m pip install --quiet pillow
$pin = '482913'
$mock = Start-Process python -ArgumentList 'Scripts/mock_iphone.py', '27991', $pin -PassThru -WindowStyle Hidden
$share = Join-Path $env:RUNNER_TEMP 'Shared'
New-Item -ItemType Directory -Force -Path $share | Out-Null
$engine = Start-Process (Join-Path $app 'newexplorer-companion.exe') -PassThru -WindowStyle Hidden -ArgumentList `
  '--root', $share, '--port', '8088', '--ui-port', '8089', '--token', 'DEMO-TOKEN',
  '--usb-loopback-host', '127.0.0.1', '--usb-iphone-port', '27991', '--usb-reverse-port', '27992'
for ($i = 0; $i -lt 50; $i++) {
  try { Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/health' | Out-Null; break } catch { Start-Sleep -Milliseconds 200 }
}

# A folder with a few files for the This PC page: the left pane opens it, the right pane shows This PC.
$demo = Join-Path $env:RUNNER_TEMP 'Demo'
New-Item -ItemType Directory -Force -Path (Join-Path $demo 'Projects'), (Join-Path $demo 'Photos') | Out-Null
Set-Content -Path (Join-Path $demo 'notes.txt') -Value 'NewExplorer This PC demo'
$pic = New-Object System.Drawing.Bitmap 96, 96
$pg = [System.Drawing.Graphics]::FromImage($pic)
$pg.Clear([System.Drawing.Color]::SteelBlue)
$pg.FillEllipse([System.Drawing.Brushes]::Gold, 20, 20, 56, 56)
$pic.Save((Join-Path $demo 'picture.png'), [System.Drawing.Imaging.ImageFormat]::Png)
$pg.Dispose(); $pic.Dispose()
Compress-Archive -Path (Join-Path $demo 'notes.txt') -DestinationPath (Join-Path $demo 'backup.zip') -Force
$cfg = Join-Path $env:APPDATA 'NewExplorer'
New-Item -ItemType Directory -Force -Path $cfg | Out-Null
$panes = @(@{ path = $demo; sort = 'name'; reversed = $false }, @{ path = ''; sort = 'name'; reversed = $false })
@{ tabs = $false; tab = 0; hidden = $false; panes = $panes } | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $cfg 'pc-explorer.json')

# 3. The window, first waiting for the PIN, then unlocked on each page.
Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--ui-url', 'http://127.0.0.1:8089/', '--page', 'home'
Start-Sleep -Seconds 6
Shot '1-home-pin'

$session = New-Object Microsoft.PowerShell.Commands.WebRequestSession
Invoke-WebRequest 'http://127.0.0.1:8089/' -WebSession $session -UseBasicParsing | Out-Null
Invoke-RestMethod 'http://127.0.0.1:8089/_nx_ui/pin' -Method Post -WebSession $session -ContentType 'application/json' -Body "{`"pin`":`"$pin`"}" | Out-Null
Shot '2-home-connected'

foreach ($page in 'pc', 'photos', 'files', 'settings') {
  Start-Process (Join-Path $app 'NewExplorerCompanion.exe') -ArgumentList '--page', $page
  Shot "3-$page"
}

$running = Get-Process NewExplorerCompanion -ErrorAction SilentlyContinue
if (-not $running) { throw 'The Companion window closed by itself' }
$running | Stop-Process -Force
Stop-Process -Id $engine.Id -Force -ErrorAction SilentlyContinue
Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue
