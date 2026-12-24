@echo off
rem Double-click to start the FRM live-alert test UI and open it in the browser. Close this window to stop it.
title FRM live-alert test UI
set "URL=http://localhost:5199"

powershell -NoProfile -Command "try { Invoke-WebRequest '%URL%' -UseBasicParsing -TimeoutSec 2 | Out-Null; exit 0 } catch { exit 1 }"
if %errorlevel%==0 (
    echo Already running. Opening %URL%
    start "" "%URL%"
    exit /b 0
)

rem Opens the browser once the build finishes and the site answers (gives up after 5 minutes).
start "" /b powershell -NoProfile -WindowStyle Hidden -Command "for ($i = 0; $i -lt 300; $i++) { try { Invoke-WebRequest '%URL%' -UseBasicParsing -TimeoutSec 2 | Out-Null; Start-Process '%URL%'; break } catch { Start-Sleep 1 } }"

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1"

echo.
echo The test UI has stopped. Read any red error above.
pause
