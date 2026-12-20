variable "virtual_machines" {
  
}

variable "subnet_ids" {
  type        = map(string)
  description = "Managed subnet IDs keyed by the subnet keys used by virtual machines."
}