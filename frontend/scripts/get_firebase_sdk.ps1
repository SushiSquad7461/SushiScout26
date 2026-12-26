# Gets the parts of the Firebase C++ SDK that the Windows build links.
#
# Without this script, firebase_core extracts the whole SDK for each clean
# build: 7 GB, for every compiler runtime and for x86. The app links three
# libraries of one variant.
#
# Run it from `frontend/`, after `flutter pub get`. Then set FIREBASE_CPP_SDK_DIR
# to the folder that it prints. firebase_core compares the version in that folder
# with the version that it needs. If they differ, it downloads the whole SDK
# itself, so a mistake here makes a build slow, not wrong.
param(
  [Parameter(Mandatory)][ValidateSet('Debug', 'Release')][string]$Configuration,
  [Parameter(Mandatory)][string]$Destination
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

# If a new Firebase plugin fails to link, add its library here.
$libraries = 'firebase_app', 'firebase_auth', 'firebase_firestore'

$plugin = 'windows/flutter/ephemeral/.plugin_symlinks/firebase_core/windows/CMakeLists.txt'
if ((Get-Content $plugin -Raw) -notmatch 'set\(FIREBASE_SDK_VERSION "([0-9.]+)"\)') {
  throw "No SDK version in $plugin."
}
$version = $Matches[1]

New-Item -ItemType Directory -Force $Destination | Out-Null
$Destination = (Resolve-Path $Destination).Path
$zip = Join-Path $Destination 'sdk.zip'
curl.exe -fsSL --retry 3 -o $zip "https://dl.google.com/firebase/sdk/cpp/firebase_cpp_sdk_windows_$version.zip"

$root = 'firebase_cpp_sdk_windows'
$wanted = '^{0}/(CMakeLists\.txt|include/.*[^/]|libs/windows/VS2019/MD/x64/{1}/({2})\.lib)$' -f
  $root, $Configuration, ($libraries -join '|')

Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($zip)
try {
  foreach ($entry in $archive.Entries) {
    if ($entry.FullName -notmatch $wanted) { continue }
    $file = Join-Path $Destination $entry.FullName
    New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
    [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $file, $true)
  }
} finally {
  $archive.Dispose()
}
Remove-Item $zip

$sdk = Join-Path $Destination $root
foreach ($library in $libraries) {
  if (-not (Test-Path "$sdk/libs/windows/VS2019/MD/x64/$Configuration/$library.lib")) {
    throw "Firebase C++ SDK $version has no $library.lib for $Configuration."
  }
}

# The CMake files of the plugins need forward slashes.
Write-Output $sdk.Replace('\', '/')
