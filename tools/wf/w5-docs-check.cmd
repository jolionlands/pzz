@echo off
rem W5-DOCS check: the documentation gate for slice w5-docs.
rem Reads docs\*.md and checks them against the tree and the built binary.
rem Run from the worktree root after `zig build`. Exit 0 means every check passed.
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0w5-docs-check.ps1"
exit /b %ERRORLEVEL%
