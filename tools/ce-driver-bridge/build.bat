@echo off
setlocal
rem ce-driver-bridge - driver bridge for CE CLI (CTF-HD2-MEMLAB-01)
rem outputs: bin\ce-driver-bridge.dll  bin\ce-lab.exe
set "ROOT=%~dp0"
set "SDK=%~1"
if not defined SDK set "SDK=%ROOT%..\juediqianbing2\driver_sdk"
if not exist "%SDK%\client\memrw_api.c" (
  echo [error] missing driver SDK at %SDK%
  exit /b 1
)
set "VCVARS="
for %%p in (
  "C:\Program Files (x86)\Microsoft Visual Studio\18\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
  "C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat"
  "C:\Program Files\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat"
) do if exist %%p set "VCVARS=%%~p"
if not defined VCVARS (
  echo [error] vcvars64.bat not found
  exit /b 2
)
call "%VCVARS%" >nul || exit /b 3
if not exist "%ROOT%bin" mkdir "%ROOT%bin"
if not exist "%ROOT%obj" mkdir "%ROOT%obj"
cd /d "%ROOT%"

rem bridge DLL (driver client included)
cl /nologo /utf-8 /std:c++17 /O2 /W4 /EHsc /LD ^
  /I"%SDK%\client" /I"%SDK%\include" /I"%SDK%\shared" /I"%SDK%\protection\generated" ^
  src\bridge.cpp "%SDK%\client\memrw_api.c" "%SDK%\shared\memrw_secure.c" ^
  /Fo"%ROOT%obj\\" /Fe"%ROOT%bin\ce-driver-bridge.dll" ^
  /link /DLL advapi32.lib bcrypt.lib ntdll.lib /IMPLIB:"%ROOT%obj\ce-driver-bridge.lib"
if errorlevel 1 (echo [error] bridge build failed & exit /b 4)

rem launcher (injects bridge into an existing ce-cli.exe and forwards args/exit code)
cl /nologo /utf-8 /std:c++17 /O2 /W4 /EHsc ^
  src\launcher.cpp ^
  /Fo"%ROOT%obj\\" /Fe"%ROOT%bin\ce-lab.exe" ^
  /link advapi32.lib
if errorlevel 1 (echo [error] launcher build failed & exit /b 5)

echo [ok] %ROOT%bin\ce-lab.exe
echo [ok] %ROOT%bin\ce-driver-bridge.dll
