<#
.SYNOPSIS
  Builds the Microsoft Store MSIX package of PassKeel or Keel from a published setup.exe.

  It never builds the apps: it unpacks the release's NSIS setup with 7-Zip, takes the files the
  setup would install, adds the Store assets and the manifest (msix/<product>/), and packs them
  with makeappx (Windows SDK). Used by .github/workflows/msix.yml; also runs locally:

    pwsh msix/build-msix.ps1 -Tag v2.1.0 -Setup PassKeel-2.1.0-setup.exe -OutDir out

  Identity: -IdentityName / -Publisher / -PublisherDisplayName are the Partner Center values
  (Apps and games > <app> > Product management > Product identity). Without them the package
  gets a local test identity and the name ends in -x64-test.msix (Partner Center rejects it).
  The package is unsigned: Partner Center signs Store uploads.

  Version mapping (MSIX needs a.b.c.d, each part 0-65535, and the Store needs d = 0):
    PassKeel  vX.Y.Z                -> X.Y.Z.0
    Keel      keel-MAJOR.0.BUILD.PATCH -> MAJOR.BUILD.PATCH.0
  (Chromium's MINOR is always 0; MAJOR and BUILD both grow with every Chromium release and
  PATCH grows within a BUILD, so the mapping keeps increasing.) -MsixVersion overrides it.

  Writes key=value lines to $env:GITHUB_OUTPUT when set (msix, sha256, size, test, version).
#>
param(
    [Parameter(Mandatory)] [string] $Tag,
    [Parameter(Mandatory)] [string] $Setup,
    [string] $OutDir = 'out',
    [string] $IdentityName = '',
    [string] $Publisher = '',
    [string] $PublisherDisplayName = '',
    [string] $MsixVersion = '',
    [string] $Work = ''
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
function Out-Gh([string] $k, [string] $v) { if ($env:GITHUB_OUTPUT) { Add-Content -Path $env:GITHUB_OUTPUT -Value "$k=$v" } }

# 1. Product, version.
if ($Tag -match '^v(\d+)\.(\d+)\.(\d+)$') {
    $product = 'PassKeel'; $appExe = 'passkeel.exe'; $ver = "$($Matches[1]).$($Matches[2]).$($Matches[3])"
    $mapped = "$ver.0"
    $testId = 'VanguardSystemsGroup.PassKeelTest'; $testPub = 'CN=PassKeel MSIX Test'
} elseif ($Tag -match '^keel-(\d+)\.(\d+)\.(\d+)\.(\d+)$') {
    $product = 'Keel'; $appExe = 'chrome.exe'; $ver = "$($Matches[1]).$($Matches[2]).$($Matches[3]).$($Matches[4])"
    if ($Matches[2] -ne '0' -and -not $MsixVersion) { throw "Chromium MINOR is not 0 in ${Tag}: pass -MsixVersion" }
    $mapped = "$($Matches[1]).$($Matches[3]).$($Matches[4]).0"
    $testId = 'KeelBrowser.LocalTest'; $testPub = 'CN=Keel MSIX Test (NOT TRUSTED)'
} else {
    throw "tag $Tag is neither vX.Y.Z (PassKeel) nor keel-A.B.C.D (Keel)"
}
if ($MsixVersion) { $mapped = $MsixVersion }
$parts = $mapped.Split('.')
if ($parts.Count -ne 4 -or ($parts | Where-Object { $_ -notmatch '^\d+$' -or [int64]$_ -gt 65535 })) { throw "bad MSIX version $mapped" }
if ($parts[3] -ne '0') { throw "the Store needs the last version part to be 0: $mapped" }

# 2. Identity.
if (-not $PublisherDisplayName) { $PublisherDisplayName = 'Vanguard Systems Group LLC' }
$test = -not ($IdentityName -and $Publisher)
if ($test) { $IdentityName = $testId; $Publisher = $testPub }
if ($IdentityName -notmatch '^[-.A-Za-z0-9]{3,50}$') { throw "IdentityName '$IdentityName' is not a valid package name" }
if ($Publisher -notmatch '^CN=') { throw "Publisher must be the Partner Center 'CN=...' value (got '$Publisher')" }
foreach ($v in $IdentityName, $Publisher, $PublisherDisplayName) { if ($v -match '(?i)delta1') { throw "forbidden name in identity: $v" } }

# 3. Tools.
$kits = 'C:\Program Files (x86)\Windows Kits\10\bin'
$sdk = Get-ChildItem $kits -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^10\.' -and (Test-Path (Join-Path $_.FullName 'x64\makeappx.exe')) -and (Test-Path (Join-Path $_.FullName 'x64\makepri.exe')) } |
    Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
if ($sdk) { $bin = Join-Path $sdk.FullName 'x64' }
else {
    $c = Get-Command makeappx.exe -ErrorAction SilentlyContinue
    if (-not $c) { throw "makeappx.exe not found (Windows SDK, $kits)" }
    $bin = Split-Path -Parent $c.Source
}
$makeappx = Join-Path $bin 'makeappx.exe'; $makepri = Join-Path $bin 'makepri.exe'
$sevenZip = @('C:\Program Files\7-Zip\7z.exe', (Get-Command 7z.exe -ErrorAction SilentlyContinue).Source) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
if (-not $sevenZip) { throw '7z.exe not found' }
Write-Host "[msix] $product $ver -> MSIX $mapped; makeappx $makeappx; 7-Zip $sevenZip"

# 4. Payload: what the setup installs.
if (-not $Work) { $Work = Join-Path ([IO.Path]::GetTempPath()) "msix-$product-$ver" }
if (Test-Path $Work) { Remove-Item -Recurse -Force $Work }
$x = Join-Path $Work 'setup'; $stage = Join-Path $Work 'stage'; $round = Join-Path $Work 'unpacked'
New-Item -ItemType Directory -Force $x, $stage | Out-Null
& $sevenZip x -y -bd "-o$x" (Resolve-Path $Setup).Path | Select-Object -Last 4
if ($LASTEXITCODE -ne 0) { throw "7-Zip could not unpack $Setup ($LASTEXITCODE)" }
$exe = Get-ChildItem $x -Recurse -File -Filter $appExe | Where-Object { $_.FullName -notmatch '\\\$PLUGINSDIR\\' } |
    Sort-Object { $_.FullName.Split('\').Count } | Select-Object -First 1
if (-not $exe) { throw "no $appExe in $Setup" }
$root = $exe.DirectoryName
# NSIS internals ($PLUGINSDIR, $TEMP, ...) and uninstallers are not part of the app.
Get-ChildItem $root -Force | Where-Object { $_.Name -notmatch '^\$' -and $_.Name -notmatch '(?i)^(uninstall.*\.exe|\[NSIS\]\.nsi)$' } |
    Copy-Item -Destination $stage -Recurse -Force
$bad = Get-ChildItem $stage -Recurse -File | Where-Object {
    $_.Name -match '(?i)^(updater|googleupdate.*|setup|mini_installer.*|elevation_service|elevated_tracing_service|keel-ping)\.exe$'
}
if ($bad) { throw "payload has updater/installer binaries: $($bad.Name -join ', ')" }
if ($product -eq 'PassKeel') {
    foreach ($f in 'passkeel-agent.exe') { if (-not (Test-Path (Join-Path $stage $f))) { throw "payload lacks $f" } }
    if (-not (Get-ChildItem $stage -Recurse -Filter 'keel-engine-*-win64.zip')) { throw 'payload lacks the bundled Keel engine' }
}
$fv = (Get-Item (Join-Path $stage $appExe)).VersionInfo
Write-Host "[msix] $appExe FileVersion '$($fv.FileVersion)' ProductVersion '$($fv.ProductVersion)'"
if ($product -eq 'Keel' -and $fv.ProductVersion -and $fv.ProductVersion -ne $ver) { throw "chrome.exe is $($fv.ProductVersion), tag says $ver" }
if ($product -eq 'PassKeel' -and $fv.ProductVersion -and -not $fv.ProductVersion.StartsWith($ver)) { throw "passkeel.exe is $($fv.ProductVersion), tag says $ver" }

# 5. Assets, manifest, resources.pri.
$pdir = Join-Path $here $product.ToLower()
New-Item -ItemType Directory -Force (Join-Path $stage 'Assets') | Out-Null
Copy-Item (Join-Path $pdir 'Assets\*.png') (Join-Path $stage 'Assets')
$esc = { param($s) [Security.SecurityElement]::Escape($s) }
$m = Get-Content -Raw (Join-Path $pdir 'AppxManifest.template.xml')
$m = $m.Replace('{IDENTITY_NAME}', (& $esc $IdentityName)).Replace('{PUBLISHER}', (& $esc $Publisher)).
    Replace('{PUBLISHER_DISPLAY_NAME}', (& $esc $PublisherDisplayName)).Replace('{VERSION}', $mapped)
if ($m -match '\{[A-Z_]+\}') { throw "unfilled token $($Matches[0]) in the manifest" }
$null = [xml]$m
[IO.File]::WriteAllText((Join-Path $stage 'AppxManifest.xml'), $m, [Text.UTF8Encoding]::new($false))
$cfg = Join-Path $Work 'priconfig.xml'
& $makepri createconfig /cf $cfg /dq en-US /o | Out-Null
if ($LASTEXITCODE) { throw 'makepri createconfig failed' }
# One package, one resources.pri: no per-scale resource packs.
$c = Get-Content -Raw $cfg; $c = [regex]::Replace($c, '(?s)<packaging>.*?</packaging>', ''); Set-Content -Path $cfg -Value $c
& $makepri new /pr $stage /cf $cfg /of (Join-Path $stage 'resources.pri') /mn (Join-Path $stage 'AppxManifest.xml') /o | Select-Object -Last 2
if ($LASTEXITCODE) { throw 'makepri new failed' }

# 6. Pack (makeappx validates the manifest against the schema).
New-Item -ItemType Directory -Force $OutDir | Out-Null
$name = "$product-$ver-x64$(if ($test) { '-test' }).msix"
$out = Join-Path (Resolve-Path $OutDir).Path $name
if (Test-Path $out) { Remove-Item -Force $out }
& $makeappx pack /d $stage /p $out /o /h SHA256 | Select-Object -Last 3
if ($LASTEXITCODE) { throw "makeappx pack failed ($LASTEXITCODE)" }

# 7. Round trip: unpack and compare with the staged files.
& $makeappx unpack /p $out /d $round /o | Select-Object -Last 1
if ($LASTEXITCODE) { throw "makeappx unpack failed ($LASTEXITCODE)" }
$staged = @(Get-ChildItem $stage -Recurse -File)
$meta = '^(AppxBlockMap\.xml|\[Content_Types\]\.xml|AppxSignature\.p7x|AppxMetadata\\.*)$'
$back = @(Get-ChildItem $round -Recurse -File | Where-Object { $_.FullName.Substring($round.Length + 1) -notmatch $meta })
if ($back.Count -ne $staged.Count) { throw "round trip: $($staged.Count) files staged, $($back.Count) in the package" }
foreach ($f in $appExe, 'AppxManifest.xml') {
    $a = (Get-FileHash (Join-Path $stage $f)).Hash; $b = (Get-FileHash (Join-Path $round $f)).Hash
    if ($a -ne $b) { throw "round trip: $f differs" }
}
[xml]$um = Get-Content -Raw (Join-Path $round 'AppxManifest.xml')
$id = $um.Package.Identity
if ($id.Name -ne $IdentityName -or $id.Publisher -ne $Publisher -or $id.Version -ne $mapped -or
    $um.Package.Properties.PublisherDisplayName -ne $PublisherDisplayName -or
    $um.Package.Applications.Application.Executable -ne $appExe) { throw 'round trip: manifest identity differs' }

$hash = (Get-FileHash $out -Algorithm SHA256).Hash.ToLower()
$size = (Get-Item $out).Length
Write-Host ("[msix] {0}: {1:N0} bytes, {2} files, sha256 {3}" -f $name, $size, $staged.Count, $hash)
Out-Gh msix $out; Out-Gh name $name; Out-Gh sha256 $hash; Out-Gh size $size; Out-Gh files $staged.Count
Out-Gh test ($test.ToString().ToLower()); Out-Gh version $mapped; Out-Gh product $product
Out-Gh identity $IdentityName; Out-Gh publisher $Publisher
Remove-Item -Recurse -Force $Work
