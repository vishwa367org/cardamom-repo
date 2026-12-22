module "rg" {
  source = "../../modules/azure_resource_group"
  rg     = var.rgs
}

module "pips" {
  depends_on = [module.rg]
  source     = "../../modules/azure_public_ip"
  public_ips = var.public_ips
}

module "vnet" {
  depends_on = [module.rg]
  source     = "../../modules/azure_virtual_network"
  vnets      = var.vnets
}

module "subnets" {
  depends_on = [module.vnet]
  source     = "../../modules/azure_subnet"
  subnets    = var.subnets
}

module "vms" {
  depends_on           = [module.pips]
  source               = "../../modules/azure_virtual_machine"
  virtual_machines     = var.virtual_machines
  subnet_ids           = module.subnets.subnet_ids
  environment          = "dev"
  admin_ssh_public_key = var.admin_ssh_public_key
}
