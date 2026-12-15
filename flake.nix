{
  description = "Windows base images for QEMU/KVM, installed unattended with Nix, cached, and layered";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nix-windows-in-qemu = {
      url = "github:aleclearmind/nix-windows-in-qemu";
      flake = false;
    };
  };

  # Consumers: take these packages as they are (don't make this flake's
  # nixpkgs follow yours), or the derivations change and the cache misses.
  nixConfig = {
    extra-substituters = [ "https://cache.neels.dev:60719/cache" ];
    extra-trusted-public-keys = [ "cache:gPWG/yLV3TYrvLf/ddKrxij701cFEM2I9dGNltbB7U4=" ];
  };

  outputs =
    {
      self,
      nixpkgs,
      nix-windows-in-qemu,
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;
      forAll = f: lib.genAttrs [ "x86_64-linux" "aarch64-darwin" "aarch64-linux" ] f;

      upstream = import ./nix/upstream.nix { inherit pkgs nix-windows-in-qemu; };
      mkBase = import ./nix/base.nix { inherit pkgs upstream; };
      mkLayer = import ./nix/mk-layer.nix { inherit pkgs lib; };

      # Output name -> nix-windows-in-qemu's system name.
      bases = {
        windows-10-ltsc-2021 = "windows-10-22h2";
        windows-11-23h2 = "windows-11-23h2";
        windows-11-24h2 = "windows-11-24h2";
        windows-11-25h2 = "windows-11-25h2";
      };
    in
    {
      packages.${system} = lib.mapAttrs (_: osVersion: mkBase { inherit osVersion; }) bases;

      lib.${system} = {
        inherit mkBase mkLayer;
        # Upstream's preinstall items (spiceCertificate, spiceGuest, ...),
        # e.g. to put an installer on a layer's CD.
        upstreamDefaults = upstream.defaults;
      };

      # A layer on the Windows 10 base: payload copied, offline registry
      # edit read back, the file checked in the finished image, and (final)
      # the stage hook gone.
      checks.${system}.layer = mkLayer {
        name = "windows-images-check-layer";
        base = self.packages.${system}.windows-10-ltsc-2021;
        final = true;
        payloads."hello.txt" = pkgs.writeText "hello.txt" "hello from a layer\r\n";
        offlineRegistry.SOFTWARE = ''
          [HKEY_LOCAL_MACHINE\SOFTWARE\windows-images-check]
          "Offline"="yes"
        '';
        script = ''
          reg query "HKLM\SOFTWARE\windows-images-check" /v Offline
          mkdir C:\ProgramData\windows-images-check
          copy /y %~dp0hello.txt C:\ProgramData\windows-images-check\hello.txt
        '';
        expectedFiles."ProgramData\\windows-images-check\\hello.txt" =
          pkgs.writeText "hello.txt" "hello from a layer\r\n";
      };

      formatter = forAll (s: nixpkgs.legacyPackages.${s}.nixfmt-tree);
    };
}
