# AI Island — Windows one-command install:
#   irm https://raw.githubusercontent.com/shadowmonarchftw-star/ai-island/main/install.ps1 | iex
# Runs the Python app from source (no unsigned .exe, no SmartScreen warning).
# Re-running updates in place.
$ErrorActionPreference = "Stop"

Write-Host "==> AI Island installer (Windows)"

# Python 3.9+ required
$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) {
    Write-Host "Python not found. Install it first:" -ForegroundColor Yellow
    Write-Host "    winget install Python.Python.3.12"
    Write-Host "(check 'Add python.exe to PATH' if using the python.org installer), then re-run."
    exit 1
}

$dst = "$env:LOCALAPPDATA\AIIsland"
$zipUrl = "https://codeload.github.com/shadowmonarchftw-star/ai-island/zip/refs/heads/main"
$tmp = Join-Path $env:TEMP "ai-island-main.zip"

Write-Host "==> Downloading latest source"
Invoke-WebRequest -Uri $zipUrl -OutFile $tmp
$extract = Join-Path $env:TEMP "ai-island-extract"
if (Test-Path $extract) { Remove-Item -Recurse -Force $extract }
Expand-Archive -Path $tmp -DestinationPath $extract

Write-Host "==> Installing to $dst"
Get-Process -Name pythonw -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.CommandLine -match "ai_island" } |
    Stop-Process -Force -ErrorAction SilentlyContinue
if (Test-Path $dst) { Remove-Item -Recurse -Force $dst }
Move-Item (Join-Path $extract "ai-island-main") $dst
Remove-Item $tmp -Force

Write-Host "==> Installing tray-icon support (optional)"
python -m pip install --quiet --user pystray pillow 2>$null
if ($LASTEXITCODE -ne 0) { Write-Host "   (pystray install failed — app works, tray icon disabled)" }

Write-Host "==> Wiring agent hooks (configs backed up to .bak)"
python "$dst\windows\install_hooks.py"

# Start at login
$startup = [Environment]::GetFolderPath("Startup")
$shortcut = Join-Path $startup "AI Island.lnk"
$ws = New-Object -ComObject WScript.Shell
$lnk = $ws.CreateShortcut($shortcut)
$lnk.TargetPath = (Get-Command pythonw -ErrorAction SilentlyContinue).Source
if (-not $lnk.TargetPath) { $lnk.TargetPath = $py.Source }
$lnk.Arguments = "`"$dst\windows\ai_island.pyw`""
$lnk.WorkingDirectory = "$dst\windows"
$lnk.Save()

Write-Host "==> Launching"
Start-Process -FilePath $lnk.TargetPath -ArgumentList "`"$dst\windows\ai_island.pyw`"" -WorkingDirectory "$dst\windows"

Write-Host ""
Write-Host "Done. Dark bar at top-center of your screen — click it." -ForegroundColor Green
Write-Host "Codex CLI users: run /hooks inside Codex once to trust the hooks."
Write-Host "Update any time: re-run this installer."
Write-Host "Uninstall: python $dst\windows\install_hooks.py --uninstall ; remove $dst and the Startup shortcut."
