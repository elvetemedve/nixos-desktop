{
  description = "NixOS configuration";

  # the nixConfig here only affects the flake itself, not the system configuration!
  nixConfig = {
    # substituers will be appended to the default substituters when fetching packages
    extra-substituters = [
      "https://nix-community.cachix.org"
      "https://vicinae.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "vicinae.cachix.org-1:1kDrfienkGHPYbkpNj1mWTr7Fm1+zcenzgTizIcI3oc="
    ];
  };

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    vicinae = {
      url = "github:vicinaehq/vicinae";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    vicinae-extensions = {
      url = "github:vicinaehq/extensions";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    wine-vdj = {
      url = "path:./wine-vdj";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    blackwell-egpu-manager = {
      url = "github:DamianKA1993/blackwell-egpu-manager/v1.5.6";
      flake = false;
    };
    whisrs = {
      url = "github:y0sif/whisrs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ nixpkgs, home-manager, vicinae, vicinae-extensions, wine-vdj, ... }: {
    nixosConfigurations = {

      "ThinkPadP16s" = let
        username = "geza";
        specialArgs = { inherit username inputs; };
      in
        nixpkgs.lib.nixosSystem {
        modules = [
          ./hosts/ThinkPadP16s

          home-manager.nixosModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.users.${username} = import ./users/${username}/home.nix;

            # Optionally, use home-manager.extraSpecialArgs to pass arguments to home.nix
            home-manager.extraSpecialArgs = inputs // specialArgs;
          }
        ];
        inherit specialArgs;
      };


      "ThinkPadX9-15" = let
        username = "geza";
        specialArgs = { inherit username inputs; };
      in
        nixpkgs.lib.nixosSystem {
        modules = [
          ./hosts/ThinkPadX9-15

          home-manager.nixosModules.home-manager
          {
            home-manager.useGlobalPkgs = true;
            home-manager.useUserPackages = true;
            home-manager.users.${username} = import ./users/${username}/home.nix;
            
            # Optionally, use home-manager.extraSpecialArgs to pass arguments to home.nix
            home-manager.extraSpecialArgs = inputs // specialArgs;
          }
        ];
        inherit specialArgs;
      };
    };

    # wine-vdj's tests, built here so they use this flake's nixpkgs and so
    # the Wine already in the store, not a Wine of their own.
    checks.x86_64-linux = {
      wine-vdj-dxgi = wine-vdj.checks.x86_64-linux.dxgi;
      wine-vdj-stress-wayland = wine-vdj.checks.x86_64-linux.stress-wayland;
      wine-vdj-stress-x11 = wine-vdj.checks.x86_64-linux.stress-x11;
    };
  };
}
