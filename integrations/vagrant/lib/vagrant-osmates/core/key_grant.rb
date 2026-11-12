require "base64"
require_relative "errors"

module VagrantPlugins
  module OSMates
    module Core
      # Puts the public half of Vagrant's key for the machine in the guest, through the guest agent.
      module KeyGrant
        KEY = %r{
          \A(?:ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(?:256|384|521))
          \x20[A-Za-z0-9+/]+={0,3}
          (?:\x20[A-Za-z0-9@._-]+)?\z
        }x.freeze

        POSIX = <<~'SH'.freeze
          set -eu
          umask 077
          dir="$HOME/.ssh"
          file="$dir/authorized_keys"
          mkdir -p "$dir"
          touch "$file"
          grep -qxF -- "$1" "$file" || printf '%s\n' "$1" >> "$file"
          chmod 700 "$dir"
          chmod 600 "$file"
          if command -v restorecon >/dev/null 2>&1; then restorecon -R "$dir" || true; fi
        SH

        # Windows' sshd reads administrators' keys from one file that only Administrators and SYSTEM may access.
        WINDOWS = <<~'PS'.freeze
          $ErrorActionPreference = 'Stop'
          $dir = Join-Path $env:ProgramData 'ssh'
          if (-not (Test-Path -LiteralPath $dir)) { throw 'OpenSSH Server is not installed in this machine.' }
          $file = Join-Path $dir 'administrators_authorized_keys'
          $lines = @()
          if (Test-Path -LiteralPath $file) { $lines = @(Get-Content -LiteralPath $file) }
          if ($lines -notcontains $key) { Add-Content -LiteralPath $file -Value $key -Encoding ascii }
          & icacls.exe $file /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
          if ($LASTEXITCODE -ne 0) { throw "icacls exited with status $LASTEXITCODE." }
        PS

        POWERSHELL = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'.freeze

        def self.program(system, public_key)
          key = public_key.to_s.strip
          raise Error, "The machine's public key is not one line of an OpenSSH key." unless KEY.match?(key)
          return ["/bin/sh", "-c", POSIX, "sh", key] unless system == "windows"
          script = "$key = '#{key}'\n#{WINDOWS}"
          [POWERSHELL, "-NoProfile", "-NonInteractive", "-EncodedCommand",
           Base64.strict_encode64(script.encode(Encoding::UTF_16LE))]
        end

        # Linux and macOS keep keys per account; Windows' file is written as LocalSystem.
        def self.as_account?(system)
          system != "windows"
        end
      end
    end
  end
end
