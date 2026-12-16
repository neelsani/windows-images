# Windows 10 Enterprise LTSC 2021 (build 19044) as a systems module for
# nix-windows-in-qemu, which only ships Windows 11 (and DOS/3.11). Same shape
# as its systems/windows-11-23h2.nix; nix/upstream.nix registers it.
#
# The LTSC 2021 ISO has two install images, "Windows 10 Enterprise LTSC 2021"
# and "... N LTSC 2021"; imageName below matches the first exactly.
{ pkgs, userConfiguration, ... }:
{
  systems."windows-10-22h2" = {
    operatingSystem = {
      name = "windows";
      version = "10.0.19041"; # wimlib info reports Build=19041 (LTSC 2021)
    };

    installation = {
      # Win 10 LTSC 2021's OOBE pass can't reliably reach the host SMB
      # share — oobeSystem.bat runs `net use z: \\10.0.2.4\host` as the
      # jsmith user and the Set-SmbClientConfiguration tweak that
      # precedes it needs admin on LTSC. The generated summary.zip ends
      # up on the Desktop (visible in a VNC snapshot) but never on z:\,
      # so the builder's `mv share/summary.zip .` fails and takes the
      # whole derivation down. Metrics are nice-to-have; we don't
      # consume them anywhere. Disable the summary step until we have a
      # reason to invest in an admin-elevated SMB write.
      emitsSummary = false;
      iso = pkgs.fetchurl {
        # The homelab's public ISO bucket first (nix/upstream.nix, isoMirror).
        urls = [
          "https://s3.neels.dev/isos/en-us_windows_10_enterprise_ltsc_2021_x64_dvd_d289cf96.iso"
          "https://archive.org/download/Windows10EnterpriseLTSC202164Bit/en-us_windows_10_enterprise_ltsc_2021_x64_dvd_d289cf96.iso"
        ];
        sha256 = "sha256-yQpt+Jl79J5WuWc5gvPoB0UFhyOnB6748imYrmR5WX0=";
      };
      autounattendXml = {
        # Must match the WIM's internal /IMAGE/NAME field verbatim, which
        # per `wimlib-imagex info` is "Windows 10 Enterprise LTSC 2021"
        # (the GUI's "Display Name" strips the 2021 and does NOT drive
        # Setup's picker). Mismatch leaves the installer stalled on the
        # "Select the operating system" screen until a human clicks Next.
        # Image 2 is "Windows 10 Enterprise N LTSC 2021" — distinct, so
        # exact match on image 1 is unambiguous.
        imageName = "Windows 10 Enterprise LTSC 2021";
        diskConfiguration = ''
          <DiskConfiguration>
            <Disk wcm:action="add">
              <CreatePartitions>
                <CreatePartition wcm:action="add">
                  <Order>1</Order>
                  <Type>Primary</Type>
                  <Extend>true</Extend>
                </CreatePartition>
              </CreatePartitions>
              <ModifyPartitions>
                <ModifyPartition wcm:action="add">
                  <Extend>false</Extend>
                  <Format>NTFS</Format>
                  <Letter>C</Letter>
                  <Order>1</Order>
                  <PartitionID>1</PartitionID>
                  <Label>System</Label>
                </ModifyPartition>
              </ModifyPartitions>
              <DiskID>0</DiskID>
              <WillWipeDisk>true</WillWipeDisk>
            </Disk>
            <WillShowUI>OnError</WillShowUI>
          </DiskConfiguration>
        '';
        installPartition = 1;
        productKey = ''
          <ProductKey>
            <!-- LTSC KMS client key, publicly documented. Skips the
                 "Enter a product key" OOBE page. -->
            <Key>M7XTQ-FN8P6-TTKYV-9D4CC-J462D</Key>
          </ProductKey>
        '';
        servicesToDisable = [
          "WSearch"
        ]
        ++ (pkgs.lib.optionals userConfiguration.disableWindowsDefender [
          "Sense"
          "WdBoot"
          "WdFilter"
          "WdNisDrv"
          "WdNisSvc"
          "WinDefend"
          # webthreatdefsvc did not exist on Win 10 LTSC 2021; omit so
          # the DISM services-to-disable pass doesn't fail.
        ]);
      };

    };

  };
}
