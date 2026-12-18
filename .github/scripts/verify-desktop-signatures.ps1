param(
    [Parameter(Mandatory)][string] $Directory,
    [Parameter(Mandatory)][string] $HostFile
)

$ErrorActionPreference = 'Stop'
foreach ($name in $HostFile, 'logseq-db-worker.exe') {
    $signature = Get-AuthenticodeSignature -LiteralPath (Join-Path $Directory $name)
    if ($signature.Status -ne 'Valid' -or !$signature.TimeStamperCertificate) {
        throw "Missing or invalid timestamped signature on $name ($($signature.Status))"
    }
    $publisher = $signature.SignerCertificate.GetNameInfo(
        [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
    if ($publisher -ne 'Logseq, Inc.') { throw "Unexpected publisher on $name" }
    Write-Output "Verified $name signed by $publisher"
}
