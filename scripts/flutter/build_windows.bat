@echo off
setlocal
cd /d "%~dp0..\..\frontend"
if not defined SENTRY_ENVIRONMENT set "SENTRY_ENVIRONMENT=production"
if not defined SENTRY_DSN (
  echo **********************************************************************
  echo WARNING: SENTRY_DSN is empty. This build does NOT report crashes.
  echo To report crashes, set SENTRY_DSN in this window and build again.
  echo **********************************************************************
  echo.
)
echo Building SushiScout for Windows (release)...
echo.
rem flutter is a .bat file too. Without "call", this script ends right there.
call flutter build windows --release "--dart-define=SENTRY_DSN=%SENTRY_DSN%" "--dart-define=SENTRY_ENVIRONMENT=%SENTRY_ENVIRONMENT%"
if errorlevel 1 (
  echo.
  echo Build FAILED.
  pause
  exit /b 1
)
echo.
echo Build complete! Output: build\windows\x64\runner\Release\
pause
