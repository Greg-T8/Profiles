<#
.SYNOPSIS
    Export certificates and private keys that a Windows rebuild would destroy.

.DESCRIPTION
    Saves password-protected PFX files for the Hyper-V certificates that unlock
    virtual TPMs, and for personal certificates chosen by thumbprint. Without the
    Hyper-V certificates, a virtual machine that has a virtual TPM cannot start
    on the new installation. The script asks for one password and never stores
    it, so save it in a password manager.

.CONTEXT
    Workstation rebuild: backup phase, run elevated on the old installation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Export-RebuildCertificate.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Export older key types, verify keys, and keep the window open
        2026-12-24 - Initial version
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [string]$OutputPath = 'D:\RebuildBackup\Certificates',

    # Personal certificates to include; certificates.json lists thumbprints
    [string[]]$Thumbprint
)

# Stop on errors so a failed export is noticed before the wipe
$ErrorActionPreference = 'Stop'

# Hyper-V keeps the keys for virtual TPMs in this store
$GuardianStore = 'Cert:\LocalMachine\Shielded VM Local Certificates'

$Main = {
    . $Helpers

    $certificates = Get-RequestedCertificate
    $password     = Read-ConfirmedPassword
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
    $certificates | ForEach-Object { Export-KeyCertificate -Certificate $_ -Password $password }
}

$Helpers = {
    #region CERTIFICATES
    # Find, protect, and export the certificates.

    function Get-RequestedCertificate {
        # Return the Hyper-V certificates and any requested personal ones
        Get-ChildItem -Path $GuardianStore -ErrorAction Ignore | Where-Object HasPrivateKey

        # Fail on an unknown thumbprint instead of silently leaving it out
        foreach ($value in $Thumbprint) {
            Get-Item -Path "Cert:\CurrentUser\My\$value"
        }
    }

    function Read-ConfirmedPassword {
        # Ask twice, because a mistyped password makes the export useless
        $first  = Read-Host -Prompt 'Password for the PFX files' -AsSecureString
        $second = Read-Host -Prompt 'Confirm password' -AsSecureString

        # Refuse an empty or mismatched password
        $plain = $first, $second | ForEach-Object { [Net.NetworkCredential]::new('', $_).Password }
        if (-not $plain[0] -or $plain[0] -cne $plain[1]) {
            throw 'The passwords are empty or do not match. Nothing was exported.'
        }

        $first
    }

    function Export-KeyCertificate {
        # Export one certificate, then confirm that the file holds its key
        param($Certificate, [securestring]$Password)

        $path = Join-Path $OutputPath "$($Certificate.Thumbprint).pfx"

        # Report a failure for this certificate and let the others continue
        try {
            # Export-PfxCertificate rejects some older keys that .NET can export
            try {
                Export-PfxCertificate -Cert $Certificate -FilePath $path -Password $Password | Out-Null
            }
            catch [ComponentModel.Win32Exception] {
                [IO.File]::WriteAllBytes($path, $Certificate.Export('Pfx', $Password))
            }

            # Open the file without adding its key to this PC
            $saved = [Security.Cryptography.X509Certificates.X509Certificate2]::new($path, $Password, 'EphemeralKeySet')
            if (-not $saved.HasPrivateKey -or $saved.Thumbprint -ne $Certificate.Thumbprint) {
                throw 'The saved file does not hold the expected certificate and key.'
            }

            $status = 'Exported and verified'
        }
        catch {
            $status = "Failed: $($_.Exception.Message)"
        }

        [pscustomobject]@{ Status = $status; Subject = $Certificate.Subject; Path = $path }
    }
    #endregion
}

try {
    Push-Location -Path $PSScriptRoot
    & $Main | Format-List | Out-Host
}
catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    Pop-Location

    # Sudo can open a window that closes as soon as the script ends
    Read-Host -Prompt 'Press Enter to close' | Out-Null
}
