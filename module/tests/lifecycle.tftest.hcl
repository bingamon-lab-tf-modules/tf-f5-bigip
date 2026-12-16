##################################################
# Lifecycle convergence and replacement triggers
#
# Upstream F5 DO masks every key matching /pass(word|phrase)\b|secret|privateKey/i
# before persisting a task declaration, and terraform-provider-bigip's Read
# overwrites `do_json` in state with that stripped declaration (with no
# DiffSuppressFunc). To avoid a perpetual diff while still re-posting when any
# input changes, `bigip_do.base` ignores `do_json` and replaces when
# `terraform_data.base_declaration_hash` changes.
#
# These apply-mode runs prove the contract end to end:
#   1. Re-applying an unchanged configuration leaves state untouched.
#   2. Because `do_json` is in `ignore_changes`, changing a password or any
#      other declaration field ONLY lands in `bigip_do.base.do_json` if
#      `base_declaration_hash` triggers a replacement — asserting the updated
#      decoded declaration proves `replace_triggered_by` fired.
#   3. Rotating the owner's task UUID (`peer_ha_complete`) does not cause
#      spurious drift on a member's `terraform_data.peer_gate`.
##################################################

mock_provider "bigip" {}

variables {
  hostname = "bigip-01.test.invalid"

  license = {
    reg_key = "AAAAA-BBBBB-CCCCC-DDDDD-EEEEEEE"
  }

  provisioning = {
    ltm = "nominal"
  }

  dns = {
    name_servers = ["192.0.2.53"]
    search       = ["test.invalid"]
  }

  ntp = {
    servers  = ["192.0.2.123"]
    timezone = "UTC"
  }

  vlans = {
    internal = {
      tag        = 200
      interfaces = [{ name = "1.2", tagged = true }]
    }
    ha = {
      tag        = 300
      interfaces = [{ name = "1.3", tagged = true }]
    }
  }

  self_ips = {
    internal = {
      address       = "198.51.100.10/24"
      vlan_key      = "internal"
      allow_service = ["tcp:443"]
    }
    ha = {
      address       = "203.0.113.10/24"
      vlan_key      = "ha"
      allow_service = ["default"]
    }
  }

  users = {
    cis = {
      password         = "placeholder-initial-password"
      shell            = "none"
      partition_access = { "all-partitions" = "admin" }
    }
  }

  partitions = {
    kubernetes = {
      description = "CIS-managed partition"
    }
  }
}

##################################################
# Standalone: no-op convergence, password rotation, config edit
##################################################

run "initial_apply" {
  command = apply

  assert {
    condition     = terraform_data.base_declaration_hash.id != ""
    error_message = "base_declaration_hash must be created on initial apply"
  }

  assert {
    condition     = bigip_do.base.id != ""
    error_message = "bigip_do.base must be created on initial apply"
  }

  assert {
    condition     = jsondecode(nonsensitive(bigip_do.base.do_json)).Common.cis.password == "placeholder-initial-password"
    error_message = "initial apply must post the rendered declaration with the initial password"
  }
}

run "unchanged_config_is_a_noop" {
  command = plan

  assert {
    condition     = terraform_data.base_declaration_hash.id != ""
    error_message = "unchanged inputs must keep the existing base_declaration_hash without replacement"
  }

  assert {
    condition     = bigip_do.base.id != ""
    error_message = "unchanged inputs must keep the existing bigip_do.base without replacement"
  }
}

run "password_rotation_replaces_bigip_do" {
  command = apply

  variables {
    users = {
      cis = {
        password         = "placeholder-rotated-password"
        shell            = "none"
        partition_access = { "all-partitions" = "admin" }
      }
    }
  }

  # Because do_json is in ignore_changes, the new password can appear in state
  # ONLY if base_declaration_hash triggered replacement of bigip_do.base.
  assert {
    condition     = jsondecode(nonsensitive(bigip_do.base.do_json)).Common.cis.password == "placeholder-rotated-password"
    error_message = "rotating a password must change base_declaration_hash and replace bigip_do.base with the new declaration"
  }
}

run "non_secret_change_replaces_bigip_do_without_disturbing_partitions" {
  command = apply

  variables {
    dns = {
      name_servers = ["192.0.2.54"]
      search       = ["test.invalid"]
    }
    users = {
      cis = {
        password         = "placeholder-rotated-password"
        shell            = "none"
        partition_access = { "all-partitions" = "admin" }
      }
    }
  }

  assert {
    condition     = tolist(jsondecode(nonsensitive(bigip_do.base.do_json)).Common.myDns.nameServers) == tolist(["192.0.2.54"])
    error_message = "changing a non-secret field (DNS) must replace bigip_do.base with the updated declaration"
  }

  assert {
    condition     = output.partition_names == tolist(["kubernetes"])
    error_message = "partitions must remain intact when bigip_do.base is replaced"
  }
}

##################################################
# HA member: peer_gate stability across owner task UUID rotation
##################################################

run "ha_member_initial_apply" {
  command = apply

  variables {
    hostname         = "bigip-02.test.invalid"
    peer_ha_complete = "owner-task-uuid-1"
    ha = {
      role               = "member"
      local_password     = "placeholder-local-password"
      peer_address       = "192.0.2.10"
      peer_password      = "placeholder-peer-password"
      config_sync_ip     = "203.0.113.10"
      device_group_owner = "bigip-01.test.invalid"
      members            = ["bigip-01.test.invalid", "bigip-02.test.invalid"]
    }
  }

  assert {
    condition     = length(terraform_data.peer_gate) == 1
    error_message = "HA member must create peer_gate"
  }

  assert {
    condition     = terraform_data.peer_gate[0].output.ha == "owner-task-uuid-1"
    error_message = "peer_gate must record the owner's completion token on initial apply"
  }
}

run "ha_member_peer_gate_ignores_owner_uuid_rotation" {
  command = apply

  variables {
    hostname         = "bigip-02.test.invalid"
    peer_ha_complete = "owner-task-uuid-2"
    ha = {
      role               = "member"
      local_password     = "placeholder-local-password"
      peer_address       = "192.0.2.10"
      peer_password      = "placeholder-peer-password"
      config_sync_ip     = "203.0.113.10"
      device_group_owner = "bigip-01.test.invalid"
      members            = ["bigip-01.test.invalid", "bigip-02.test.invalid"]
    }
  }

  assert {
    condition     = terraform_data.peer_gate[0].output.ha == "owner-task-uuid-1"
    error_message = "a new owner DO task UUID must not trigger a spurious update on peer_gate"
  }
}

run "ha_member_device_trust_password_rotation_replaces_bigip_do" {
  command = apply

  variables {
    hostname         = "bigip-02.test.invalid"
    peer_ha_complete = "owner-task-uuid-2"
    ha = {
      role               = "member"
      local_password     = "placeholder-local-password"
      peer_address       = "192.0.2.10"
      peer_password      = "placeholder-peer-password-rotated"
      config_sync_ip     = "203.0.113.10"
      device_group_owner = "bigip-01.test.invalid"
      members            = ["bigip-01.test.invalid", "bigip-02.test.invalid"]
    }
  }

  assert {
    condition     = jsondecode(nonsensitive(bigip_do.base.do_json)).Common.deviceTrust.remotePassword == "placeholder-peer-password-rotated"
    error_message = "rotating DeviceTrust remotePassword on a member must trigger replacement of bigip_do.base"
  }
}
