run "lists_the_regions" {
  command = plan

  variables {
    appliances = { us-east-2 = { a = "198.51.100.9" }, eu-central-3 = { a = "203.0.113.7", b = "203.0.113.8" } }
  }

  assert {
    condition     = jsonencode(output.regions) == jsonencode(["eu-central-3", "us-east-2"])
    error_message = "regions should be the sorted region labels."
  }
}

run "sends_each_regions_machines_to_the_vault_phase" {
  command = plan

  variables {
    appliances = { eu-central-3 = { b = "203.0.113.8", a = "203.0.113.7" } }
  }

  assert {
    condition     = jsonencode(output.vault_input) == jsonencode({ appliance_machines = { eu-central-3 = ["a", "b"] } })
    error_message = "The vault phase should receive each region's machines, sorted."
  }
}

run "admits_every_machine_at_the_signer" {
  command = plan

  variables {
    appliances = { eu-central-3 = { a = "203.0.113.7", b = "172.255.232.182" } }
  }

  assert {
    condition     = jsonencode(output.signer_sources) == jsonencode({ eu-central-3-a = "203.0.113.7", eu-central-3-b = "172.255.232.182" })
    error_message = "The signer should admit each machine's address, keyed by machine."
  }
}

# The apps root keeps distinct addresses, so a shared one yields one rule value.
run "keeps_both_machines_behind_a_shared_address" {
  command = plan

  variables {
    appliances = { us-east-2 = { a = "198.51.100.9", b = "198.51.100.9" } }
  }

  assert {
    condition     = jsonencode(output.signer_sources) == jsonencode({ us-east-2-a = "198.51.100.9", us-east-2-b = "198.51.100.9" })
    error_message = "Both machines behind one address should be listed."
  }
}

run "admits_nothing_without_appliances" {
  command = plan

  variables {
    appliances = {}
  }

  assert {
    condition     = length(output.signer_sources) == 0
    error_message = "A stage with no appliances should admit no address."
  }
}
