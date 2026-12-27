# SPDX-License-Identifier: GPL-2.0-or-later
param([ValidateSet("classic","free","live")] [string]$Mode="classic",[ValidateSet("enhanced","rt")] [string]$Preset="rt")
$ErrorActionPreference='Stop'
if(![IO.Path]::IsPathFullyQualified([string]$env:QUADRAY_RUNS)){throw 'Set QUADRAY_RUNS'}
Add-Type -AssemblyName System.Drawing
$dir=Get-ChildItem -LiteralPath (Join-Path $env:QUADRAY_RUNS "$Mode-native") -Directory -Filter 'arena-*' | Where-Object {
    (Test-Path "$($_.FullName)\complete") -and (Test-Path "$($_.FullName)\off.png") -and (Test-Path "$($_.FullName)\shadow.png") -eq ($Preset -eq 'rt')
} | Sort-Object CreationTime -Descending | Select-Object -First 1
if(!$dir){throw 'No complete capture for this preset'}
function Read-LocalImage([string]$filename){
    $im=[Drawing.Bitmap]::new((Join-Path $dir.FullName $filename))
    try {
        if($im.Width -ne 960 -or $im.Height -ne 540){throw 'Window size mismatch'}
        $lock=$im.LockBits([Drawing.Rectangle]::new(0,0,960,540),[Drawing.Imaging.ImageLockMode]::ReadOnly,[Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try{
            if($lock.Stride -ne (960*4)){throw 'Invalid stride'}
            $bytes=[byte[]]::new(960*540*4)
            [Runtime.InteropServices.Marshal]::Copy($lock.Scan0,$bytes,0,$bytes.Length)
            return ,$bytes
        }finally{$im.UnlockBits($lock)}
    }finally{$im.Dispose()}
}
$a=Read-LocalImage 'on.png'
$b=Read-LocalImage 'off.png'
if($Preset -eq 'rt'){$mask=Read-LocalImage 'shadow.png'}
$z=[IO.File]::ReadAllBytes((Join-Path $dir.FullName 'depth.raw'))
$c=[IO.File]::ReadAllBytes((Join-Path $dir.FullName 'source.raw'))
if($c.Length -ne $a.Length -or $z.Length -ne $a.Length){throw 'capture mismatch'}
$n=0;$bad=0;$excluded=0;$affected=0;$max=0;$hits=0;$sourceDelta=0;$bias=0
for($y=0;$y -lt 540;$y++){
    $i=$y*3840
    $j=$y*3840
    for($x=0;$x -lt 960;$x++){
        $omit=[BitConverter]::ToSingle($z,$j) -eq 0
        if($omit){
            $excluded++
            if($a[$i] -ne $c[$j+2] -or $a[$i+1] -ne $c[$j+1] -or $a[$i+2] -ne $c[$j]){$sourceDelta++}
        }
        if($mask -and $mask[$j]){$hits++}
        if($a[$i] -ne $b[$i] -or $a[$i+1] -ne $b[$i+1] -or $a[$i+2] -ne $b[$i+2]){
            $n++
            if($omit){$bad++}
            if($mask -and !$mask[$j]){$affected++}
            $bias+=[int]$b[$i+1]-[int]$a[$i+1]
            $max=[Math]::Max([int]$max,[Math]::Abs([int]$b[$i+1]-[int]$a[$i+1]))
        }
        $i+=4;$j+=4
    }
}
"preset $Preset changed $n excluded $excluded excludedChanged $bad excludedSourceDelta $sourceDelta shadowHits $hits outsideMask $affected maxGreenDelta $max signedGreenSum $bias"
if(!$n -or !$excluded -or $bad -or $sourceDelta -or $affected -or ($mask -and (!$hits -or $bias -le 0))){throw 'Image comparison failed'}
