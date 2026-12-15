# mkBase: an unattended Windows install (nix-windows-in-qemu, with the
# fixes in upstream.nix) that layers can build on.
#
# What a base has:
#   - Windows, its VirtIO drivers (storage, network, balloon, serial, vsock)
#     and Red Hat's driver signing certificate.
#   - One local administrator, `account` (default "admin"), logged on
#     automatically. Layers run as SYSTEM and don't need it; a layer that
#     wants its own user creates it (see README, "Users").
#   - The stage hook: a scheduled task (SYSTEM, at every boot) that runs
#     `stage.cmd` from the first CD drive (D..I) that has one. mkLayer boots
#     the image with a CD carrying that script; a layer built with
#     `final = true` removes the task and its runner.
#   - Windows Defender and Windows Update as Windows ships them (a layer can
#     turn them off, offline, with mkLayer's `offlineRegistry`).
#   - Time zone UTC, a 100 GiB sparse disk (over the 80 GiB that sandbox
#     checks probe for), BIOS boot (MBR) for 10 and 11 23H2, UEFI for 11
#     24H2/25H2 (as upstream installs them).
#
# The output: $out/share/vm/image.qcow2 (compressed), and for UEFI bases
# $out/share/vm/efi/OVMF_{CODE,VARS}.fd plus an OVMF_VARS.fd link next to the
# image, the way mkLayer reads them.
{ pkgs, upstream }:

{
  osVersion,
  account ? "admin",
  password ? "admin",
  computerName ? "WINDOWS",
  timeZone ? "UTC",
  diskSize ? 102400, # MiB
  cpus ? 4,
  memory ? 4096,
}:

let
  # The stage hook. Registered with PowerShell, not schtasks: schtasks gives
  # the boot trigger a StartBoundary of "now" (the build VM's clock), and a
  # boot whose clock is earlier never fires it. StartBoundary is pinned to
  # 2020 instead.
  stageHook = {
    installer = {
      priority = 10; # after the certificate
      name = "windows-images-stage-hook.marker";
      package = pkgs.writeText "windows-images-stage-hook.marker" "only the ps1 handler runs";
      ps1 = _installerPath: ''
        $runner = "C:\Windows\System32\windows-images-stage.cmd"
        Set-Content -Path $runner -Encoding ASCII -Value @'
        @echo off
        for %%d in (D E F G H I) do @if exist %%d:\stage.cmd (%%d:\stage.cmd & exit /b)
        '@
        $trig = New-ScheduledTaskTrigger -AtStartup
        $trig.Delay = "PT0S"
        $trig.StartBoundary = "2020-01-01T00:00:00"
        $act = New-ScheduledTaskAction -Execute $runner
        $prin = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest
        $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Hours 72) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName "windows-images-stage" -Trigger $trig -Action $act -Principal $prin -Settings $set -Force | Out-Null
      '';
    };
    operatingSystem.minimumVersion = "10";
  };

  install =
    (upstream.mkWindowsImage {
      name = "windows-images-${osVersion}";
      version = osVersion;
      inherit
        cpus
        memory
        diskSize
        timeZone
        computerName
        password
        ;
      username = account;
      disableWindowsUpdate = false;
      disableWindowsDefender = false;
      zeroOutFreeSpace = false;
      # Upstream's compress step has the same timing-wrapper race as the
      # install; the image is compressed below instead.
      compressDiskImage = false;
      recordInstallation = false;
      # Upstream's checks expect its own preinstall list.
      testInstallation = false;
      runNgen = false;
      preinstall = [
        upstream.defaults.spiceCertificate
        stageHook
      ];
    }).overrideAttrs
      (old: {
        # Setup runs in QEMU with accel=kvm. (Not big-parallel: the VM has a
        # fixed size whatever the builder has.)
        requiredSystemFeatures = [ "kvm" ];
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.unzip ];
      });
in
pkgs.runCommand "windows-images-base-${osVersion}"
  {
    nativeBuildInputs = [ pkgs.qemu-utils ];
    passthru = {
      inherit
        install
        osVersion
        account
        password
        ;
    };
  }
  ''
    mkdir -p $out/share/vm
    qemu-img convert -c -O qcow2 ${install}/share/vm/image.qcow2 $out/share/vm/image.qcow2
    if [ -d ${install}/share/vm/efi ]; then
      cp -r --no-preserve=mode ${install}/share/vm/efi $out/share/vm/efi
      ln -s efi/OVMF_VARS.fd $out/share/vm/OVMF_VARS.fd
    fi
    qemu-img info $out/share/vm/image.qcow2
  ''
