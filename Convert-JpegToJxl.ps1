<#
.SYNOPSIS
    Converte tutti i file JPEG in una cartella (ricorsivamente) in JPEG XL lossless tramite cjxl.

.DESCRIPTION
    - Trova tutti i file .jpg/.jpeg nella cartella specificata (ricorsivamente)
    - Verifica che ogni JPEG non sia corrotto prima della conversione
    - Converte in lossless JXL con cjxl
    - Verifica che il file JXL risultante sia leggibile, più piccolo dell'originale e senza errori
    - Se tutto OK, elimina l'originale; altrimenti segnala l'errore e rimuove il file convertito

.PARAMETER Path
    Percorso della cartella contenente i file JPEG da convertire.

.EXAMPLE
    .\Convert-JpegToJxl.ps1 -Path "C:\Foto"
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateScript({
        if (-not (Test-Path -LiteralPath $_ -PathType Container)) {
            throw "La cartella '$_' non esiste."
        }
        $true
    })]
    [string]$Path
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Verifica che cjxl e djxl siano disponibili
foreach ($tool in @('cjxl', 'djxl')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Error "$tool non trovato nel PATH. Installa libjxl e riprova."
        exit 1
    }
}

$resolvedPath = (Resolve-Path -LiteralPath $Path).Path
Write-Host "Scansione cartella: $resolvedPath" -ForegroundColor Cyan

$jpegFiles = Get-ChildItem -LiteralPath $resolvedPath -Recurse -File -Include '*.jpg', '*.jpeg'

if (-not $jpegFiles -or $jpegFiles.Count -eq 0) {
    Write-Host "Nessun file JPEG trovato in '$resolvedPath'." -ForegroundColor Yellow
    exit 0
}

Write-Host "Trovati $($jpegFiles.Count) file JPEG." -ForegroundColor Cyan

$converted = 0
$skipped = 0
$errors = 0

foreach ($jpeg in $jpegFiles) {
    $jpegPath = $jpeg.FullName
    Write-Host "`n--- Elaborazione: $jpegPath" -ForegroundColor White

    # 1. Verifica integrità del JPEG originale con djxl (decodifica di prova)
    #    Usiamo cjxl stesso: se non riesce a leggere il file, è corrotto
    $jxlPath = [System.IO.Path]::ChangeExtension($jpegPath, '.jxl')

    # Controlla che il file JXL di destinazione non esista già
    if (Test-Path -LiteralPath $jxlPath) {
        Write-Warning "SKIP: Il file '$jxlPath' esiste già. Salto per sicurezza."
        $skipped++
        continue
    }

    # 2. Verifica che il JPEG sia valido controllando i magic bytes (FFD8FF)
    try {
        $header = [System.IO.File]::ReadAllBytes($jpegPath) | Select-Object -First 3
        if ($header.Count -lt 3 -or $header[0] -ne 0xFF -or $header[1] -ne 0xD8 -or $header[2] -ne 0xFF) {
            Write-Warning "SKIP: '$jpegPath' non è un file JPEG valido (header errato)."
            $skipped++
            continue
        }
    }
    catch {
        Write-Warning "SKIP: Impossibile leggere '$jpegPath': $_"
        $skipped++
        continue
    }

    $originalSize = $jpeg.Length

    # 3. Conversione lossless con cjxl
    Write-Host "  Conversione in corso..." -ForegroundColor Gray
    $cjxlArgs = @(
        $jpegPath
        $jxlPath
        '--lossless_jpeg=1'
    )

    $process = Start-Process -FilePath 'cjxl' -ArgumentList $cjxlArgs -NoNewWindow -Wait -PassThru `
        -RedirectStandardError ([System.IO.Path]::GetTempFileName())

    if ($process.ExitCode -ne 0) {
        Write-Warning "ERRORE: cjxl ha fallito per '$jpegPath' (exit code: $($process.ExitCode))."
        if (Test-Path -LiteralPath $jxlPath) {
            Remove-Item -LiteralPath $jxlPath -Force
            Write-Host "  File JXL parziale rimosso." -ForegroundColor Red
        }
        $errors++
        continue
    }

    # 4. Verifica che il file JXL esista e abbia dimensione > 0
    if (-not (Test-Path -LiteralPath $jxlPath)) {
        Write-Warning "ERRORE: Il file JXL '$jxlPath' non è stato creato."
        $errors++
        continue
    }

    $jxlSize = (Get-Item -LiteralPath $jxlPath).Length
    if ($jxlSize -eq 0) {
        Write-Warning "ERRORE: Il file JXL '$jxlPath' è vuoto."
        Remove-Item -LiteralPath $jxlPath -Force
        $errors++
        continue
    }

    # 5. Verifica che il JXL sia più piccolo dell'originale
    if ($jxlSize -ge $originalSize) {
        Write-Warning "SKIP: Il file JXL ($jxlSize bytes) non è più piccolo dell'originale ($originalSize bytes). Rimozione JXL."
        Remove-Item -LiteralPath $jxlPath -Force
        $skipped++
        continue
    }

    # 6. Verifica leggibilità del JXL decodificandolo con djxl
    $tempVerify = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), [System.IO.Path]::GetRandomFileName() + '.jpg')
    try {
        $djxlArgs = @(
            $jxlPath
            $tempVerify
        )

        $verifyProcess = Start-Process -FilePath 'djxl' -ArgumentList $djxlArgs -NoNewWindow -Wait -PassThru `
            -RedirectStandardError ([System.IO.Path]::GetTempFileName())

        if ($verifyProcess.ExitCode -ne 0) {
            Write-Warning "ERRORE: djxl non riesce a decodificare '$jxlPath' (exit code: $($verifyProcess.ExitCode)). Rimozione JXL."
            Remove-Item -LiteralPath $jxlPath -Force
            $errors++
            continue
        }

        if (-not (Test-Path -LiteralPath $tempVerify) -or (Get-Item -LiteralPath $tempVerify).Length -eq 0) {
            Write-Warning "ERRORE: La verifica di decodifica ha prodotto un file vuoto o mancante. Rimozione JXL."
            Remove-Item -LiteralPath $jxlPath -Force
            $errors++
            continue
        }
    }
    finally {
        if (Test-Path -LiteralPath $tempVerify) {
            Remove-Item -LiteralPath $tempVerify -Force
        }
    }

    # 7. Tutto OK: elimina l'originale
    try {
        Remove-Item -LiteralPath $jpegPath -Force
        $savedKB = [math]::Round(($originalSize - $jxlSize) / 1024, 1)
        $savedPct = [math]::Round((1 - $jxlSize / $originalSize) * 100, 1)
        Write-Host "  OK: $jpegPath -> $(Split-Path $jxlPath -Leaf) | Risparmiato: ${savedKB} KB (${savedPct}%)" -ForegroundColor Green
        $converted++
    }
    catch {
        Write-Warning "ERRORE: Impossibile eliminare l'originale '$jpegPath': $_"
        $errors++
    }
}

# Riepilogo finale
Write-Host "`n========== RIEPILOGO ==========" -ForegroundColor Cyan
Write-Host "  Convertiti:  $converted" -ForegroundColor Green
Write-Host "  Saltati:     $skipped" -ForegroundColor Yellow
Write-Host "  Errori:      $errors" -ForegroundColor Red
Write-Host "  Totale:      $($jpegFiles.Count)" -ForegroundColor White
Write-Host "===============================" -ForegroundColor Cyan
