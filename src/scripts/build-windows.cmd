@echo off
setlocal
set "@@upper@@_ROOT=%~dp0.."
set "@@upper@@_FRAMEWORK=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319"
if not exist "%@@upper@@_FRAMEWORK%\csc.exe" exit /b 2
set "@@upper@@_OUTPUT=%@@upper@@_ROOT%\dist-windows"
if not "%~1"=="" set "@@upper@@_OUTPUT=%~f1"
if not exist "%@@upper@@_OUTPUT%" mkdir "%@@upper@@_OUTPUT%"
"%@@upper@@_FRAMEWORK%\csc.exe" /nologo /target:winexe /platform:x64 /optimize+ /warn:4 /codepage:65001 /utf8output /out:"%@@upper@@_OUTPUT%\@@stem@@Agent.exe" /win32icon:"%@@upper@@_ROOT%\client-windows\@@stem@@.ico" /win32manifest:"%@@upper@@_ROOT%\client-windows\app.manifest" /resource:"%@@upper@@_ROOT%\client\SigningCertificate.pem",@@stem@@.UpdateCertificate /reference:System.dll /reference:System.Core.dll /reference:System.Drawing.dll /reference:System.Windows.Forms.dll /reference:System.Security.dll /reference:System.Web.Extensions.dll /reference:System.IO.Compression.dll /reference:Microsoft.CSharp.dll /reference:"%@@upper@@_FRAMEWORK%\WPF\WindowsBase.dll" /reference:"%@@upper@@_FRAMEWORK%\WPF\UIAutomationClient.dll" /reference:"%@@upper@@_FRAMEWORK%\WPF\UIAutomationTypes.dll" "%@@upper@@_ROOT%\client-windows\*.cs"
if errorlevel 1 exit /b 1
echo Windows development build compiled. NOT a signed/public installer.
exit /b 0
