data "google_project" "project" {
  project_id = var.project_id
}

locals {
  sa_account_id    = "betterstack-integration"
  org_mode         = var.org_id != null
  source_id        = split(".", var.ingesting_host)[0]
  sink_name        = "betterstack-logs-sink-${local.source_id}"
  topic_name       = "betterstack-logs-${local.source_id}"
  topic_deadletter = "betterstack-logs-deadletter-${local.source_id}"
  sub_name         = "betterstack-logs-pull-${local.source_id}"
  # The topic and subscription live where the forwarder reads them.
  forwarder_project = coalesce(var.forwarder_project_id, var.project_id)
  forward = {
    (local.source_id) = {
      subscription   = google_pubsub_subscription.pull.name
      ingesting_host = var.ingesting_host
      source_token   = var.source_token
    }
  }

  apis = [
    "serviceusage.googleapis.com",
    "iam.googleapis.com",
    # No longer used here. Removing it would make Terraform turn the API off, which stops the customer's own Dataflow jobs.
    "dataflow.googleapis.com",
    "pubsub.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "compute.googleapis.com",
    "cloudasset.googleapis.com",
    "iamcredentials.googleapis.com",
  ]

  iam_roles = [
    "roles/monitoring.viewer",
    "roles/compute.viewer",
    "roles/cloudasset.viewer",
    "roles/browser",
    "roles/logging.configWriter",
    "roles/logging.viewer",
    "roles/pubsub.editor",
  ]
}

# --- APIs ---

resource "google_project_service" "apis" {
  for_each = toset(local.apis)
  project  = var.project_id
  service  = each.value
}

# --- Service Account ---

resource "google_service_account" "betterstack" {
  project      = var.project_id
  account_id   = local.sa_account_id
  display_name = "Better Stack Integration"
  depends_on   = [google_project_service.apis]
}

# --- IAM roles (org-level or project-level) ---

resource "google_organization_iam_member" "org_roles" {
  for_each = local.org_mode ? toset(local.iam_roles) : toset([])
  org_id   = var.org_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.betterstack.email}"
}

resource "google_project_iam_member" "project_roles" {
  for_each = local.org_mode ? toset([]) : toset(local.iam_roles)
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.betterstack.email}"
}

# --- Workload Identity Federation ---

resource "google_iam_workload_identity_pool" "betterstack" {
  project                   = var.project_id
  workload_identity_pool_id = "betterstack-pool"
  display_name              = "Better Stack Integration"
  depends_on                = [google_project_service.apis]
}

resource "google_iam_workload_identity_pool_provider" "betterstack" {
  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.betterstack.workload_identity_pool_id
  workload_identity_pool_provider_id = "betterstack-provider"

  oidc {
    issuer_uri        = "https://accounts.google.com"
    allowed_audiences = ["https://iam.googleapis.com/${google_iam_workload_identity_pool.betterstack.name}/providers/betterstack-provider"]
  }

  attribute_mapping = {
    "google.subject"     = "assertion.sub"
    "attribute.sa_email" = "assertion.email"
  }

  attribute_condition = "assertion.email=='${var.betterstack_sa_email}'"
}

resource "google_service_account_iam_member" "wif_impersonation" {
  service_account_id = google_service_account.betterstack.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.betterstack.name}/attribute.sa_email/${var.betterstack_sa_email}"
}

# --- Pub/Sub (in the forwarder project) ---

# Not turned off on destroy: the forwarder project may be shared with other sources.
# Better Stack checks the connection through Cloud Resource Manager, which bills the call to this project.
# Kept on at destroy: gcloud and Terraform use it too.
resource "google_project_service" "resource_manager" {
  project            = var.project_id
  service            = "cloudresourcemanager.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "forwarder_pubsub" {
  count              = local.forwarder_project == var.project_id ? 0 : 1
  project            = local.forwarder_project
  service            = "pubsub.googleapis.com"
  disable_on_destroy = false
}

resource "google_pubsub_topic" "logs" {
  project    = local.forwarder_project
  name       = local.topic_name
  depends_on = [google_project_service.apis, google_project_service.forwarder_pubsub]
}

resource "google_pubsub_topic" "deadletter" {
  project    = local.forwarder_project
  name       = local.topic_deadletter
  depends_on = [google_project_service.apis, google_project_service.forwarder_pubsub]
}

resource "google_pubsub_subscription" "pull" {
  project              = local.forwarder_project
  name                 = local.sub_name
  topic                = google_pubsub_topic.logs.id
  ack_deadline_seconds = 60
}

# --- Log sink (org-level or project-level) ---

resource "google_logging_organization_sink" "org_sink" {
  count            = local.org_mode ? 1 : 0
  name             = local.sink_name
  org_id           = var.org_id
  destination      = "pubsub.googleapis.com/${google_pubsub_topic.logs.id}"
  include_children = true
  filter           = var.log_filter

  exclusions {
    name   = "exclude-betterstack-dataflow"
    filter = "resource.type=\"dataflow_step\" AND resource.labels.job_name=~\"^betterstack-logs-\""
  }

  exclusions {
    name   = "exclude-betterstack-vector"
    filter = "resource.type=\"cloud_run_worker_pool\" AND resource.labels.worker_pool_name=~\"^betterstack-logs-\""
  }

  # Filter and exclusions are managed remotely via the Logging API after initial setup.
  # Ignore changes so Terraform doesn't revert remote filter reconfiguration.
  lifecycle {
    ignore_changes = [filter, exclusions]
  }
}

resource "google_logging_project_sink" "project_sink" {
  count       = local.org_mode ? 0 : 1
  name        = local.sink_name
  project     = var.project_id
  destination = "pubsub.googleapis.com/${google_pubsub_topic.logs.id}"
  filter      = var.log_filter

  exclusions {
    name   = "exclude-betterstack-dataflow"
    filter = "resource.type=\"dataflow_step\" AND resource.labels.job_name=~\"^betterstack-logs-\""
  }

  exclusions {
    name   = "exclude-betterstack-vector"
    filter = "resource.type=\"cloud_run_worker_pool\" AND resource.labels.worker_pool_name=~\"^betterstack-logs-\""
  }

  # Filter and exclusions are managed remotely via the Logging API after initial setup.
  # Ignore changes so Terraform doesn't revert remote filter reconfiguration.
  lifecycle {
    ignore_changes = [filter, exclusions]
  }
}

resource "google_pubsub_topic_iam_member" "sink_writer" {
  project = local.forwarder_project
  topic   = google_pubsub_topic.logs.name
  role    = "roles/pubsub.publisher"
  member  = local.org_mode ? google_logging_organization_sink.org_sink[0].writer_identity : google_logging_project_sink.project_sink[0].writer_identity
}

# --- Log forwarder ---

module "forwarder" {
  count       = var.create_forwarder ? 1 : 0
  source      = "./modules/forwarder"
  project_id  = local.forwarder_project
  region      = var.region
  batch_count = var.batch_count
  forwards    = local.forward
}
