@echo off
rem results-view <run folder> [--out FILE] [--no-open]
rem Turns a screen reader test run folder into one accessible page, <run folder>\results.html.
rem Uses the audio-demo Python when it's installed; results_view.py needs only the standard library.
setlocal
set "DATA=%AUDIODEMO_DATA%"
if not defined DATA set "DATA=%LOCALAPPDATA%\audio-demo"
if exist "%DATA%\venv\Scripts\python.exe" (
    "%DATA%\venv\Scripts\python.exe" -I "%~dp0results_view.py" %*
) else (
    py -3 -I "%~dp0results_view.py" %*
)
exit /b %ERRORLEVEL%
