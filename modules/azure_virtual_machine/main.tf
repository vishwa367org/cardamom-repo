variable "environment" {
  type = string
}

variable "admin_ssh_public_key" {
  type = string
}

resource "azurerm_network_interface" "nics" {
  for_each            = var.virtual_machines
  name                = each.value.nic_name
  location            = each.value.location
  resource_group_name = each.value.resource_group_name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = var.subnet_ids[each.value.subnet_key]
    public_ip_address_id          = data.azurerm_public_ip.pips[each.key].id
    private_ip_address_allocation = "Dynamic"
  }

  tags = { environment = var.environment }
}

resource "azurerm_network_security_group" "nsgs" {
  for_each            = var.virtual_machines
  name                = each.value.nsg_name
  location            = each.value.location
  resource_group_name = each.value.resource_group_name

  security_rule {
    name                       = "http"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_network_interface_security_group_association" "nsg_nic_association" {
  for_each                  = var.virtual_machines
  network_interface_id      = azurerm_network_interface.nics[each.key].id
  network_security_group_id = azurerm_network_security_group.nsgs[each.key].id
}

resource "azurerm_linux_virtual_machine" "vms" {
  for_each   = var.virtual_machines
  depends_on = [azurerm_network_interface_security_group_association.nsg_nic_association]

  name                            = each.value.vm_name
  location                        = each.value.location
  resource_group_name             = each.value.resource_group_name
  size                            = each.value.vm_size
  disk_controller_type            = each.value.disk_controller_type
  disable_password_authentication = true
  admin_username                  = each.value.admin_username
  network_interface_ids           = [azurerm_network_interface.nics[each.key].id]
  custom_data                     = base64encode(file("${path.module}/cloud-init.yaml"))

  lifecycle {
    # cloud-init is a first-boot configuration. Maintain existing VMs in place.
    ignore_changes = [custom_data]
  }

  admin_ssh_key {
    username   = each.value.admin_username
    public_key = var.admin_ssh_public_key
  }

  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "minimal"
    version   = "latest"
  }
}

output "principal_ids" {
  value = { for key, vm in azurerm_linux_virtual_machine.vms : key => vm.identity[0].principal_id }
}

output "ids" {
  value = { for key, vm in azurerm_linux_virtual_machine.vms : key => vm.id }
}
