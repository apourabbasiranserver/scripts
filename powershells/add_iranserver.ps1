# ==========================================================
# Script      : add_iranserver.ps1
# Description : Creates the local administrator account 'iranserver' with a
#               random password and adds it to the Administrators group. If
#               the account already exists it is kept (profile and files are
#               preserved): only its password is reset, it is enabled and it
#               is added to Administrators if it is not a member yet.
# Team        : Tech Support L3
# Author      : Ar.hosseini
# Version     : 1.1.0
# Usage       : add_iranserver.ps1
#               e.g. iex (irm https://git.greenweb.ir/tsl3/scripts/-/raw/main/powershells/add_iranserver.ps1)
# Options     : (none)
# Requires    : Administrator, Windows PowerShell 5.1 or later with the
#               Microsoft.PowerShell.LocalAccounts module
# Exit codes  : (none) errors are reported with Write-Error so that the
#               calling PowerShell session is not closed when run via iex
# Files       : none
# ==========================================================

# --- Settings ---
$userName = "iranserver"
$length = 16                # Password length
$minUpper = 1
$minLower = 1
$minDigits = 1
$minSymbols = 1

# --- Character sets ---
$upper = [char[]]"ABCDEFGHIJKLMNOPQRSTUVWXYZ"
$lower = [char[]]"abcdefghijklmnopqrstuvwxyz"
$digits = [char[]]"0123456789"
$symbols = [char[]]'@#$%^&'

# --- Generate random password ---
$pwChars = @()
$pwChars += (1..$minUpper   | ForEach-Object { $upper | Get-Random })
$pwChars += (1..$minLower   | ForEach-Object { $lower | Get-Random })
$pwChars += (1..$minDigits  | ForEach-Object { $digits | Get-Random })
$pwChars += (1..$minSymbols | ForEach-Object { $symbols | Get-Random })
$all = $upper + $lower + $digits + $symbols
$remaining = $length - $pwChars.Count
if ($remaining -gt 0) {
    $pwChars += (1..$remaining | ForEach-Object { $all | Get-Random })
}
$passwordPlain = ($pwChars | Get-Random -Count $pwChars.Count) -join ''

# --- Convert to SecureString ---
$securePassword = ConvertTo-SecureString -String $passwordPlain -AsPlainText -Force

try {
    # --- Create the user, or only reset its password if it already exists ---
    # The account is never removed: deleting it would destroy its profile and
    # SID-based permissions, and the script would fail halfway if the delete worked
    # but the re-create did not.
    $existing = Get-LocalUser -Name $userName -ErrorAction SilentlyContinue
    if ($null -ne $existing) {
        Write-Host "User '$userName' exists. Resetting password..."
        Set-LocalUser -Name $userName -Password $securePassword -ErrorAction Stop
        if (-not $existing.Enabled) {
            Enable-LocalUser -Name $userName -ErrorAction Stop
            Write-Host "User '$userName' was disabled and has been enabled."
        }
        Write-Host "Password of '$userName' changed."
    }
    else {
        New-LocalUser -Name $userName -Password $securePassword -FullName "Iran Server Admin" -Description "Admin account created for security" -ErrorAction Stop | Out-Null
        Write-Host "User '$userName' created."
    }

    # --- Add user to Administrators group (looked up by well-known SID so it
    #     also works on non-English Windows) ---
    $adminGroup = Get-LocalGroup -SID "S-1-5-32-544" -ErrorAction Stop
    $isMember = Get-LocalGroupMember -Group $adminGroup -ErrorAction Stop |
        Where-Object { $_.Name -like "*\$userName" }
    if ($null -eq $isMember) {
        Add-LocalGroupMember -Group $adminGroup -Member $userName -ErrorAction Stop
        Write-Host "User '$userName' added to the $($adminGroup.Name) group."
    }
    else {
        Write-Host "User '$userName' is already a member of the $($adminGroup.Name) group."
    }

    # --- Output generated password ---
    Write-Host "Generated password for '$userName': $passwordPlain"
}
catch {
    Write-Error "An error occurred: $_"
}
