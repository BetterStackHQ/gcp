# Vector config that forwards each Pub/Sub subscription to its Better Stack source.
# setup.sh builds the same config in vector_config(); test/vector_test.sh fails if the two differ.

variable "forwards" {
  description = "Forwards keyed by source ID (e.g. s4191)"
  type = map(object({
    project        = string
    subscription   = string
    ingesting_host = string
    source_token   = string
  }))
}

variable "batch_count" {
  type = number
}

locals {
  parse_vrl = <<-VRL
    parsed, err = parse_json(string!(.message))
    if err == null && is_object(parsed) {
      . = object!(parsed)
    }
    if exists(.timestamp) {
      .dt = del(.timestamp)
    }
    if is_string(.logName) {
      name, err = parse_regex(string!(.logName), r'^[^/]+/(?P<project>[^/]+)/logs/(?P<type>.+)$')
      if err == null {
        .logProject = name.project
        .logType = decode_percent(string!(name.type))
      }
    }
  VRL
}

output "json" {
  sensitive = true
  value = jsonencode({
    sources = { for id, f in var.forwards : "pubsub_${id}" => {
      type         = "gcp_pubsub"
      project      = f.project
      subscription = f.subscription
    } }
    transforms = { for id, f in var.forwards : "parse_${id}" => {
      type   = "remap"
      inputs = ["pubsub_${id}"]
      source = local.parse_vrl
    } }
    sinks = { for id, f in var.forwards : "betterstack_${id}" => {
      type             = "http"
      inputs           = ["parse_${id}"]
      method           = "post"
      uri              = "https://${f.ingesting_host}"
      encoding         = { codec = "json" }
      compression      = "gzip"
      auth             = { strategy = "bearer", token = f.source_token }
      batch            = { max_events = var.batch_count }
      acknowledgements = { enabled = true }
    } }
  })
}
