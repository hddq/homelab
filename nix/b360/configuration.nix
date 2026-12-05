{
  imports = [
    ./incus.nix
    ./node-exporter.nix
  ];

  boot = {
    loader = {
      systemd-boot = {
        enable = true;
        configurationLimit = 10;
      };
      efi.canTouchEfiVariables = true;
    };
    initrd.availableKernelModules = ["xhci_pci" "ahci" "nvme" "usbhid" "sd_mod"];
    kernelModules = ["kvm-intel"];

    # Cap dirty page accumulation to avoid multi-second writeback stalls on the DRAM-less BX500 SSD
    # (especially with VM io.cache = "writeback" enabled).
    kernel.sysctl = {
      "vm.dirty_background_bytes" = 67108864; # 64 MiB
      "vm.dirty_bytes" = 268435456; # 256 MiB
    };
  };

  networking = {
    hostName = "b360";
    useDHCP = false;
    useNetworkd = true;
    firewall = {
      enable = true;
      allowedTCPPorts = [22];
    };
  };

  systemd.network = {
    enable = true;
    wait-online.extraArgs = ["--interface=vlan20"];

    netdevs = {
      "10-br0" = {
        netdevConfig = {
          Kind = "bridge";
          Name = "br0";
        };
        bridgeConfig = {
          VLANFiltering = true;
          DefaultPVID = "none";
        };
      };

      "20-vlan20" = {
        netdevConfig = {
          Kind = "vlan";
          Name = "vlan20";
        };
        vlanConfig.Id = 20;
      };
    };

    networks = {
      "10-enp1s0" = {
        matchConfig.Name = "enp1s0";
        networkConfig.Bridge = "br0";
        bridgeVLANs = [
          {VLAN = "2-4094";}
        ];
        linkConfig.RequiredForOnline = "enslaved";
      };

      "15-br0" = {
        matchConfig.Name = "br0";
        vlan = ["vlan20"];
        bridgeVLANs = [
          {VLAN = "20";}
        ];
        linkConfig.RequiredForOnline = "carrier";
      };

      "20-vlan20" = {
        matchConfig.Name = "vlan20";
        address = ["192.168.20.20/24"];
        gateway = ["192.168.20.1"];
        dns = ["192.168.41.13" "192.168.70.2"];
        linkConfig.RequiredForOnline = "routable";
      };
    };
  };

  services = {
    fstrim.enable = true;
    lvm.boot.thin.enable = true;

    openssh = {
      enable = true;
      ports = [22];
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = "no";
      };
    };
  };

  users.users.hddq = {
    isNormalUser = true;
    description = "hddq";
    extraGroups = ["wheel"];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAKFgv0ykKB0lLGjkh3fI8tUy+o8qtUcgjFPSN1AyncW hddq@main"
    ];
  };

  security.sudo.wheelNeedsPassword = false;

  nix.settings = {
    experimental-features = ["nix-command" "flakes"];
    trusted-users = ["hddq"];
  };

  system.stateVersion = "26.11";
}
