# ==========================================================
# Script      : chage_pass.ps1
# Description : Sets a new random password on the local Administrator account
#               and prints it. Uses Set-LocalUser and falls back to 'net user'
#               when that cmdlet is not available or fails.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.0.0
# Usage       : chage_pass.ps1
#               e.g. iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/chage_pass.ps1)
# Options     : (none)
# Requires    : Administrator, Windows PowerShell 5.1 or later
# Exit codes  : (none) errors are reported with Write-Error so that the
#               calling PowerShell session is not closed when run via iex
# Files       : none
# ==========================================================

# --- Settings ---
$length = 16                # Password length (adjustable)
$minUpper = 1
$minLower = 1
$minDigits = 1
$minSymbols = 1

# --- Character sets ---
$upper = [char[]]"ABCDEFGHIJKLMNOPQRSTUVWXYZ"
$lower = [char[]]"abcdefghijklmnopqrstuvwxyz"
$digits = [char[]]"0123456789"
$symbols = [char[]]'@#$%^&'

# --- Generate mandatory parts ---
$pwChars = @()
$pwChars += (1..$minUpper   | ForEach-Object { $upper | Get-Random })
$pwChars += (1..$minLower   | ForEach-Object { $lower | Get-Random })
$pwChars += (1..$minDigits  | ForEach-Object { $digits | Get-Random })
$pwChars += (1..$minSymbols | ForEach-Object { $symbols | Get-Random })

# --- Fill the rest with random characters from all sets ---
$all = $upper + $lower + $digits + $symbols
$remaining = $length - $pwChars.Count
if ($remaining -gt 0) {
    $pwChars += (1..$remaining | ForEach-Object { $all | Get-Random })
}

# --- Shuffle and build password string ---
$passwordPlain = ($pwChars | Get-Random -Count $pwChars.Count) -join ''

# --- Attempt to set password using Set-LocalUser ---
try {
    if (Get-Command -Name Set-LocalUser -ErrorAction SilentlyContinue) {
        $secure = ConvertTo-SecureString -String $passwordPlain -AsPlainText -Force
        Set-LocalUser -Name "Administrator" -Password $secure -ErrorAction Stop
        Write-Host "Password changed for local Administrator using Set-LocalUser."
        Write-Host "New password:`n$passwordPlain"
    }
    else {
        throw "No Set-LocalUser"
    }
}
catch {
    # fallback to net user if Set-LocalUser is unavailable or fails
    try {
        net user Administrator $passwordPlain | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Host "Password changed for Administrator using net user (fallback)."
            Write-Host "New password:`n$passwordPlain"
        } else {
            throw "net user failed with exit code $LASTEXITCODE"
        }
    }
    catch {
        Write-Error "Failed to change Administrator password: $_"
    }
}





