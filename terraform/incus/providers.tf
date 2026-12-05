terraform {
  required_providers {
    incus = {
      source  = "lxc/incus"
      version = "1.2.1"
    }
  }
}

provider "incus" {
  # Uses remotes and client certificates from ~/.config/incus
  # (configured via `incus remote add b360 192.168.20.20`)
}
