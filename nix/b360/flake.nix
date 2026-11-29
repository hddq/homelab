{
  description = "NixOS configuration for b360";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    self,
    nixpkgs,
    disko,
    deploy-rs,
    ...
  } @ inputs: {
    nixosConfigurations."b360" = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = {inherit inputs;};
      modules = [
        disko.nixosModules.disko
        ./disk-config.nix
        ./configuration.nix
      ];
    };

    deploy.nodes.b360 = {
      hostname = "192.168.20.20";
      remoteBuild = true;
      profiles.system = {
        user = "root";
        sshUser = "hddq";
        path = deploy-rs.lib.x86_64-linux.activate.nixos self.nixosConfigurations."b360";
      };
    };
  };
}
