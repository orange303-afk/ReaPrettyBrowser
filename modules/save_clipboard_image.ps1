param(
  [Parameter(Mandatory = $true)][string]$OutPath
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$image = $null
for ($attempt = 0; $attempt -lt 4 -and $null -eq $image; $attempt++) {
  try {
    $image = [System.Windows.Forms.Clipboard]::GetImage()
  } catch {
    Start-Sleep -Milliseconds 120
  }
}

if ($null -eq $image) {
  Write-Output "NO_IMAGE"
  exit 0
}

try {
  $dir = [System.IO.Path]::GetDirectoryName($OutPath)
  if ($dir -and $dir.Length -gt 0) {
    [System.IO.Directory]::CreateDirectory($dir) | Out-Null
  }
  $image.Save($OutPath, [System.Drawing.Imaging.ImageFormat]::Png)
} finally {
  $image.Dispose()
}

if (Test-Path -LiteralPath $OutPath) {
  Write-Output "SUCCESS"
} else {
  Write-Output "NO_IMAGE"
}
