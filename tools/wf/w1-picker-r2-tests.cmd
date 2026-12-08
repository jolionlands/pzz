@echo off
rem Filtered unit tests for the w1-picker-r2 slice. Needs a prior `check` on the same worktree.
powershell -NoProfile -ExecutionPolicy Bypass -File tools\wf\w1-picker-r2-tests.ps1
