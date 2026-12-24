# The tailnet's side of the homelab: everything setup.sh needs in place before
# it can publish a service under a name of its own. See "Tailscale setup" in
# ../README.md.
#
# .github/workflows/tailscale.yml applies it on every push that touches it.
# To run it by hand:
#
#   export TF_VAR_tailscale_api_key=tskey-api-...
#   terraform init
#   terraform plan     # shows every change against the live tailnet
#   terraform apply
#
# No state is kept between runs, so there is nothing to store or lose. Every
# run starts empty and adopts what the tailnet already has through the
# `import` blocks at the end, which is what lets `plan` show real changes.
# The price: Terraform never deletes anything. A Service whose folder is gone
# stays defined until it is deleted in the admin console.

terraform {
  required_version = ">= 1.7"

  required_providers {
    tailscale = {
      source  = "tailscale/tailscale"
      version = "~> 0.30"
    }
    http = {
      source  = "hashicorp/http"
      version = "~> 3.5"
    }
  }
}

variable "tailscale_api_key" {
  description = "A Tailscale API access token, from Settings, Keys in the admin console. Set it as TF_VAR_tailscale_api_key."
  type        = string
  sensitive   = true
}

# The tailnet is the one the token belongs to.
provider "tailscale" {
  api_key = var.tailscale_api_key
}

variable "machine" {
  description = "Hostname of the homelab machine on the tailnet."
  type        = string
  default     = "homelab"
}

variable "group_members" {
  description = "Who is in each access group, as JSON keyed by the group names in local.access, each person by the email address they log in to Tailscale with: {\"files\": [\"someone@example.com\"], \"books\": []}. Set it as TF_VAR_group_members. Unset or empty puts nobody in any group."
  type        = string
  default     = "{}"
  # The addresses stay out of the plan, which the workflow prints in public.
  sensitive = true
}

locals {
  # The services, by folder name, that everybody who joins the tailnet
  # reaches, with nothing more to do.
  everyone = ["music"]

  # What each group opens on top of that: the services its people reach. A
  # person gets in by being listed in a group, in var.group_members.
  access = {
    files = ["files", "office"]
    books = ["athenaeum"]
    code  = ["gitea"]
    ai    = ["granum"]
    films = ["jellyfin"]
  }

  # Whoever runs the tailnet reaches everything.
  admins = ["autogroup:owner", "autogroup:admin"]

  group_members = jsondecode(trimspace(var.group_members) == "" ? "{}" : var.group_members)

  # Only the groups that have somebody in them reach the policy file.
  groups = {
    for group, services in local.access :
    "group:${group}" => local.group_members[group]
    if length(lookup(local.group_members, group, [])) > 0
  }

  # The tag the machine is on the tailnet under. Only a tagged machine may
  # host a Tailscale Service. setup.sh logs in with the same tag (TS_TAGS).
  tag = "tag:homelab"

  # One Tailscale Service per folder under ../services that has a `serve`
  # file, exposing the tailnet ports that file lists. A line of it reads
  # "<https|http> <tailnet port> <local port>". So adding a service to the
  # repository is all it takes to define it here.
  services = {
    for serve in fileset("${path.module}/../services", "*/serve") :
    dirname(serve) => toset([
      for line in split("\n", file("${path.module}/../services/${serve}")) :
      "tcp:${regex("^\\s*https?\\s+(\\d+)\\s+\\d+", line)[0]}"
      if can(regex("^\\s*https?\\s+(\\d+)\\s+\\d+", line))
    ])
  }
}

# -- tailnet settings ---------------------------------------------------------

# Names instead of addresses, and certificates for them: what gives a service
# its https://<name>.<tailnet>.ts.net address.
resource "tailscale_dns_preferences" "this" {
  magic_dns = true
}

resource "tailscale_tailnet_settings" "this" {
  https_enabled = true
}

# -- services -----------------------------------------------------------------

resource "tailscale_service" "this" {
  for_each = local.services

  name    = "svc:${each.key}"
  ports   = each.value
  comment = "Hosted by the homelab machine. Managed by Terraform."
}

# -- policy file --------------------------------------------------------------

# This is the tailnet's whole policy file: applying it replaces whatever is
# there, including edits made in the admin console.
resource "tailscale_acl" "policy" {
  acl = jsonencode({
    # Who may put the tag on a machine.
    tagOwners = {
      (local.tag) = ["autogroup:admin"]
    }

    # The tagged machine may host every service without an approval click.
    autoApprovers = {
      services = {
        for name, ports in local.services : "svc:${name}" => [local.tag]
      }
    }

    groups = local.groups

    # Nothing is reachable unless a rule here says so.
    grants = concat(
      # The admins' devices reach every device...
      [{ src = local.admins, dst = ["*"], ip = ["*"] }],

      # ...and every service.
      [
        for name, ports in local.services : {
          src = local.admins
          dst = ["svc:${name}"]
          ip  = [for port in ports : trimprefix(port, "tcp:")]
        }
      ],

      # Everybody on the tailnet reaches the services open to all.
      [
        for name in local.everyone : {
          src = ["autogroup:member"]
          dst = ["svc:${name}"]
          ip  = [for port in local.services[name] : trimprefix(port, "tcp:")]
        }
      ],

      # A group's people reach the services of that group as well, and
      # nothing else: not the machine, not each other's devices.
      flatten([
        for group, names in local.access : [
          for name in names : {
            src = ["group:${group}"]
            dst = ["svc:${name}"]
            ip  = [for port in local.services[name] : trimprefix(port, "tcp:")]
          }
        ]
        if contains(keys(local.groups), "group:${group}")
      ]),
    )

    # Tailscale SSH from a person's devices to their own, and to nobody
    # else's. The homelab machine does not use it.
    ssh = [{
      action = "check"
      src    = ["autogroup:member"]
      dst    = ["autogroup:self"]
      users  = ["autogroup:nonroot", "root"]
    }]
  })

  # A Service has to exist before the policy can name it.
  depends_on = [tailscale_service.this]

  lifecycle {
    # A misspelt group would otherwise quietly give nobody anything.
    precondition {
      condition     = length(setsubtract(keys(local.group_members), keys(local.access))) == 0
      error_message = "group_members names a group that local.access does not define."
    }
  }
}

# -- the machine --------------------------------------------------------------

# Looked up by hostname. Before the machine has joined the tailnet this finds
# nothing and the two resources below are skipped: run `terraform apply`
# again once setup.sh has logged it in.
data "tailscale_devices" "homelab" {
  filter {
    name   = "hostname"
    values = [var.machine]
  }
}

locals {
  machines = {
    for device in data.tailscale_devices.homelab.devices : device.node_id => device.name
  }
}

resource "tailscale_device_tags" "homelab" {
  for_each = local.machines

  device_id = each.key
  tags      = [local.tag]

  # The tag has to be defined before it can be applied.
  depends_on = [tailscale_acl.policy]
}

# A server nobody logs in to again must not drop off the tailnet when its key
# runs out.
resource "tailscale_device_key" "homelab" {
  for_each = local.machines

  device_id           = each.key
  key_expiry_disabled = true
}

# -- adopting what is already there -------------------------------------------

# With no state, Terraform would treat all of these as new and overwrite them
# unseen. Importing them on every run makes `plan` show what would change.

import {
  to = tailscale_acl.policy
  id = "acl"
}

import {
  to = tailscale_dns_preferences.this
  id = "dns_preferences"
}

import {
  to = tailscale_tailnet_settings.this
  id = "tailnet_settings"
}

import {
  for_each = local.machines
  to       = tailscale_device_tags.homelab[each.key]
  id       = each.key
}

import {
  for_each = local.machines
  to       = tailscale_device_key.homelab[each.key]
  id       = each.key
}

# A Service can only be imported once it exists, and one that exists cannot
# be created again. So ask the tailnet which Services it has, and import
# those of ours that are among them; the rest get created.
data "http" "services" {
  url = "https://api.tailscale.com/api/v2/tailnet/-/vip-services"

  request_headers = {
    Authorization = "Bearer ${var.tailscale_api_key}"
  }

  lifecycle {
    postcondition {
      condition     = self.status_code == 200
      error_message = "Listing the tailnet's Services failed with HTTP ${self.status_code}."
    }
  }
}

locals {
  existing_services = toset([
    for service in jsondecode(data.http.services.response_body).vipServices :
    trimprefix(service.name, "svc:")
  ])
}

import {
  for_each = setintersection(local.existing_services, keys(local.services))
  to       = tailscale_service.this[each.key]
  id       = "svc:${each.key}"
}
