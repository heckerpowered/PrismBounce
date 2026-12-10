param(
    [Parameter(Mandatory=$true)][string]$Upstream,
    [Parameter(Mandatory=$true)][string]$OutFile,
    [long]$Seed = 123456789,
    [int]$X = 8192,
    [int]$Z = -2048,
    [int]$Span = 4096,
    [int]$Pitch = 16,
    [string]$Architecture = 'native',
    [string]$BuildDirectory = (Join-Path $PSScriptRoot 'build')
)
$ErrorActionPreference = 'Stop'
$src = (Resolve-Path -LiteralPath $Upstream).Path
$revision = & git -C $src rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $revision -ne 'bde7134d2883b4ff482c9a6019ca74408c26dea0') {
    throw 'Select the upstream checkout and revision specified in README.md.'
}
$output = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
if (Test-Path -LiteralPath $output) { throw "Output already exists: $output" }
if (-not ((Test-Path "$src/data/gamedata/26.3/overworld_ir.json") -and
          (Test-Path "$src/data/gamedata/26.3/overworld_terrain.json"))) {
    & "$src/oracle/regen.ps1" -Command export-ir
    if ($LASTEXITCODE -ne 0) { throw 'Worldgen IR export failed.' }
}
& cmake -S $PSScriptRoot -B $BuildDirectory -G 'Visual Studio 17 2022' -A x64 "-DMCCUDA_SOURCE=$src" "-DCMAKE_CUDA_ARCHITECTURES=$Architecture"
if ($LASTEXITCODE -ne 0) { throw 'CUDA configuration failed.' }
& cmake --build $BuildDirectory --config Release --target prism_proxy
if ($LASTEXITCODE -ne 0) { throw 'CUDA compilation failed.' }
[void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($output))
& (Join-Path $BuildDirectory 'Release/prism_proxy.exe') --field $Seed $X $Z $Span $Pitch $output
if ($LASTEXITCODE -ne 0) { throw 'CUDA field generation failed.' }
