terraform {
  # 1.7 is the first release whose `terraform test` can mock providers, which the unit tests need.
  required_version = ">= 1.7"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0, < 9.0"
    }
  }
}

# This module has no provider block, so it can be called with count, for_each and depends_on, and uses
# the caller's credentials. See examples/basic.
