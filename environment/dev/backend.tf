terraform {
  backend "azurerm" {
    key              = "dev.tfstate"
    use_oidc         = true
    use_azuread_auth = true
  }
}
