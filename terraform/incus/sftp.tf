resource "incus_instance" "sftp" {
  remote      = "b360"
  name        = "sftp-dev"
  description = "Development SFTP server"
  image       = "images:debian/13/cloud"
  type        = "container"
  profiles    = ["default"]
  running     = true

  config = {
    "limits.cpu"     = "1"
    "limits.memory"  = "256MiB"
    "boot.autostart" = "false"

    "cloud-init.network-config" = <<-EOT
      version: 1
      config:
        - type: physical
          name: eth0
          subnets:
            - type: static
              address: 192.168.40.10/24
              gateway: 192.168.40.1
              dns_nameservers:
                - 192.168.41.13
                - 192.168.70.2
    EOT

    "cloud-init.user-data" = <<-EOT
      #cloud-config
      package_update: true
      packages:
        - openssh-server

      users:
        - name: sftp
          shell: /usr/sbin/nologin
          lock_passwd: false
          plain_text_passwd: sftp

      write_files:
        - path: /etc/ssh/sshd_config.d/99-sftp.conf
          defer: true
          content: |
            PasswordAuthentication yes
            Subsystem sftp internal-sftp
            Match User sftp
              ForceCommand internal-sftp
              ChrootDirectory /srv/sftp
              AllowTcpForwarding no
              X11Forwarding no
            Match all

      runcmd:
        - mkdir -p /srv/sftp/upload
        - chown root:root /srv/sftp
        - chmod 755 /srv/sftp
        - chown sftp:sftp /srv/sftp/upload
        - systemctl enable --now ssh
        - systemctl reload ssh
    EOT
  }

  device {
    name = "root"
    type = "disk"
    properties = {
      path = "/"
      pool = "default"
      size = "1GiB"
    }
  }

  device {
    name = "eth0"
    type = "nic"
    properties = {
      nictype = "bridged"
      parent  = "br0"
      vlan    = "40"
    }
  }
}

output "sftp_ipv4" {
  description = "IPv4 address of the development SFTP container"
  value       = incus_instance.sftp.ipv4_address
}
