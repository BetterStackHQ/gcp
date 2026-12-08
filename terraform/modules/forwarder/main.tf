# One Vector instance on a Cloud Run worker pool that forwards the Pub/Sub subscriptions of many sources to
# Better Stack. The root module creates one with its own source; call this module directly to share one forwarder
# between sources of several projects (see the module README).

terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.37"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.9"
    }
  }
}

variable "project_id" {
  type        = string
  description = "Project of the forwarder and of the sources' Pub/Sub subscriptions"
}

variable "region" {
  type        = string
  description = "Region of the Cloud Run worker pool"
}

variable "batch_count" {
  type        = number
  default     = 100
  description = "Log entries per request to Better Stack"
}

variable "forwards" {
  description = "Sources to forward, keyed by source ID (the `forward` output of the root module)"
  sensitive   = true
  type = map(object({
    subscription   = string
    ingesting_host = string
    source_token   = string
  }))
}

locals {
  name         = "betterstack-logs-forwarder"
  vector_image = "timberio/vector:0.63.0-debian"
  # Cloud Run allows 32 KB per environment variable.
  max_encoded_bytes = 30000
  encoded_config    = base64gzip(module.vector_config.json)
}

# Not turned off on destroy: the customer may use these APIs for other things.
resource "google_project_service" "apis" {
  for_each           = toset(["iam.googleapis.com", "pubsub.googleapis.com", "run.googleapis.com", "secretmanager.googleapis.com"])
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_service_account" "vector" {
  project      = var.project_id
  account_id   = "betterstack-vector"
  display_name = "Better Stack Vector log forwarder"
  depends_on   = [google_project_service.apis]
}

resource "google_pubsub_subscription_iam_member" "vector" {
  for_each     = nonsensitive(toset(keys(var.forwards)))
  project      = var.project_id
  subscription = var.forwards[each.key].subscription
  role         = "roles/pubsub.subscriber"
  member       = "serviceAccount:${google_service_account.vector.email}"
}

module "vector_config" {
  source      = "../vector-config"
  batch_count = var.batch_count
  forwards = { for id, f in var.forwards : id => {
    project        = var.project_id
    subscription   = f.subscription
    ingesting_host = f.ingesting_host
    source_token   = f.source_token
  } }
}

# The config holds the source tokens, so it goes to Secret Manager, not to an environment variable.
resource "google_secret_manager_secret" "config" {
  project   = var.project_id
  secret_id = "betterstack-logs-forwarder-config"
  # Stored in the forwarder's region only: orgs with a resource location policy refuse automatic replication.
  replication {
    user_managed {
      replicas {
        location = var.region
      }
    }
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "config" {
  secret      = google_secret_manager_secret.config.id
  secret_data = local.encoded_config

  lifecycle {
    precondition {
      condition     = length(local.encoded_config) <= local.max_encoded_bytes
      error_message = "The log forwarder config is over ${local.max_encoded_bytes} bytes encoded. Split the sources between two forwarder projects."
    }
  }
}

resource "google_secret_manager_secret_iam_member" "vector" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.config.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.vector.email}"
}

# In a new project, a worker pool created seconds after the Cloud Run API is turned on, or after its service account
# gets its grants, fails with an internal error.
resource "time_sleep" "ready" {
  create_duration = "60s"
  depends_on = [
    google_project_service.apis,
    google_pubsub_subscription_iam_member.vector,
    google_secret_manager_secret_iam_member.vector,
  ]
}

resource "google_cloud_run_v2_worker_pool" "vector" {
  project             = var.project_id
  name                = local.name
  location            = var.region
  deletion_protection = false

  scaling {
    manual_instance_count = 1
  }

  template {
    service_account = google_service_account.vector.email

    containers {
      image = local.vector_image
      # Worker pools can't mount secrets as files, so the config arrives gzipped and base64-encoded in
      # $BETTERSTACK_VECTOR_CONFIG and is written out first.
      command = ["sh"]
      args    = ["-c", "printf \"%s\" \"$BETTERSTACK_VECTOR_CONFIG\" | base64 -d | gunzip > /tmp/vector.json && exec vector --config /tmp/vector.json"]
      env {
        name = "BETTERSTACK_VECTOR_CONFIG"
        value_source {
          secret_key_ref {
            secret = google_secret_manager_secret.config.secret_id
            # Pinned, not "latest": a changed config then makes a new revision, which restarts Vector.
            version = google_secret_manager_secret_version.config.version
          }
        }
      }
      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }
    }
  }

  depends_on = [time_sleep.ready]
}

output "name" {
  description = "Cloud Run worker pool that forwards the logs"
  value       = google_cloud_run_v2_worker_pool.vector.name
}
