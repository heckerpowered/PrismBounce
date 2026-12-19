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

if (!$env:KOTLIN_HOME) { throw "Set KOTLIN_HOME to a Kotlin compiler distribution with JVM 25 support." }
$compiler = Join-Path $env:KOTLIN_HOME "bin/kotlinc.bat"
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
    $arguments = @("-jvm-target", "25", "-Xno-param-assertions", "-Xno-call-assertions", "-cp", $ClassPath, "-d", $temporaryJar)
    if ($Standalone) {
        $arguments += @("-include-runtime", "-no-reflect")
        $profile = Join-Path $PSScriptRoot "standalone"
        $exclude = Get-Content -LiteralPath (Join-Path $profile "exclude.txt")
        $assets = @("-C", $profile, "fabric.mod.json", "-C", $resources, "prism-primary.mixins.json",
            "-C", $resources, "prism-primary.comp", "-C", $resources, "transport", "-C", $resources, "sharc",
            "-C", $env:KOTLIN_HOME, "license/LICENSE.txt", "-C", $env:KOTLIN_HOME, "license/NOTICE.txt",
            "-C", $env:KOTLIN_HOME, "license/COPYRIGHT.txt")
    } else {
        $exclude = @()
        $assets = @("-C", $resources, ".")
    }
    $sources = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot "src") -Filter "*.kt" -File |
        Where-Object { $exclude -notcontains $_.Name } | Sort-Object -Property Name | Select-Object -ExpandProperty FullName)
    $sources += Join-Path $PSScriptRoot "..\native-emission\vulkan\NativeEmissionSceneBuffer.kt"
    function Write-CompilerArguments($path, $items) {
        $lines = foreach ($item in $items) {
            '"' + $item.Replace('\', '/') + '"'
        }
        [System.IO.File]::WriteAllLines($path, [string[]]$lines, [System.Text.UTF8Encoding]::new($false))
    }

    $argFile = Join-Path $work "kotlinc.args"
    Write-CompilerArguments $argFile ($arguments + $sources)
    & $compiler "@$argFile"
    if ($LASTEXITCODE -ne 0) { throw "kotlinc failed with exit code $LASTEXITCODE" }

    $argFile = Join-Path $work "javac.args"
    Write-CompilerArguments $argFile @("--release", "25", "-proc:none", "-encoding", "UTF-8",
        "-cp", "$temporaryJar;$ClassPath", "-d", $classes,
        (Join-Path $PSScriptRoot "src/RayQueryFeatures.java"), (Join-Path $PSScriptRoot "src/SharcFeatures.java"))
    & javac "@$argFile"
    if ($LASTEXITCODE -ne 0) { throw "javac failed with exit code $LASTEXITCODE" }
    & jar --update --file $temporaryJar -C $classes . @assets
    if ($LASTEXITCODE -ne 0) { throw "jar failed with exit code $LASTEXITCODE" }
    Move-Item -LiteralPath $temporaryJar -Destination $destination -Force
    Write-Output $destination
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force
}
