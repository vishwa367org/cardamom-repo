rgs = {
  rg1 = {
    name     = "cardamom-rg"
    location = "centralus"
  }
}

public_ips = {
  ip1 = {
    name                = "frontend-ip"
    resource_group_name = "cardamom-rg"
    location            = "centralus"
    allocation_method   = "Static"
  }
}

vnets = {
  vnet1 = {
    name                = "cardamom_vnet"
    location            = "centralus"
    resource_group_name = "cardamom-rg"
    address_space       = ["10.0.0.0/16"]
  }
}

subnets = {
  subnet1 = {
    name                 = "frontend_subnet"
    resource_group_name  = "cardamom-rg"
    virtual_network_name = "cardamom_vnet"
    address_prefixes     = ["10.0.1.0/24"]
  }
}

virtual_machines = {
  vm1 = {
    vm_name              = "frontend-vm"
    vm_size              = "Standard_F1als_v7"
    admin_username       = "adminuser"
    nsg_name             = "frontend_nsg"
    nic_name             = "frontend_nic"
    location             = "centralus"
    resource_group_name  = "cardamom-rg"
    subnet_key           = "subnet1"
    public_ip_name       = "frontend-ip"
    disk_controller_type = "NVMe"
  }
}
