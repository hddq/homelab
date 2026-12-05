{
  networking = {
    nftables.enable = true;
    firewall.allowedTCPPorts = [8443];
  };

  virtualisation.incus = {
    enable = true;
    ui.enable = true;

    preseed = {
      config = {
        "core.https_address" = ":8443";
      };

      storage_pools = [
        {
          name = "default";
          driver = "lvm";
          config = {
            source = "vg0";
            "lvm.vg_name" = "vg0";
            "lvm.thinpool_name" = "thinpool";
            "lvm.vg.force_reuse" = "true";
          };
        }
      ];

      profiles = [
        {
          name = "default";
          description = "Default Incus profile (LVM thinpool + VLAN 20)";
          devices = {
            root = {
              path = "/";
              pool = "default";
              type = "disk";
            };
            eth0 = {
              name = "eth0";
              nictype = "bridged";
              parent = "br0";
              vlan = "20";
              type = "nic";
            };
          };
        }
      ];
    };
  };

  users.users.hddq.extraGroups = ["incus-admin"];
}
