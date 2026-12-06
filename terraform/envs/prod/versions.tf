terraform {
  # 1.11+: write-only атрибути (value_wo) — секрети з SSM не потрапляють у state.
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    # 3.7+: ephemeral random_password (значення живе лише під час plan/apply).
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}
