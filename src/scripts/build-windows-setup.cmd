@echo off
setlocal
if "%~1"=="" exit /b 2
if "%~2"=="" exit /b 2
set "@@upper@@_ROOT=%~dp0.."
set "@@upper@@_FRAMEWORK=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319"
set "@@upper@@_PAYLOAD=%~f1"
set "@@upper@@_SETUP=%~f2"
if not exist "%@@upper@@_PAYLOAD%" exit /b 2
"%@@upper@@_FRAMEWORK%\csc.exe" /nologo /target:winexe /platform:x64 /optimize+ /warn:4 /codepage:65001 /utf8output /out:"%@@upper@@_SETUP%" /win32icon:"%@@upper@@_ROOT%\client-windows\@@stem@@.ico" /win32manifest:"%@@upper@@_ROOT%\client-windows\app.manifest" /resource:"%@@upper@@_PAYLOAD%",@@stem@@.InstallPayload /resource:"%@@upper@@_ROOT%\client\SigningCertificate.pem",@@stem@@.UpdateCertificate /reference:System.dll /reference:System.Core.dll /reference:System.Drawing.dll /reference:System.Windows.Forms.dll /reference:System.Security.dll /reference:System.Web.Extensions.dll /reference:System.IO.Compression.dll /reference:Microsoft.CSharp.dll /reference:"%@@upper@@_FRAMEWORK%\WPF\WindowsBase.dll" /reference:"%@@upper@@_FRAMEWORK%\WPF\UIAutomationClient.dll" /reference:"%@@upper@@_FRAMEWORK%\WPF\UIAutomationTypes.dll" "%@@upper@@_ROOT%\client-windows\*.cs"
if errorlevel 1 exit /b 1
echo Windows preview installer compiled. Authenticode trust NOT claimed.
exit /b 0
