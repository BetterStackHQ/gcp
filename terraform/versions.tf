terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
      # 6.36 added google_cloud_run_v2_worker_pool
      version = ">= 6.36"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9"
    }
    # Not used by this module any more. Kept so Terraform can remove the Dataflow job of earlier versions.
    google-beta = {
      source  = "hashicorp/google-beta"
      version = ">= 6.0"
    }
  }
}
