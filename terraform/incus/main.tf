locals {
  talos_versions     = yamldecode(file("${path.module}/../../talos/versions.yaml"))
  talos_schematic_id = "ce4c980550dd2ab1b17bbf2b08801c7eb59418eafe8f279833297925d67c7515"
  talos_iso_name     = "talos-${local.talos_versions.TALOS_VERSION}-nocloud-amd64"

  talos_nodes = {
    production-worker-1 = {
      name        = "k8s-prod-worker-1"
      incus_node  = "b360"
      description = "Talos production worker"
      environment = "production"
      role        = "worker"
      ip_address  = "192.168.20.101"
      cpu_cores   = 4
      memory_mb   = 8192
      os_disk_gb  = 30
      pvc_disk_gb = 24
    }
  }

  unique_nodes = toset([for k, v in local.talos_nodes : v.incus_node])
}

resource "terraform_data" "talos_iso" {
  for_each = local.unique_nodes

  triggers_replace = [
    local.talos_versions.TALOS_VERSION,
    local.talos_schematic_id,
  ]

  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      if ! incus storage volume show "${each.key}:default" "${local.talos_iso_name}" >/dev/null 2>&1; then
        TMP_ISO=$(mktemp --suffix=.iso)
        trap 'rm -f "$TMP_ISO"' EXIT
        curl -fsSL "https://factory.talos.dev/image/${local.talos_schematic_id}/${local.talos_versions.TALOS_VERSION}/nocloud-amd64.iso" -o "$TMP_ISO"
        incus storage volume import "${each.key}:default" "$TMP_ISO" "${local.talos_iso_name}" --type=iso
      fi
    EOT
  }
}

resource "incus_storage_volume" "pvc" {
  for_each = local.talos_nodes

  remote       = each.value.incus_node
  name         = "${each.value.name}-pvc"
  pool         = "default"
  content_type = "block"

  config = {
    size = "${each.value.pvc_disk_gb}GiB"
  }
}

resource "incus_instance" "talos" {
  for_each = local.talos_nodes

  remote      = each.value.incus_node
  name        = each.value.name
  description = each.value.description
  type        = "virtual-machine"
  profiles    = ["default"]
  running     = true

  config = {
    "limits.cpu"          = tostring(each.value.cpu_cores)
    "limits.memory"       = "${each.value.memory_mb}MiB"
    "boot.autostart"      = each.value.environment == "production" ? "true" : "false"
    "security.secureboot" = "false"

    "cloud-init.network-config" = <<-EOT
      version: 1
      config:
        - type: physical
          name: eth0
          subnets:
            - type: static
              address: ${each.value.ip_address}
              netmask: 255.255.255.0
              gateway: 192.168.20.1
              dns:
                nameservers:
                  - 192.168.41.13
                  - 192.168.70.2
    EOT
  }

  # Main OS disk (/dev/sda)
  device {
    name = "root"
    type = "disk"
    properties = {
      path            = "/"
      pool            = "default"
      size            = "${each.value.os_disk_gb}GiB"
      "io.bus"        = "virtio-scsi"
      "io.cache"      = "writeback"
      "boot.priority" = "10"
    }
  }

  # PVC disk (/dev/sdb)
  device {
    name = "pvc"
    type = "disk"
    properties = {
      pool       = "default"
      source     = incus_storage_volume.pvc[each.key].name
      "io.bus"   = "virtio-scsi"
      "io.cache" = "writeback"
    }
  }

  # Talos NoCloud ISO (fallback boot when OS disk is empty)
  device {
    name = "iso"
    type = "disk"
    properties = {
      pool            = "default"
      source          = local.talos_iso_name
      "boot.priority" = "1"
    }
  }

  # NoCloud config drive (serves cloud-init.network-config to Talos)
  device {
    name = "cloud-init"
    type = "disk"
    properties = {
      source = "cloud-init:config"
    }
  }

  device {
    name = "eth0"
    type = "nic"
    properties = {
      nictype = "bridged"
      parent  = "br0"
      vlan    = "20"
    }
  }

  depends_on = [terraform_data.talos_iso]

  lifecycle {
    ignore_changes = [
      running,
    ]
  }
}
