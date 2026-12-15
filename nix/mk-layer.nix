# mkLayer: boot a Windows image once with a CD carrying a one-shot
# `stage.cmd`, and return the changed image as a new, standalone one.
#
# The base's stage hook (base.nix) runs `stage.cmd` as SYSTEM at boot. The
# script is `script`, one command per line, each traced: the host sees every
# step on the serial port as it happens, and a step that exits with anything
# but 0 or 3010 (reboot requested) fails the build. After the last step the
# guest shuts down, and the overlay the guest wrote to is collapsed into a
# compressed, standalone qcow2.
#
# A layer built with `final = true` also removes the stage hook (the task
# and its runner) and its own logs, so the image runs nothing from a CD.
# Build further layers only on non-final ones.
#
# `offlineRegistry` edits the image's registry before it boots, so it also
# reaches what a running Windows protects (Defender's services, for one):
#   { SYSTEM = ''
#       [HKEY_LOCAL_MACHINE\SYSTEM\ControlSet001\Services\WinDefend]
#       "Start"=dword:00000004
#     ''; SOFTWARE = ''...''; }
# Each value is the body of a .reg file for that hive, its keys spelled with
# the HKEY_LOCAL_MACHINE\<HIVE> prefix (offline there is no
# CurrentControlSet: use ControlSet001).
#
# `expectedFiles` = { "<guest path, no drive, backslashes>" = host file; }
# is checked in the finished image, byte for byte.
{ pkgs, lib }:

{
  name,
  base, # derivation with share/vm/image.qcow2 (a base or another layer)
  script, # lines of stage.cmd
  payloads ? { }, # { "name-on-cd" = file or directory; } at the CD's root
  offlineRegistry ? { }, # { SYSTEM = "..."; SOFTWARE = "..."; }
  memory ? 4096, # MiB
  cpus ? 2,
  timeoutMinutes ? 30,
  final ? false,
  expectedFiles ? { },
}:

let
  log = ''C:\windows-images-stage-${name}.log'';

  teardown = lib.optionalString final ''
    schtasks /delete /tn windows-images-stage /f
    del /F /Q C:\Windows\System32\windows-images-stage.cmd
  '';

  verifyPython = pkgs.python3.withPackages (ps: [
    ps.dissect-hypervisor
    ps.dissect-volume
    ps.dissect-ntfs
  ]);
  expectedManifest = pkgs.writeText "${name}-expected-files.json" (builtins.toJSON expectedFiles);

  # Each line, traced to the log and to COM1; a failing step jumps to the end.
  tracedScript =
    let
      lines = lib.filter (l: lib.trim l != "") (lib.splitString "\n" (script + teardown));
      traceLine = i: line: ''
        >> ${log} echo [%TIME%] step=${toString i} begin
        >> \\.\COM1 echo [%TIME%] step=${toString i} begin
        ${line}
        set "stage_exit=%ERRORLEVEL%"
        >> ${log} echo [%TIME%] step=${toString i} end exit=%stage_exit%
        >> \\.\COM1 echo [%TIME%] step=${toString i} end exit=%stage_exit%
        if not "%stage_exit%"=="0" if not "%stage_exit%"=="3010" goto stageFailed
      '';
    in
    lib.concatStringsSep "\n" (lib.imap0 traceLine lines);

  stageCmd = pkgs.writeText "stage.cmd" ''
    @echo off
    > ${log} echo [%TIME%] stage.cmd entered dp0=%~dp0
    > \\.\COM1 echo [%TIME%] stage.cmd entered dp0=%~dp0
    timeout /t 3 /nobreak > NUL
    ${tracedScript}
    >> ${log} echo STAGE_DONE
    >> \\.\COM1 echo STAGE_DONE
    ${lib.optionalString final ''
      del /F /Q C:\windows-images-stage-*.log
    ''}
    shutdown /s /t 0
    exit /b 0
    :stageFailed
    >> ${log} echo STAGE_FAILED
    >> \\.\COM1 echo STAGE_FAILED
    shutdown /s /t 0
  '';

  stageIsoRoot = pkgs.runCommand "${name}-stage-root" { } ''
    mkdir -p $out
    cp ${stageCmd} $out/stage.cmd
    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (fn: src: ''
        cp -rL "${src}" "$out/${fn}"
      '') payloads
    )}
  '';

  stageIso = pkgs.runCommand "${name}-stage.iso" { nativeBuildInputs = [ pkgs.cdrtools ]; } ''
    mkisofs -quiet -J -joliet-long -R -V STAGE -o $out ${stageIsoRoot}
  '';

  regFiles = lib.mapAttrs (
    hive: body:
    pkgs.writeText "${name}-${hive}.reg" ''
      Windows Registry Editor Version 5.00

      ${body}
    ''
  ) offlineRegistry;

  applyOfflineRegistry = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (hive: reg: ''
      echo "offline registry: merging ${reg} into ${hive}"
      p=$(guestfish -a overlay.qcow2 -i case-sensitive-path /windows/system32/config/${hive})
      guestfish -a overlay.qcow2 -i download "$p" hive-${hive}
      hivexregedit --merge hive-${hive} --prefix 'HKEY_LOCAL_MACHINE\${hive}' ${reg}
      guestfish -a overlay.qcow2 -i upload hive-${hive} "$p"
    '') regFiles
  );
in
pkgs.stdenv.mkDerivation {
  inherit name;
  dontUnpack = true;

  nativeBuildInputs = [
    pkgs.qemu
    pkgs.coreutils
  ]
  ++ lib.optionals (offlineRegistry != { }) [
    pkgs.libguestfs-with-appliance
    pkgs.hivex
  ]
  ++ lib.optionals (expectedFiles != { }) [ verifyPython ];

  requiredSystemFeatures = [ "kvm" ];

  passthru = { inherit base final stageIso; };

  buildPhase = ''
    set -euo pipefail

    # A copy-on-write overlay over the input; the input stays as it is.
    qemu-img create -f qcow2 -F qcow2 -b ${base}/share/vm/image.qcow2 overlay.qcow2

    ${lib.optionalString (offlineRegistry != { }) ''
      export HOME=$TMPDIR LIBGUESTFS_BACKEND=direct
      ${applyOfflineRegistry}
    ''}

    # UEFI when the input has firmware variables (installed that way),
    # otherwise SeaBIOS for its MBR disk.
    firmware=()
    if [ -e ${base}/share/vm/OVMF_VARS.fd ]; then
      install -m 644 -D ${base}/share/vm/OVMF_VARS.fd efi/OVMF_VARS.fd
      install -m 444 -D ${base}/share/vm/efi/OVMF_CODE.fd efi/OVMF_CODE.fd
      firmware=(
        -drive if=pflash,format=raw,unit=0,readonly=on,file=efi/OVMF_CODE.fd
        -drive if=pflash,format=raw,unit=1,file=efi/OVMF_VARS.fd
      )
    fi

    # stage.cmd mirrors its trace to COM1, which goes to this file; tail it
    # so the build log shows each step as it happens.
    trace=stage.trace
    : > $trace
    tail -f $trace &
    tailpid=$!

    timeout ${toString (timeoutMinutes * 60)} \
    qemu-system-x86_64 \
      -name ${name} \
      -machine q35,hpet=off,smm=on,vmport=off,accel=kvm \
      -global kvm-pit.lost_tick_policy=discard \
      -global ICH9-LPC.disable_s3=1 \
      -cpu host,+hypervisor,+invtsc,l3-cache=on,migratable=no,hv_passthrough \
      -rtc base=localtime,clock=host,driftfix=slew \
      -smp ${toString cpus} \
      -m ${toString memory} \
      "''${firmware[@]}" \
      -netdev user,id=user.0,dns=1.1.1.1 \
      -device virtio-net-pci,netdev=user.0 \
      -drive file=overlay.qcow2,if=virtio,cache=writeback,discard=unmap,format=qcow2 \
      -drive media=cdrom,file=${stageIso} \
      -display none \
      -serial file:$trace \
      -no-reboot || { echo "layer ${name}: QEMU failed or timed out after ${toString timeoutMinutes} min" >&2; kill $tailpid; exit 1; }
    kill $tailpid 2>/dev/null || true

    if [ ! -s $trace ]; then
      echo "layer ${name}: no output on the serial port: Windows didn't boot, the CD wasn't attached, or the stage hook didn't run" >&2
      exit 1
    fi
    bad=$(grep -E 'end exit=' $trace | grep -vE 'end exit=(0|3010)[^0-9]*$' || true)
    if [ -n "$bad" ]; then
      echo "layer ${name}: a step failed:" >&2
      echo "$bad" >&2
      exit 1
    fi
    if ! grep -Fq STAGE_DONE $trace; then
      echo "layer ${name}: the guest never finished its script" >&2
      exit 1
    fi

    mkdir -p $out/share/vm
    qemu-img convert -c -O qcow2 overlay.qcow2 $out/share/vm/image.qcow2
    qemu-img check $out/share/vm/image.qcow2
    if [ -d efi ]; then
      cp -r efi $out/share/vm/efi
      chmod u+w $out/share/vm/efi/*
      ln -s efi/OVMF_VARS.fd $out/share/vm/OVMF_VARS.fd
    fi
    cp $trace $out/share/vm/stage-${name}.trace

    ${lib.optionalString (expectedFiles != { }) ''
      ${verifyPython}/bin/python3 ${./verify-image.py} \
        $out/share/vm/image.qcow2 ${expectedManifest} $out/share/vm/verification.json
    ''}
  '';

  installPhase = "true";
  dontFixup = true;
}
