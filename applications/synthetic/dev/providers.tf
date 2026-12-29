provider "aws" {
  region              = local.shared.primary_region
  allowed_account_ids = [local.shared.account_id]
}
