variable "acr_name" {
  type = string
}

variable "admin_ssh_public_key" {
  type = string
}

data "azurerm_client_config" "current" {}

import {
  to = module.rg.azurerm_resource_group.rg["rg1"]
  id = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${var.rgs["rg1"].name}"
}

module "acr" {
  depends_on          = [module.rg]
  source              = "../../modules/azure_container_registry"
  name                = var.acr_name
  resource_group_name = var.rgs["rg1"].name
  location            = var.rgs["rg1"].location
}

resource "azurerm_role_assignment" "vm_acr_pull" {
  for_each                         = var.virtual_machines
  scope                            = module.acr.id
  role_definition_name             = "AcrPull"
  principal_id                     = module.vms.principal_ids[each.key]
  skip_service_principal_aad_check = true
}

output "vm_ids" {
  value = module.vms.ids
}

output "acr_login_server" {
  value = module.acr.login_server
}
