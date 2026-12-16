# windows-images

Windows base images for QEMU/KVM, installed unattended with Nix
([nix-windows-in-qemu](https://github.com/aleclearmind/nix-windows-in-qemu)),
built in GitHub Actions and pushed to the binary cache at
`https://cache.neels.dev:60719/cache`. Projects take a base from here and
build their own layers on top: the Windows install (12-40 minutes, plus the
ISO downloads) is built once and
substituted everywhere, and a change to a layer rebuilds only that layer.

## Outputs

| package | Windows | boot |
| --- | --- | --- |
| `windows-10-ltsc-2021` | 10 Enterprise LTSC 2021 (19044) | BIOS (MBR) |
| `windows-11-23h2` | 11 Enterprise 23H2 evaluation (22631) | BIOS (MBR) |
| `windows-11-24h2` | 11 Enterprise 24H2 evaluation (26100) | UEFI |
| `windows-11-25h2` | 11 Enterprise 25H2 evaluation (26200) | UEFI |

Each is `$out/share/vm/image.qcow2` (compressed, standalone). The UEFI ones
also have `share/vm/efi/OVMF_{CODE,VARS}.fd` and an `OVMF_VARS.fd` link next
to the image.

`lib.x86_64-linux` has `mkLayer`, `mkBase` (a base with other settings, which
the cache won't have) and `upstreamDefaults` (upstream's installers:
`spiceCertificate`, `spiceGuest`, ...).

## What a base has

- Windows, the VirtIO drivers (storage, network, balloon, serial, vsock)
  and Red Hat's driver signing certificate.
- One local administrator, `admin` (password `admin`), logged on
  automatically. Computer name `WINDOWS`, time zone UTC.
- Windows Defender and Windows Update as Windows ships them.
- A 100 GiB sparse disk.
- The stage hook: a scheduled task, `windows-images-stage`, that runs as
  SYSTEM at every boot and runs `stage.cmd` from the first CD drive (D..I)
  that has one. This is what `mkLayer` uses.

All the fixes to upstream that the consumers needed are applied here once,
at evaluation time (`nix/upstream.nix`): no install summary over SMB, no
timing wrapper that hangs the build, a 90-minute limit on the install (Setup
occasionally stalls; CI then retries once), the vsock driver, the consumer-features
policy and Store auto-download set offline and with `/f`, the Windows 10
LTSC systems file, the 23H2 ISO from archive.org.

Every ISO is fetched from the public bucket `https://s3.neels.dev/isos/`
first and from its original source if that fails (same file and hash, so
the same store path). The bucket is filled by hand: download each ISO,
check its sha256 against the hash in the Nix files, upload it under its
original file name.

### Users, and why the base has a neutral one

Setup has to create a user, and the consumers want different ones (homelab's
images have `john`; malbox's analysis guests a believable office user). So
that every consumer can share one cached base, the base's user is a neutral
`admin`, and a layer creates the user it wants:

```
net user jsmith "sunset419!" /add
net localgroup Administrators jsmith /add
reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultUserName /d jsmith /f
reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword /d "sunset419!" /f
reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v AutoAdminLogon /d 1 /f
net user admin /active:no
```

(Disable `admin` rather than delete it while it may be logged on; a later
layer, or sysprep, can remove it.) Computer name and time zone are the same:
set them in a layer (`tzutil /s ...`, or offline in `ComputerName` keys), or
let sysprep's answer file do it.

The same goes for Defender and Windows Update: the base keeps them as
Windows ships them, and a layer that needs them off turns them off with
`offlineRegistry` (below), before Windows boots, which a running Windows
with Tamper Protection wouldn't allow.

## Using it

```nix
{
  inputs.windows-images.url = "github:neelsani/windows-images";
  # Don't add `inputs.windows-images.inputs.nixpkgs.follows`: the bases'
  # derivations would change and miss the cache.

  outputs = { windows-images, ... }:
    let
      wi = windows-images.lib.x86_64-linux;
      base = windows-images.packages.x86_64-linux.windows-11-23h2;
    in {
      packages.x86_64-linux.my-image = wi.mkLayer {
        name = "my-image";
        inherit base;
        final = true;
        payloads."setup.ps1" = ./setup.ps1;
        script = ''
          powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1"
        '';
      };
    };
}
```

The builder needs the cache and KVM:

```
extra-substituters = https://cache.neels.dev:60719/cache
extra-trusted-public-keys = cache:gPWG/yLV3TYrvLf/ddKrxij701cFEM2I9dGNltbB7U4=
system-features = kvm ...
```

## mkLayer

```nix
mkLayer {
  name;                 # derivation name, and the stage log's
  base;                 # a base or another (non-final) layer
  script;               # stage.cmd, one command per line
  payloads ? { };       # { "name-on-the-cd" = file or directory; }; the
                        # script finds them at %~dp0
  offlineRegistry ? { };# { SYSTEM = "..."; SOFTWARE = "..."; } .reg bodies,
                        # merged before boot (keys as
                        # HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\...)
  memory ? 4096; cpus ? 2; timeoutMinutes ? 30;
  final ? false;        # remove the stage hook and the stage logs
  expectedFiles ? { };  # { "ProgramData\\x\\y.exe" = host file; }, checked
                        # byte for byte in the finished image
}
```

The layer boots its input once (as a copy-on-write overlay) with a CD
carrying `stage.cmd` and the payloads. Every step is traced to the serial
port, which the build log shows as it happens. A step that exits with
anything but 0 or 3010 fails the build, as does a guest that never finishes
its script. The result is a standalone, compressed qcow2 with the trace
(`share/vm/stage-<name>.trace`).

Chain layers by passing one as the next one's `base`; only the last one is
`final`. To end with sysprep (instances get their own SID and name), run it
in the final layer with `/quit` and let the stage shut down:

```
C:\Windows\System32\Sysprep\sysprep.exe /generalize /oobe /quit /quiet /unattend:%~dp0firstboot.xml
```

Disabling Defender offline, as an example of `offlineRegistry`:

```nix
offlineRegistry.SYSTEM = ''
  [HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\WinDefend]
  "Start"=dword:00000004
  [HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\WdFilter]
  "Start"=dword:00000004
'';
```

## CI

`.github/workflows/build.yml`, on every push to `main` (and by hand):

- **eval**: `nix fmt --ci`, and every package and check evaluates.
- **base** (one job per base): builds it with KVM on GitHub's runner, `/nix`
  on the runner's larger `/mnt` disk, and pushes it to the cache with the
  `ATTIC_TOKEN` secret. A base already in the cache is substituted, not
  rebuilt.
- **layer**: `checks.x86_64-linux.layer`, a final layer on the Windows 10
  base: a payload copied, an offline registry value read back in the guest,
  the copied file checked in the image.

Pull requests build but don't push.

## Changing a base

Anything in `nix/upstream.nix` or `nix/base.nix`, the pinned nixpkgs or
nix-windows-in-qemu changes every base's derivation: every consumer rebuilds
its layers after CI has pushed the new bases. Keep those changes rare and
batch them.
