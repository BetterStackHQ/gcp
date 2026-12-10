# Better Stack GCP Integration

This repository holds two independent setups for connecting GCP to Better Stack:

- **[Log and metrics ingestion](#log-and-metrics-ingestion)** sends a project's or organization's logs and metrics to Better Stack, with `setup.sh` or the Terraform module.
- **[AI SRE](#ai-sre)** gives Better Stack AI SRE read-only access to one project, with `ai-sre-setup.sh`.

## Repository Structure

| Directory | Description |
|-----------|-------------|
| [setup.sh](setup.sh) | Bash setup script for quick deployment |
| [ai-sre-setup.sh](ai-sre-setup.sh) | Bash setup script for Better Stack AI SRE's read-only access ([AI SRE](#ai-sre)) |
| [terraform/](terraform/README.md) | Terraform module for infrastructure-as-code deployment |

## Log and metrics ingestion

### Getting Started

To get started with Better Stack on GCP, [create a new GCP Source in Better Stack](https://telemetry.betterstack.com/team/sources/new?platform=gcp) and note the **ingesting host** and **source token** from the source configuration.

For deployment, choose either the [setup script](#setup-script) or the [Terraform module](#terraform).

### Ingested Data

When you deploy the integration you get:

- Automatic ingestion of all GCP Cloud Logging entries into Better Stack.
- Automatic ingestion of Cloud Monitoring metrics (compute, networking, storage, and more).
- Support for org-level deployment covering all projects, including future ones.
- Remote log filter management — configure which logs are forwarded without redeploying.

### Setup Script

The fastest way to deploy. Requires the [gcloud CLI](https://cloud.google.com/sdk/docs/install).

```bash
# Org mode (all projects, including future ones):
./setup.sh \
  --project=my-project \
  --org-id=123456789 \
  --source-token=YOUR_SOURCE_TOKEN \
  --ingesting-host=s4191.g1.betterstackdata.com \
  --region=europe-west1

# Project mode (single project only):
./setup.sh \
  --project=my-project \
  --source-token=YOUR_SOURCE_TOKEN \
  --ingesting-host=s4191.g1.betterstackdata.com \
  --region=europe-west1
```

`--region` is required: the GCP region of the Cloud Run worker pool that forwards logs. Run the script without it to see the supported regions.

#### Optional arguments

| Argument | Default | Description |
|----------|---------|-------------|
| `--forwarder-project` | `--project` | Project for the Pub/Sub topic and the log forwarder. See [Many projects, one forwarder](#many-projects-one-forwarder). |
| `--batch-count` | `100` | Log entries per batch sent to Better Stack |

#### Many projects, one forwarder

Each forwarder project runs one log forwarder, which serves every source set up with it. Running the script for another source in the same project adds that source to the forwarder.

To forward the logs of many projects with one forwarder, pick a central project and pass it to every run:

```bash
./setup.sh --project=project-a --forwarder-project=central-project \
  --source-token=TOKEN_A --ingesting-host=HOST_A --region=europe-west1
./setup.sh --project=project-b --forwarder-project=central-project \
  --source-token=TOKEN_B --ingesting-host=HOST_B --region=europe-west1
```

Each project keeps its log sink, which writes to a topic in the central project. One forwarder holds about 400 sources. Run the script for one source at a time per forwarder project: two runs at the same time can overwrite each other's change to the forwarder.

The forwarder runs in one region. A later run with another `--region` stops and names the forwarder's region.

A source set up with Dataflow joins a central forwarder without a gap: run the script with `--forwarder-project`, and the forwarder reads the source's existing subscription where it is.

To move a source from one forwarder to another, remove it with `--teardown` first. The script stops with the exact command if you try to move it directly. Logs written between the two runs are not forwarded.

#### Teardown

```bash
./setup.sh --teardown \
  --project=my-project \
  --ingesting-host=s4191.g1.betterstackdata.com \
  --region=europe-west1 \
  --org-id=123456789
```

Teardown removes one source. Pass the same `--forwarder-project` as the setup, if you used one. The forwarder keeps running for its other sources, and goes with the last one. The integration service account, its roles and the WIF pool stay while other Better Stack sinks use them.

### Terraform

See the [Terraform module README](terraform/README.md) for full usage and variable reference.

```hcl
module "betterstack" {
  source         = "github.com/BetterStackHQ/gcp//terraform?ref=v2.0.1"
  project_id     = "my-project"
  org_id         = "123456789"
  source_token   = var.source_token
  ingesting_host = var.ingesting_host
}
```

Pin the module to a release with `?ref=`, so a new release changes nothing until you choose it. `v1.0.0` is the last release that forwards logs with Dataflow.

### What Gets Created

- **Service accounts** — `betterstack-integration` (metrics and log sink management, impersonated by Better Stack via WIF) and `betterstack-vector` (runs the log forwarder, with access only to its subscriptions and its config secret).
- **Workload Identity Federation** — cross-project authentication using short-lived tokens. No static keys.
- **Log sink** — captures Cloud Logging entries and routes them to Pub/Sub. Supports org-level or project-level scope.
- **Pub/Sub topic + subscription** — buffered log delivery between the sink and the forwarding pipeline.
- **Log forwarder** — a [Vector](https://vector.dev) instance on a Cloud Run worker pool (1 vCPU, 512 MiB) that batches log entries from Pub/Sub and sends them to Better Stack. It acknowledges a message only after Better Stack accepts it. Logs Better Stack refuses, for example after their source was deleted, stay in Pub/Sub and are sent again until they expire after 7 days. To stop that, remove the source with `--teardown`. In our test, one instance forwarded 600,000 log entries of 1 KB in about 4 minutes, at under 20% CPU. That is at least 2.5 MB per second, or about 200 GB a day. Above that, logs wait in Pub/Sub and arrive later.
- **Secret** — the Vector config of all the forwarder's sources, which holds their tokens, in Secret Manager.

### Upgrading from Dataflow

Earlier versions forwarded logs with a Dataflow job, which costs much more. Run the setup script again with the same arguments, or add `--forwarder-project` to use a central forwarder. It deploys the Vector forwarder, which reads the existing subscription, and then drains the Dataflow job, in whichever region it runs. No logs are lost. The `betterstack-dataflow` service account stays until you run the teardown.

### Alerting on a stopped forwarder

If the forwarder stops, logs wait in Pub/Sub, and Better Stack can't tell. To find out, add a Cloud Monitoring alert on `pubsub.googleapis.com/subscription/oldest_unacked_message_age` for the `betterstack-logs-pull-*` subscriptions, for example when it's over 10 minutes. Logs that wait longer than 7 days expire.

### Prerequisites

The user running the setup needs:

- **Project-level**: `roles/owner` on the GCP project. `roles/editor` isn't enough: it can't change IAM policies.
- **Org-level** (only if deploying with `--org-id`): `roles/resourcemanager.organizationAdmin` and `roles/logging.configWriter` on the organization. Organization Administrator alone can't create the org-level log sink.

### Log Filter Management

After deployment, Better Stack can remotely configure which logs are forwarded by updating the Logging filter from your source's
settings page.

## AI SRE

`ai-sre-setup.sh` gives Better Stack AI SRE read-only access to one GCP project. It's separate from the ingestion setup and never changes its resources.

### Getting Started

In Better Stack, go to AI SRE → Integrations → GCP and add an integration for your project. Copy the setup command it shows and run it as an owner of the project, for example in [Cloud Shell](https://shell.cloud.google.com):

```bash
curl -fsSL https://raw.githubusercontent.com/BetterStackHQ/gcp/main/ai-sre-setup.sh | bash -s -- --ai-sre YOUR_TOKEN --project my-project
```

It takes a few minutes, because GCP needs time to apply the new access and the script waits for it. When it finishes, the integration in Better Stack turns **Active**.

If the script stops with an error, fix what it says and run the same command again. It picks up where it stopped.

### What Gets Created

- **Workload identity pool** `betterstack-ai-sre-pool`, with one identity provider per integration (`betterstack-ai-sre-<8 hex>`). A provider accepts only Better Stack's AI SRE identity, and only for its own integration.
- **Service account** `betterstack-ai-sre`, which Better Stack uses through short-lived tokens. No keys are created. It gets these roles on the project: `roles/logging.viewer`, `roles/monitoring.viewer`, `roles/run.viewer`, `roles/container.viewer`, `roles/cloudtrace.user`, `roles/errorreporting.viewer`, `roles/browser` and `roles/mcp.toolUser`.
- **APIs** `iam`, `iamcredentials`, `sts` and `logging`, enabled if they're off.

### Prerequisites

- `roles/owner` on the project. `roles/editor` isn't enough: it can't change IAM policies.
- `gcloud`, `curl` and `python3`. Cloud Shell has all of them.

### Removal

Removing the integration in Better Stack ends its access, and the confirmation shows the command that removes what the script created. Run it as an owner of the project:

```bash
curl -fsSL https://raw.githubusercontent.com/BetterStackHQ/gcp/main/ai-sre-setup.sh | bash -s -- \
  --ai-sre-remove betterstack-ai-sre-1a2b3c4d --project my-project
```
