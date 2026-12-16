# nix-windows-in-qemu with the fixes homelab and malbox both needed, done
# while evaluating (string replacements written out with builtins.toFile),
# not in a build step: a patched copy built by a derivation and then
# imported is import-from-derivation, which `nix flake check --no-build`
# and CI evaluation can't realise. Each edit must match exactly, so an
# upstream change that moves the text fails evaluation instead of silently
# doing nothing.
#
# Returns { mkWindowsImage, defaults, lib }: upstream's entry point, its
# preinstall items (spiceCertificate, spiceGuest, ...) and its lib.
{ pkgs, nix-windows-in-qemu }:

let
  lib = pkgs.lib;
  up = "${nix-windows-in-qemu}/mkWindowsImage";

  patch =
    name: file: edits:
    builtins.toFile name (
      lib.foldl' (
        text:
        { from, to }:
        if lib.hasInfix from text then
          builtins.replaceStrings [ from ] [ to ] text
        else
          throw "windows-images: patch for ${name} no longer applies (text not found: ${from})"
      ) (builtins.readFile file) edits
    );

  # No install summary. oobeSystem.bat moves summary.zip to the host over
  # SMB, which doesn't always arrive, and the build then fails on the
  # missing file. (The Windows 10 file already sets this.)
  noSummary = {
    from = "installation = {";
    to = "installation = { emitsSummary = false;";
  };

  # Every ISO from the homelab's public `isos` bucket first, the original
  # source second. Same file, same hash, so the same store path: only where
  # it's fetched from changes. The bucket is fast where archive.org gives
  # ~0.5 MB/s (11 23H2: 4 hours) and Microsoft rotates its links.
  # nix/systems/windows-10-22h2.nix has the same list written out.
  isoMirror = "https://s3.neels.dev/isos";
  mirrored = url: {
    from = ''url = "${url}";'';
    to = ''urls = [ "${isoMirror}/${baseNameOf url}" "${url}" ];'';
  };

  # The VirtIO drivers ISO (lib.virtioIso), mirrored like the rest.
  upstreamLibFile = patch "lib.nix" "${up}/lib.nix" [
    (mirrored "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.285-1/virtio-win-0.1.285.iso")
  ];

  systems = {
    # Both 24H2 and 25H2 are defined in this one file.
    "windows-11-24h2" = patch "windows-11-24h2.nix" "${up}/systems/windows-11-24h2.nix" [
      noSummary
      (mirrored "https://software-static.download.prss.microsoft.com/dbazure/888969d5-f34g-4e03-ac9d-1f9786c66749/26100.1742.240906-0331.ge_release_svc_refresh_CLIENTENTERPRISEEVAL_OEMRET_x64FRE_en-us.iso")
      (mirrored "https://software-static.download.prss.microsoft.com/dbazure/888969d5-f34g-4e03-ac9d-1f9786c66749/26200.6584.250915-1905.25h2_ge_release_svc_refresh_CLIENTENTERPRISEEVAL_OEMRET_x64FRE_en-us.iso")
    ];
    "windows-11-23h2" = patch "windows-11-23h2.nix" "${up}/systems/windows-11-23h2.nix" [
      noSummary
      # Microsoft rotates its evaluation download links; the same file
      # (same hash) from archive.org.
      {
        from = "https://software-static.download.prss.microsoft.com/dbazure/888969d5-f34g-4e03-ac9d-1f9786c66749/22631.2428.231001-0608.23H2_NI_RELEASE_SVC_REFRESH_CLIENTENTERPRISEEVAL_OEMRET_x64FRE_en-us.iso";
        to = "https://archive.org/download/Windows11Enterprise23H2x64/22631.2428.231001-0608.23H2_NI_RELEASE_SVC_REFRESH_CLIENTENTERPRISEEVAL_OEMRET_x64FRE_en-us.iso";
      }
      (mirrored "https://archive.org/download/Windows11Enterprise23H2x64/22631.2428.231001-0608.23H2_NI_RELEASE_SVC_REFRESH_CLIENTENTERPRISEEVAL_OEMRET_x64FRE_en-us.iso")
    ];
  };

  implementation = patch "implementation.nix" "${up}/implementation.nix" [
    # Run the install without upstream's timing wrapper, whose `>(jq ...)`
    # process substitution can leave the build hanging after Setup finishes.
    # And give up after 90 minutes: Setup sometimes stalls with no output
    # (11 25H2 sat 5 h 43 min in CI, 2026-12-15, until GitHub killed the
    # job). Healthy installs take 12-40 minutes; the ISO downloads are
    # their own derivations and don't count. timeout signals the whole
    # process group, QEMU included; the build fails and can be retried.
    {
      from = ''time-task "timing/install.json" bash ./install'';
      to = "timeout --kill-after=60 90m bash ./install";
    }
    # The VirtIO socket driver too (the Incus agent talks to the host over
    # it; its inf also installs the VirtioSocketWSP service). Setup only
    # stages it: there's no vsock device in the build VM.
    {
      from = ''"Balloon/''${directory}/amd64"'';
      to = ''"Balloon/''${directory}/amd64" "viosock/''${directory}/amd64"'';
    }
    # Upstream's quotes swallow /v, so this made a key named
    # "CloudContent /v DisableWindowsConsumerFeatures" and consumer apps
    # still installed. (/f: the key already exists, from the hive edit below.)
    {
      from = ''reg add "HKLM\Software\Policies\Microsoft\Windows\CloudContent /v DisableWindowsConsumerFeatures" /t REG_DWORD /d 1'';
      to = ''reg add "HKLM\Software\Policies\Microsoft\Windows\CloudContent" /v DisableWindowsConsumerFeatures /t REG_DWORD /d 1 /f'';
    }
    # With the hive edit below the Store's AutoDownload value already
    # exists, so oobeSystem.bat's own reg add (no /f) stops at "Value
    # AutoDownload exists, overwrite(Yes/No)?" and the build VM waits there
    # for good.
    {
      from = ''reg add "HKLM\SOFTWARE\Policies\Microsoft\WindowsStore" /v AutoDownload /t REG_DWORD /d 2'';
      to = ''reg add "HKLM\SOFTWARE\Policies\Microsoft\WindowsStore" /v AutoDownload /t REG_DWORD /d 2 /f'';
    }
    {
      from = ''reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsStore\WindowsUpdate" /v AutoDownload /t REG_DWORD /d 2'';
      to = ''reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsStore\WindowsUpdate" /v AutoDownload /t REG_DWORD /d 2 /f'';
    }
    # The same policy, and the Store's no-auto-download, in the offline
    # hive: oobeSystem.bat sets them only after the first logon has started
    # installing and updating apps.
    {
      from = ''[HKEY_LOCAL_MACHINE\new-SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon]'';
      to = lib.concatStringsSep "\n              " [
        ''[HKEY_LOCAL_MACHINE\new-SOFTWARE\Policies\Microsoft\Windows\CloudContent]''
        ''"DisableWindowsConsumerFeatures"=dword:00000001''
        ""
        ''[HKEY_LOCAL_MACHINE\new-SOFTWARE\Policies\Microsoft\WindowsStore]''
        ''"AutoDownload"=dword:00000002''
        ""
        ''[HKEY_LOCAL_MACHINE\new-SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon]''
      ];
    }
    # With no summary, oobeSystem.bat still gathers one into
    # Desktop\summary and zips it there, then fails to move the zip to the
    # share that isn't there. Delete both instead.
    {
      from = "move summary.zip z:\\";
      to = "rmdir /s /q summary & del /f /q summary.zip";
    }
  ];

  # entry.nix with its relative imports pointed at upstream or the patched
  # files above, plus Windows 10 LTSC 2021: upstream only ships Windows 11,
  # so add our systems file and its version to the enum.
  entry = patch "entry.nix" "${up}/entry.nix" (
    map
      (f: {
        from = "./${f}";
        to = "${up}/${f}";
      })
      [
        "default-preinstall.nix"
        "systems/options.nix"
        "systems/windows-3.11.nix"
        "systems/dos-6.22.nix"
      ]
    ++ [
      {
        from = "./systems/windows-11-24h2.nix";
        to = "${systems."windows-11-24h2"}";
      }
      {
        from = "./systems/windows-11-23h2.nix";
        to = "${systems."windows-11-23h2"} ${./systems/windows-10-22h2.nix}";
      }
      {
        from = "./lib.nix";
        to = "${upstreamLibFile}";
      }
      {
        from = "./implementation.nix";
        to = "${implementation}";
      }
      {
        from = ''"windows-3.11"'';
        to = ''"windows-10-22h2" "windows-3.11"'';
      }
    ]
  );

  upstreamLib = import upstreamLibFile { inherit pkgs; };
in
{
  mkWindowsImage = (import entry) { inherit pkgs; };
  defaults = import "${up}/default-preinstall.nix" {
    inherit pkgs;
    lib = upstreamLib;
  };
  lib = upstreamLib;
}
