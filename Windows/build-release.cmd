@echo off
setlocal DisableDelayedExpansion
if "%~4"=="" (
    echo Usage: build-release.cmd toolchain-directory dotnet-directory work-directory output-directory
    exit /b 2
)

for %%D in ("%~dp0..") do set "CSM_PROJECT=%%~fD"
set "CSM_TOOLS=%~f1"
set "CSM_DOTNET=%~f2"
set "CSM_WORK=%~f3"
set "CSM_OUTPUT=%~f4"
set "CSM_SWIFT=%CSM_TOOLS%\Swift"
set "CSM_SWIFT_BIN=%CSM_SWIFT%\Toolchains\6.2.3+Asserts\usr\bin"
set "CSM_SWIFT_SDK=%CSM_SWIFT%\Platforms\6.2.3\Windows.platform\Developer\SDKs\Windows.sdk"
set "CSM_SWIFT_RESOURCES=%CSM_SWIFT_SDK%\usr\lib\swift"
set "CSM_SWIFT_LIB=%CSM_SWIFT_RESOURCES%\windows\x86_64"
set "CSM_VC=%CSM_TOOLS%\MSVC"
set "CSM_WINDOWS_SDK=%CSM_TOOLS%\WindowsSDK"
set "CSM_KERNEL_HEADERS=%CSM_WINDOWS_SDK%\Common\c\Include\10.0.26100.0"
set "CSM_KERNEL_LIB=%CSM_WINDOWS_SDK%\x64\c"
set "CSM_SDK_BIN=%CSM_WINDOWS_SDK%\Common\c\bin\10.0.26100.0\x64"
set "CSM_PUBLISH=%CSM_WORK%\publish-%RANDOM%-%RANDOM%"
set "CSM_OBJECTS=%CSM_WORK%\objects"
set "CSM_CACHE=%CSM_WORK%\clang-cache"
set "CSM_APP=%CSM_PROJECT%\Windows\App\CodexSessionManager.csproj"

for %%D in ("%CSM_WORK%\temp" "%CSM_WORK%\profile" "%CSM_OBJECTS%" "%CSM_CACHE%" "%CSM_PUBLISH%") do (
    if not exist "%%~D" mkdir "%%~D" || exit /b 1
)

set "PATH=%CSM_SWIFT_BIN%;%CSM_SWIFT%\Runtime;%CSM_VC%\bin\Hostx64\x64;%CSM_DOTNET%;%SystemRoot%\System32;%SystemRoot%"
set "TEMP=%CSM_WORK%\temp"
set "TMP=%TEMP%"
set "SDKROOT=%CSM_SWIFT_SDK%"
set "VCToolsInstallDir=%CSM_VC%\"
set "INCLUDE=%CSM_VC%\include;%CSM_KERNEL_HEADERS%\ucrt;%CSM_KERNEL_HEADERS%\shared;%CSM_KERNEL_HEADERS%\um;%CSM_KERNEL_HEADERS%\winrt;%CSM_KERNEL_HEADERS%\cppwinrt"
set "LIB=%CSM_VC%\lib\x64;%CSM_KERNEL_LIB%\ucrt\x64;%CSM_KERNEL_LIB%\um\x64"
set "LIBPATH=%LIB%"
set "CLANG_MODULE_CACHE_PATH=%CSM_CACHE%"
set "SWIFTPM_MODULECACHE_OVERRIDE=%CSM_CACHE%"
set "USERPROFILE=%CSM_WORK%\profile"
set "APPDATA=%USERPROFILE%\Roaming"
set "LOCALAPPDATA=%USERPROFILE%\Local"
set "DOTNET_ROOT=%CSM_DOTNET%"
set "DOTNET_CLI_HOME=%USERPROFILE%"
set "DOTNET_CLI_TELEMETRY_OPTOUT=1"
set "DOTNET_GENERATE_ASPNET_CERTIFICATE=false"
set "DOTNET_NOLOGO=1"
set "DOTNET_ADD_GLOBAL_TOOLS_TO_PATH=0"
set "DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE=true"
set "DOTNET_CLI_USE_MSBUILD_SERVER=0"
set "MSBUILDDISABLENODERESUSE=1"
set "NUGET_PACKAGES=%CSM_WORK%\packages"
set "NUGET_HTTP_CACHE_PATH=%CSM_WORK%\nuget-http"
set "NUGET_PLUGINS_CACHE_PATH=%CSM_WORK%\nuget-plugins"
set "CSM_NUGET_SOURCE=https://api.nuget.org/v3/index.json"
set "CSM_NUGET_FALLBACK="
if exist "%CSM_TOOLS%\NuGetPackages\." (
    set "CSM_NUGET_SOURCE=%CSM_TOOLS%\NuGetPackages"
    set "CSM_NUGET_FALLBACK=%CSM_TOOLS%\NuGetPackages"
)

set "CSM_CORE_INPUTS="
set "CSM_HOST_INPUTS="
for %%F in ("%CSM_PROJECT%\Core\Sources\SessionCore\*.swift") do call :coreFile "%%~fF"
for %%F in ("%CSM_PROJECT%\Windows\SessionCoreHost\Sources\SessionCoreHost\*.swift") do call :hostFile "%%~fF"
set "CSM_FLAGS=-frontend -target x86_64-unknown-windows-msvc -swift-version 6 -sdk "%CSM_SWIFT_SDK%" -resource-dir "%CSM_SWIFT_RESOURCES%" -module-cache-path "%CSM_CACHE%" -Xcc "-fmodules-cache-path=%CSM_CACHE%" -parse-as-library"
set "CSM_INCLUDES=-Xcc -isystem -Xcc "%CSM_VC%\include" -Xcc -isystem -Xcc "%CSM_KERNEL_HEADERS%\ucrt" -Xcc -isystem -Xcc "%CSM_KERNEL_HEADERS%\shared" -Xcc -isystem -Xcc "%CSM_KERNEL_HEADERS%\um" -Xcc -isystem -Xcc "%CSM_KERNEL_HEADERS%\winrt""

pushd "%CSM_WORK%" || exit /b 1
"%CSM_SWIFT_BIN%\swift-frontend.exe" %CSM_FLAGS% %CSM_INCLUDES% -static -module-name SessionCore -emit-module -emit-module-path "%CSM_OBJECTS%\SessionCore.swiftmodule" %CSM_CORE_INPUTS% || goto failed
"%CSM_SWIFT_BIN%\swift-frontend.exe" %CSM_FLAGS% %CSM_INCLUDES% -static -module-name SessionCore -emit-object -O -o "%CSM_OBJECTS%\SessionCore.obj" %CSM_CORE_INPUTS% || goto failed
"%CSM_SWIFT_BIN%\swift-frontend.exe" %CSM_FLAGS% %CSM_INCLUDES% -module-name SessionCoreHost -I "%CSM_OBJECTS%" -I "%CSM_PROJECT%\Windows\SessionCoreHost\Sources\WindowsProcessSupport" -emit-object -O -o "%CSM_OBJECTS%\SessionCoreHost.obj" %CSM_HOST_INPUTS% || goto failed
"%CSM_SWIFT_BIN%\lld-link.exe" /nologo /subsystem:console /out:"%CSM_PUBLISH%\SessionCoreHost.exe" /defaultlib:msvcrt /defaultlib:oldnames /defaultlib:bcrypt /defaultlib:advapi32 ^
    /libpath:"%CSM_SWIFT_LIB%" /libpath:"%CSM_VC%\lib\x64" /libpath:"%CSM_KERNEL_LIB%\ucrt\x64" /libpath:"%CSM_KERNEL_LIB%\um\x64" ^
    "%CSM_OBJECTS%\SessionCore.obj" "%CSM_OBJECTS%\SessionCoreHost.obj" "%CSM_SWIFT_LIB%\swiftrt.obj" || goto failed
"%CSM_SDK_BIN%\mt.exe" -nologo -manifest "%CSM_PROJECT%\Windows\App\app.manifest" -outputresource:"%CSM_PUBLISH%\SessionCoreHost.exe;#1" || goto failed
xcopy "%CSM_SWIFT%\Runtime\*.dll" "%CSM_PUBLISH%\" /Y /I /Q || goto failed

"%CSM_DOTNET%\dotnet.exe" restore "%CSM_APP%" --source "%CSM_NUGET_SOURCE%" "-p:RestoreFallbackFolders=%CSM_NUGET_FALLBACK%" -p:NuGetAudit=false -p:Platform=x64 -p:BaseIntermediateOutputPath="%CSM_WORK%\app-obj/" || goto failed
"%CSM_DOTNET%\dotnet.exe" publish "%CSM_APP%" --no-restore -c Release -r win-x64 -o "%CSM_PUBLISH%" -p:Platform=x64 -p:UseSharedCompilation=false -p:BaseIntermediateOutputPath="%CSM_WORK%\app-obj/" || goto failed
for %%D in ("%CSM_OUTPUT%") do if not exist "%%~dpD" mkdir "%%~dpD" || goto failed
call :publish || goto failed
popd
echo %CSM_OUTPUT%
exit /b 0

:failed
popd
exit /b 1

:publish
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -Command ^
    "$ErrorActionPreference = 'Stop'; $output = $env:CSM_OUTPUT; $candidate = $env:CSM_PUBLISH;" ^
    "if (-not (Test-Path -LiteralPath $output)) { [IO.Directory]::Move($candidate, $output); exit 0 };" ^
    "$separator = [IO.Path]::DirectorySeparatorChar; if ($candidate.StartsWith($output.TrimEnd($separator) + $separator, [StringComparison]::OrdinalIgnoreCase)) { throw 'Keep the build directory separate from the release directory.' };" ^
    "$existing = Get-Item -LiteralPath $output -Force;" ^
    "if (-not $existing.PSIsContainer -or ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'The release path must be a regular directory.' };" ^
    "foreach ($name in 'CodexSessionManager.exe','CodexSessionManager.dll','SessionCoreHost.exe') { if (-not [IO.File]::Exists((Join-Path $output $name))) { throw 'The output is not a CodeX Session Manager release.' } };" ^
    "$running = Get-Process CodexSessionManager,SessionCoreHost -ErrorAction SilentlyContinue | Where-Object { $_.Path -and [IO.Path]::GetDirectoryName($_.Path) -ieq $output };" ^
    "if ($running) { throw 'Exit CodeX Session Manager before replacing this release.' };" ^
    "$data = Join-Path $output 'Data'; $hasData = Test-Path -LiteralPath $data;" ^
    "if ($hasData) { $item = Get-Item -LiteralPath $data -Force; if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Release Data must be a regular directory.' } };" ^
    "$backup = $output + '.previous-' + [Guid]::NewGuid().ToString('N'); $oldData = Join-Path $backup 'Data'; $candidateData = Join-Path $candidate 'Data';" ^
    "[IO.Directory]::Move($output, $backup); $dataMoved = $false;" ^
    "try { if ($hasData) { [IO.Directory]::Move($oldData, $candidateData); $dataMoved = $true }; [IO.Directory]::Move($candidate, $output) }" ^
    "catch { if ($dataMoved) { [IO.Directory]::Move($candidateData, $oldData) }; [IO.Directory]::Move($backup, $output); throw };" ^
    "Remove-Item -LiteralPath $backup -Recurse -Force"
exit /b %errorlevel%

:coreFile
set "CSM_CORE_INPUTS=%CSM_CORE_INPUTS% "%~f1""
exit /b 0

:hostFile
set "CSM_HOST_INPUTS=%CSM_HOST_INPUTS% "%~f1""
exit /b 0
