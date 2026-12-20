terraform {
  required_version = ">= 1.13.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }
  }

  backend "s3" {
    use_lockfile = true
    encrypt      = true
  }

  # OpenTofu-native client-side state & plan encryption at rest (see ADR-001)
  encryption {
    key_provider "pbkdf2" "state_key" {
      passphrase = var.state_passphrase
    }

    method "aes_gcm" "default" {
      keys = key_provider.pbkdf2.state_key
    }

    state {
      method   = method.aes_gcm.default
      enforced = true
    }

    plan {
      method   = method.aes_gcm.default
      enforced = true
    }
  }
}

provider "aws" {
  region = var.aws_region

  default_tags {
    tags = {
      Project     = "MedCloud"
      Environment = "secondary-standby"
      ManagedBy   = "OpenTofu"
      Owner       = "platform"
      CostCenter  = "medcloud-dr"
    }
  }
}