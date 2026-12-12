[CmdletBinding()]
param(
    [string]$ClassPath = $env:PRISM_CLASSPATH,
    [switch]$Standalone
)

$ErrorActionPreference = "Stop"
if ([string]::IsNullOrWhiteSpace($ClassPath)) {
    throw "Pass -ClassPath or set PRISM_CLASSPATH to the named 26.3 runtime classpath. The full client also needs patched mc-dlss and Streamline."
}
if ($ClassPath -match '["\r\n]') {
    throw "Use a semicolon-separated classpath without embedded quotes or newlines."
}

$build = Join-Path $PSScriptRoot "build"
$work = Join-Path $build ([guid]::NewGuid().ToString("N"))
$classes = Join-Path $work "classes"
$artifact = if ($Standalone) { "prismbounce-native-standalone.jar" } else { "prismbounce-native.jar" }
$temporaryJar = Join-Path $work $artifact
$destination = Join-Path $build $artifact
$resources = Join-Path $PSScriptRoot "resources"

# Resolve relative host classpath entries in the caller's working directory.
# An argument file also avoids the Windows command length limit on large packs.
New-Item -ItemType Directory -Path $classes -Force | Out-Null
try {
    if ($Standalone) {
        $profile = Join-Path $PSScriptRoot "standalone"
        $exclude = Get-Content -LiteralPath (Join-Path $profile "exclude.txt")
        $assets = @("-C", $profile, "fabric.mod.json", "-C", $resources, "prism-primary.mixins.json",
            "-C", $resources, "prism-primary.comp", "-C", $resources, "transport", "-C", $resources, "sharc")
    } else {
        $exclude = @()
        $assets = @("-C", $resources, ".")
    }
    $sources = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot "src") -Filter "*.java" -File |
        Where-Object { $exclude -notcontains $_.Name } | Sort-Object -Property Name | Select-Object -ExpandProperty FullName)
    $sources += Join-Path $PSScriptRoot "..\native-emission\vulkan\NativeEmissionSceneBuffer.java"
    $arguments = @("--release", "25", "-proc:none", "-encoding", "UTF-8", "-cp", $ClassPath, "-d", $classes) + $sources
    $lines = foreach ($item in $arguments) {
        '"' + $item.Replace('\', '/') + '"'
    }
    $argFile = Join-Path $work "javac.args"
    [System.IO.File]::WriteAllLines($argFile, [string[]]$lines, [System.Text.UTF8Encoding]::new($false))
    & javac "@$argFile"
    if ($LASTEXITCODE -ne 0) { throw "javac failed with exit code $LASTEXITCODE" }
    & jar --create --file $temporaryJar -C $classes . @assets
    if ($LASTEXITCODE -ne 0) { throw "jar failed with exit code $LASTEXITCODE" }
    Move-Item -LiteralPath $temporaryJar -Destination $destination -Force
    Write-Output $destination
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
