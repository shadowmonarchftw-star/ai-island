@echo off
REM Builds dist\AIIsland.exe (standalone, no Python needed on target machine).
REM Run this ON A WINDOWS MACHINE with Python 3.9+ installed:
REM   pip install pyinstaller
REM   build-exe.bat
cd /d "%~dp0"
pip show pyinstaller >nul 2>&1 || pip install pyinstaller
pyinstaller --onefile --noconsole --name AIIsland ai_island.pyw
echo.
echo Done: dist\AIIsland.exe
echo Ship it together with install_hooks.py + adapters\adapter.py (only needed
echo for CLI agents; desktop-app watching works with the exe alone).
pause
