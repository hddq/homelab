terraform {
  required_providers {
    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "5.30.0"
    }
    sops = {
      source  = "carlpett/sops"
      version = "1.4.1"
    }
  }
}

data "sops_file" "secrets" {
  source_file = "secrets.yaml"
}

provider "cloudflare" {
  # Inject the decrypted token into the Cloudflare provider
  api_token = data.sops_file.secrets.data["cloudflare_api_token"]
}

data "cloudflare_zones" "my_domain" {
  name = "hddq.org"
}

output "zone_id" {
  value       = data.cloudflare_zones.my_domain.result[0].id
  description = "The Cloudflare Zone ID for the domain"
}

locals {
  zone_id    = data.cloudflare_zones.my_domain.result[0].id
  account_id = data.sops_file.secrets.data["cloudflare_account_id"]
}

# Production: *.lab.hddq.org → 192.168.41.10 (Traefik)
resource "cloudflare_dns_record" "lab_apex" {
  zone_id = local.zone_id
  name    = "lab"
  type    = "A"
  content = "192.168.41.10"
  ttl     = 1
  proxied = false
}

resource "cloudflare_dns_record" "lab_wildcard" {
  zone_id = local.zone_id
  name    = "*.lab"
  type    = "A"
  content = "192.168.41.10"
  ttl     = 1
  proxied = false
}

# Staging: *.stg.hddq.org → 192.168.42.10 (Traefik)
resource "cloudflare_dns_record" "stg_apex" {
  zone_id = local.zone_id
  name    = "stg"
  type    = "A"
  content = "192.168.42.10"
  ttl     = 1
  proxied = false
}

resource "cloudflare_dns_record" "stg_wildcard" {
  zone_id = local.zone_id
  name    = "*.stg"
  type    = "A"
  content = "192.168.42.10"
  ttl     = 1
  proxied = false
}

# GitHub Pages: frc.hddq.org
resource "cloudflare_dns_record" "frc_github_pages" {
  zone_id = local.zone_id
  name    = "frc"
  type    = "CNAME"
  content = "hddq.github.io"
  ttl     = 1
  proxied = false
}

# Cloudflare Pages: fdroid.hddq.org
resource "cloudflare_pages_project" "fdroid" {
  account_id        = local.account_id
  name              = "fdroid-repo"
  production_branch = "main"
}

resource "cloudflare_pages_domain" "fdroid" {
  account_id   = local.account_id
  project_name = cloudflare_pages_project.fdroid.name
  name         = "fdroid.hddq.org"
}

resource "cloudflare_dns_record" "fdroid_cloudflare_pages" {
  zone_id = local.zone_id
  name    = "fdroid"
  type    = "CNAME"
  content = cloudflare_pages_project.fdroid.subdomain
  ttl     = 1
  proxied = true
}

# Cloudflare Pages: ota.hddq.org
resource "cloudflare_pages_project" "ota" {
  account_id        = local.account_id
  name              = "ota-hddq-org"
  production_branch = "main"
}

resource "cloudflare_pages_domain" "ota" {
  account_id   = local.account_id
  project_name = cloudflare_pages_project.ota.name
  name         = "ota.hddq.org"
}

resource "cloudflare_dns_record" "ota_cloudflare_pages" {
  zone_id = local.zone_id
  name    = "ota"
  type    = "CNAME"
  content = cloudflare_pages_project.ota.subdomain
  ttl     = 1
  proxied = true
}

# Email Routing: hddq.org
resource "cloudflare_email_routing_settings" "this" {
  zone_id = local.zone_id
}

resource "cloudflare_dns_record" "spf" {
  zone_id = local.zone_id
  name    = "hddq.org"
  type    = "TXT"
  content = "\"v=spf1 include:_spf.mx.cloudflare.net -all\""
  ttl     = 1
}

resource "cloudflare_dns_record" "dmarc" {
  zone_id = local.zone_id
  name    = "_dmarc"
  type    = "TXT"
  content = "\"v=DMARC1; p=reject; rua=mailto:hddqgit@gmail.com; adkim=s; aspf=s\""
  ttl     = 1
}

resource "cloudflare_email_routing_address" "main_mail" {
  account_id = local.account_id
  email      = data.sops_file.secrets.data["main_mail"]
}

resource "cloudflare_email_routing_catch_all" "catch_all" {
  zone_id = local.zone_id
  name    = "Catch All"
  enabled = true

  matchers = [{
    type = "all"
  }]

  actions = [{
    type  = "forward"
    value = [cloudflare_email_routing_address.main_mail.email]
  }]
}

# LSPosed Modules Repo verification: hddq.org
resource "cloudflare_dns_record" "lsposed_verification" {
  zone_id = local.zone_id
  name    = "hddq.org"
  type    = "TXT"
  content = "\"lsposed-modules-repo-verification=hddq\""
  ttl     = 1
}
