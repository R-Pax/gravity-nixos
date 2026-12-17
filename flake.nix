{
  description = "Gravity Linux platform support for nixOS on Apple Silicon Macs";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

    # Use the Mesa version from Gravity Linux for proper M4 graphics support.
    firn = {
      url = "github:Youwes09/Firn/28da0767905094c9daa1bceeedbbf14a1161702a";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ self, nixpkgs, firn, ... }: {
    # The platform module plus the Gravity Mesa overlay, import this from any
    # nixOS configuration running on Gravity hardware.
    nixosModules.default = { ... }: {
      imports = [ ./gravity.nix ];
      nixpkgs.overlays = [
        (final: prev: {
          mesa = final.callPackage (firn.outPath + "/pkgs/mesa") {
            mesa = prev.mesa;
          };
        })
      ];
    };
  };
}
