# Better Stack GCP Integration — Terraform Module

Sets up metrics access and log forwarding for your GCP project or organization.

## What this creates

- **Service account** (`betterstack-integration`) with read roles for
  metrics, compute metadata, and resource discovery
- **Cross-account impersonation** so Better Stack can use short-lived tokens
  (no static keys)
- **Log sink** that captures logs and routes them to Pub/Sub
- **Pub/Sub topic + pull subscription** for log delivery
- **Log forwarder**: a [Vector](https://vector.dev) instance on a Cloud Run
  worker pool that batches logs and forwards them to Better Stack, with its
  config (which holds the source token) in Secret Manager

Two modes:
- **Org mode** (`org_id` set): org-level IAM roles + org-level log sink covering
  all projects (including future ones)
- **Project mode** (`org_id` omitted): project-level IAM roles + project-level
  log sink (single project only)

## Usage

```hcl
# Org mode (all projects):
module "betterstack" {
  source        = "github.com/BetterStackHQ/gcp//terraform"
  project_id    = "my-project"
  org_id        = "123456789"
  source_token  = "<source-token>"
  ingesting_host = "<ingesting-host>"
}

# Project mode (single project only):
module "betterstack" {
  source        = "github.com/BetterStackHQ/gcp//terraform"
  project_id    = "my-project"
  source_token  = "<source-token>"
  ingesting_host = "<ingesting-host>"
}
```

## Connecting the source with Terraform

The `source_token` and `ingesting_host` above come from a Better Stack source, and the `project_id` / `project_number` outputs have to be configured back in Better Stack.

Both handoffs can be Terraform-managed with the [Better Stack Telemetry provider](https://registry.terraform.io/providers/BetterStackHQ/logtail/latest),
so the whole integration applies in a single run. See [Connecting a GCP project to a source](https://registry.terraform.io/providers/BetterStackHQ/logtail/latest/docs/guides/connect-gcp-project) for details.

## Variables

| Name | Description | Required | Default |
|------|-------------|----------|---------|
| `project_id` | GCP project ID where resources are created | Yes | — |
| `org_id` | GCP org ID. If set: org-level. If omitted: project-level. | No | `null` |
| `source_token` | Better Stack source token | Yes | — |
| `ingesting_host` | Better Stack ingestion host | Yes | — |
| `betterstack_sa_email` | Better Stack SA email for impersonation | No | `gcp-integration@better-stack.iam.gserviceaccount.com` |
| `region` | GCP region of the Cloud Run worker pool that forwards logs | No | `europe-west1` |
| `batch_count` | Log entries per batch | No | `100` |

## Outputs

| Name | Description |
|------|-------------|
| `project_id` | GCP project ID (configure in Better Stack) |
| `project_number` | GCP project number (configure in Better Stack) |
| `service_account_email` | Customer SA email impersonated by Better Stack |
| `forwarder_name` | Cloud Run worker pool that forwards logs |
| `dataflow_job_id` | Deprecated, always `null` |
| `log_sink_name` | Log sink name |
| `log_sink_mode` | `organization` or `project` |
| `wif_pool_name` | Full resource name of the WIF pool |

## Upgrading from Dataflow

Earlier versions forwarded logs with a Dataflow job. On the next `terraform apply`,
Terraform creates the Vector worker pool and cancels the Dataflow job. A cancel
can drop the few seconds of logs the job holds. To lose none, drain the job first:

```bash
gcloud dataflow jobs drain JOB_ID --region=REGION --project=PROJECT
```

Terraform does not change the exclusions of an existing log sink, because they are
managed remotely. Add the exclusion that keeps the forwarder's own logs out of the sink:

```bash
gcloud logging sinks update betterstack-logs-sink-SOURCE_ID --project=PROJECT \
  --add-exclusion='name=exclude-betterstack-vector,filter=resource.type="cloud_run_worker_pool" AND resource.labels.worker_pool_name=~"^betterstack-logs-"'
```

The module needs the `google` provider 6.37 or later.

## Prerequisites

The user running `terraform apply` needs:

- **Project-level**: `roles/owner` on the project. `roles/editor` isn't enough: it can't change IAM policies.
- **Org-level** (only if `org_id` is set): `roles/resourcemanager.organizationAdmin`

## Teardown

```bash
terraform destroy
```
