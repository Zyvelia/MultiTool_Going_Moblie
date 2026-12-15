@echo off
setlocal
title ZMultiTool - Push Music Update to main

REM Run this from inside your existing Git clone after copying the update files in.
REM This script uses a normal push; it NEVER force-pushes or overwrites remote history.

set "EXPECTED_URL=https://github.com/Zyvelia/MultiTool_Going_Moblie.git"
set "COMMIT_MSG=Improve music player and add bulk library downloads"

cd /d "%~dp0"

echo.
echo ================================================
echo   ZMultiTool - Push Music Update to main
echo ================================================
echo.

where git >nul 2>nul
if errorlevel 1 (
  echo ERROR: Git is not installed or not on PATH.
  echo Install Git for Windows, then try again.
  goto :fail
)

if not exist ".git" (
  echo ERROR: This folder is not a Git clone.
  echo.
  echo Extract/copy these updated files into your existing
  echo MultiTool_Going_Moblie Git repository, then run this BAT there.
  goto :fail
)

for /f "delims=" %%R in ('git remote get-url origin 2^>nul') do set "ORIGIN_URL=%%R"
if not defined ORIGIN_URL (
  echo ERROR: No origin remote is configured.
  echo Expected: %EXPECTED_URL%
  goto :fail
)

echo Repository: %ORIGIN_URL%
echo.

git status --short
echo.

set "BRANCH="
for /f "delims=" %%B in ('git branch --show-current') do set "BRANCH=%%B"
if /i not "%BRANCH%"=="main" (
  echo ERROR: You are on branch "%BRANCH%", not main.
  echo Switch to main and run this script again.
  goto :fail
)

echo Fetching latest origin/main...
git fetch origin main
if errorlevel 1 goto :fail

echo.
echo Updating local main without discarding local changes...
git pull --rebase origin main
if errorlevel 1 (
  echo.
  echo ERROR: Pull/rebase failed, likely due to conflicts.
  echo Resolve the conflicts manually, then run this script again.
  goto :fail
)

echo.
echo Staging update...
git add -A
if errorlevel 1 goto :fail

git diff --cached --quiet
if not errorlevel 1 (
  echo.
  echo No new changes to commit. Nothing needs pushing.
  pause
  exit /b 0
)

echo.
set /p "CONFIRM=Commit and push these changes to origin/main? (Y/N): "
if /i not "%CONFIRM%"=="Y" (
  echo Cancelled. No commit or push was made.
  pause
  exit /b 0
)

git commit -m "%COMMIT_MSG%"
if errorlevel 1 goto :fail

echo.
echo Pushing to origin/main...
git push origin main
if errorlevel 1 (
  echo.
  echo ERROR: Push failed. Your local commit is still saved.
  echo Check authentication, branch protection, and remote changes.
  goto :fail
)

echo.
echo SUCCESS: Music update pushed to GitHub main.
echo GitHub Actions should start automatically if configured.
pause
exit /b 0

:fail
echo.
echo Operation stopped. No force-push was attempted.
pause
exit /b 1
