REM Every start applies the pending migrations first. A failed migration stops
REM the start, so the server never serves traffic against an outdated schema.
call "%~dp0\migrate.bat"
if errorlevel 1 exit /b 1

set PHX_SERVER=true
call "%~dp0\sound_shelf.bat" start
