# create User Iranserver or Change Password iranserver and Add all privilages ☝🏻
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
    # --- Check for existing local user and remove if present ---
    $existing = Get-LocalUser -Name $userName -ErrorAction SilentlyContinue
    if ($null -ne $existing) {
        Write-Host "User '$userName' exists. Removing..."
        Remove-LocalUser -Name $userName -ErrorAction Stop
        Write-Host "User removed."
    }

    # --- Create new local user ---
    New-LocalUser -Name $userName -Password $securePassword -FullName "Iran Server Admin" -Description "Admin account created for security" -ErrorAction Stop
    Write-Host "User '$userName' created."

    # --- Add user to Administrators group ---
    Add-LocalGroupMember -Group "Administrators" -Member $userName -ErrorAction Stop
    Write-Host "User '$userName' added to Administrators group."

    # --- Output generated password ---
    Write-Host "Generated password for '$userName': $passwordPlain"
}
catch {
    Write-Error "An error occurred: $_"
}



