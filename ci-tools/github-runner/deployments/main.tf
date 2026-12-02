

variable "region" {
  type = string
}

variable "zone" {
  type = string
}

variable "project_id" {
  type = string
}

variable "github_app_id" {
  type = number
}

variable "github_org" {
  type = string
}

data "google_compute_zones" "available" {
  project    = var.project_id
  region     = var.region
  status     = "UP"
  depends_on = [google_project_service.enabled_apis]
}

locals {
  cf_env_vars = {
    GCP_ZONE      = var.zone
    GCP_ZONES     = join(",", data.google_compute_zones.available.names)
    GCP_REGION    = var.region
    GCP_PROJECT   = var.project_id
    GITHUB_APP_ID = var.github_app_id
    GITHUB_ORG    = var.github_org
  }
}

terraform {
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "4.77.0"
    }
  }
  backend "gcs" {
    prefix = "terraform/state"
  }
}

//////////////// Service accounts

resource "google_service_account" "vm_maintenance_scheduler" {
  account_id = "vm-maintenance-scheduler"
}
resource "google_service_account" "vm_creator" {
  account_id = "vm-creator"
}
resource "google_service_account" "webhook_receiver" {
  account_id = "webhook-receiver"
}
resource "google_service_account" "bitstream_writer" {
  account_id = "bitstream-writer"
}

resource "google_service_account" "ai_runner" {
  account_id = "ai-runner"
}

resource "google_service_account" "reporter" {
  account_id = "reporter"
}
// Delete the cruft
resource "google_project_default_service_accounts" "delete_default_service_accounts" {
  project = var.project_id
  action  = "DELETE"
}

provider "google" {
  project = var.project_id
}

resource "google_project_service" "enabled_apis" {
  for_each = toset([
    "aiplatform.googleapis.com",
    "cloudbuild.googleapis.com",
    "cloudfunctions.googleapis.com",
    "cloudscheduler.googleapis.com",
    "cloudtasks.googleapis.com",
    "compute.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
    "storage.googleapis.com",
  ])
  project = var.project_id
  service = each.key
}

//////////////// Bitstream Bucket

resource "google_storage_bucket" "bitstreams" {
  project                     = var.project_id
  name                        = "${var.project_id}-bitstreams"
  location                    = "US"
  force_destroy               = false
  uniform_bucket_level_access = true
  depends_on                  = [google_project_service.enabled_apis]
}

resource "google_storage_bucket_iam_binding" "bitstreams_public_reader" {
  bucket = google_storage_bucket.bitstreams.name
  role   = "roles/storage.objectViewer"
  members = [
    "allUsers",
    "serviceAccount:${google_service_account.bitstream_writer.email}",
  ]
}

resource "google_storage_bucket_iam_binding" "bitstreams_writer_creator" {
  bucket = google_storage_bucket.bitstreams.name
  role   = "roles/storage.objectCreator"
  members = [
    "serviceAccount:${google_service_account.bitstream_writer.email}",
  ]
}

//////////////// Reports Bucket

resource "google_storage_bucket" "caliptra_reports" {
  project                     = var.project_id
  name                        = "${var.project_id}-caliptra-reports"
  location                    = "US"
  force_destroy               = false
  uniform_bucket_level_access = true
  depends_on                  = [google_project_service.enabled_apis]
}

resource "google_storage_bucket_iam_binding" "reports_reader" {
  bucket = google_storage_bucket.caliptra_reports.name
  role   = "roles/storage.objectViewer"
  members = [
    "allUsers",
    "user:clundin@google.com",
    "user:cmacd@google.com",
    "user:ttrippel@google.com",
  ]
}

resource "google_storage_bucket_iam_binding" "reports_writer" {
  bucket = google_storage_bucket.caliptra_reports.name
  role   = "roles/storage.objectAdmin"
  members = [
    "serviceAccount:${google_service_account.reporter.email}",
  ]
}

//////////////// Embargoed Reports Bucket

resource "google_storage_bucket" "caliptra_reports_embargoed" {
  project                     = var.project_id
  name                        = "${var.project_id}-caliptra-reports-embargoed"
  location                    = "US"
  force_destroy               = false
  uniform_bucket_level_access = true
  depends_on                  = [google_project_service.enabled_apis]
}

resource "google_storage_bucket_iam_binding" "reports_embargoed_reader" {
  bucket = google_storage_bucket.caliptra_reports_embargoed.name
  role   = "roles/storage.objectViewer"
  members = [
    "user:clundin@google.com",
    "user:cmacd@google.com",
    "user:jhand@google.com",
    "user:zhalvorsen@google.com",
  ]
}

resource "google_storage_bucket_iam_binding" "reports_embargoed_writer" {
  bucket = google_storage_bucket.caliptra_reports_embargoed.name
  role   = "roles/storage.objectAdmin"
  members = [
    "serviceAccount:${google_service_account.reporter.email}",
  ]
}

//////////////// Secrets

// To avoid leaking the secret contents in tfstate, the secret "version"
// must be manually deployed with "gcloud secrets add"

resource "google_secret_manager_secret" "github_webhook" {
  secret_id = "caliptra-gce-ci-github-webhook-secret-txt"
  replication {
    automatic = true
  }
  depends_on = [google_project_service.enabled_apis]
}
resource "google_secret_manager_secret" "github_private_key" {
  secret_id = "caliptra-gce-ci-github-private-key-pem"
  replication {
    automatic = true
  }
  depends_on = [google_project_service.enabled_apis]
}

// To avoid leaking the secret contents in tfstate, the secret "version"
// must be manually deployed

//////////////// Cloud Functions Source Code

resource "random_uuid" "cf_upload_bucket_suffix" {
}
resource "google_storage_bucket" "cf_upload_bucket" {
  project                     = var.project_id
  name                        = "cf-uploads-${random_uuid.cf_upload_bucket_suffix.result}"
  location                    = var.region
  force_destroy               = true
  uniform_bucket_level_access = true

  lifecycle_rule {
    condition {
      age = 1
    }
    action {
      type = "Delete"
    }
  }
}
data "archive_file" "cf_source_archive" {
  type        = "zip"
  output_path = "artifacts/cf_source.zip"
  source_dir  = "../"
  excludes = [
    "deployments",
    "cmd",
  ]
}
resource "google_storage_bucket_object" "cf_upload_object" {
  name   = "cf_source-${data.archive_file.cf_source_archive.output_sha256}.zip"
  bucket = google_storage_bucket.cf_upload_bucket.name
  source = data.archive_file.cf_source_archive.output_path

}

//////////////// Cloud Functions Deployment

// Builds a VM image for runners to use.
resource "google_cloudfunctions2_function" "runner_build_image" {
  name     = "runner-build-image"
  location = var.region

  build_config {
    runtime     = "go127"
    entry_point = "RunnerBuildImage"
    source {
      storage_source {
        bucket = google_storage_bucket.cf_upload_bucket.name
        object = google_storage_bucket_object.cf_upload_object.name
      }
    }
  }

  service_config {
    available_memory      = "256M"
    service_account_email = google_service_account.vm_creator.email
    environment_variables = local.cf_env_vars
    timeout_seconds       = 1200
  }
  depends_on = [
    google_project_service.enabled_apis,
    google_project_iam_binding.project_artifactregister_reader
  ]
}

// Retry queue for launching runner VMs asynchronously.
resource "google_cloud_tasks_queue" "runner_launch" {
  name     = "runner-launch-queue"
  location = var.region
  project  = var.project_id

  rate_limits {
    max_dispatches_per_second = 5
    max_concurrent_dispatches = 20
  }

  retry_config {
    max_attempts       = -1
    max_retry_duration = "86400s" # 24h, matching GitHub Actions queued job timeout
    min_backoff        = "30s"
    max_backoff        = "600s"
    max_doublings      = 5
  }

  stackdriver_logging_config {
    sampling_ratio = 1.0
  }

  depends_on = [google_project_service.enabled_apis]
}

// Called by Cloud Tasks to register a JIT runner and launch a GCE VM.
resource "google_cloudfunctions2_function" "runner_launch_worker" {
  name     = "runner-launch-worker"
  location = var.region

  build_config {
    runtime     = "go127"
    entry_point = "RunnerLaunchWorker"
    source {
      storage_source {
        bucket = google_storage_bucket.cf_upload_bucket.name
        object = google_storage_bucket_object.cf_upload_object.name
      }
    }
  }

  service_config {
    available_memory      = "256M"
    service_account_email = google_service_account.vm_creator.email
    environment_variables = local.cf_env_vars
    timeout_seconds       = 300

    secret_volumes {
      mount_path = "/etc/secrets/${google_secret_manager_secret.github_private_key.secret_id}"
      project_id = var.project_id
      secret     = google_secret_manager_secret.github_private_key.secret_id
      versions {
        version = "latest"
        path    = "latest"
      }
    }
  }
  depends_on = [
    google_project_service.enabled_apis,
    google_project_iam_binding.project_artifactregister_reader
  ]
}

// Called by Github App webhook; validates payload and enqueues a launch task.
resource "google_cloudfunctions2_function" "runner_launch" {
  name     = "runner-launch"
  location = var.region

  build_config {
    runtime     = "go127"
    entry_point = "RunnerLaunch"
    source {
      storage_source {
        bucket = google_storage_bucket.cf_upload_bucket.name
        object = google_storage_bucket_object.cf_upload_object.name
      }
    }
  }

  service_config {
    available_memory      = "256M"
    service_account_email = google_service_account.webhook_receiver.email
    environment_variables = merge(local.cf_env_vars, {
      RUNNER_LAUNCH_QUEUE                     = google_cloud_tasks_queue.runner_launch.name
      RUNNER_WORKER_URL                       = google_cloudfunctions2_function.runner_launch_worker.service_config[0].uri
      RUNNER_WORKER_SA                        = google_service_account.vm_creator.email
      RUNNER_WORKER_DISPATCH_DEADLINE_SECONDS = tostring(google_cloudfunctions2_function.runner_launch_worker.service_config[0].timeout_seconds + 30)
    })
    timeout_seconds = 60

    secret_volumes {
      mount_path = "/etc/secrets/${google_secret_manager_secret.github_webhook.secret_id}"
      project_id = var.project_id
      secret     = google_secret_manager_secret.github_webhook.secret_id
      versions {
        version = "latest"
        path    = "latest"
      }
    }
  }
  depends_on = [
    google_project_service.enabled_apis,
    google_project_iam_binding.project_artifactregister_reader,
    google_secret_manager_secret_iam_binding.github_webhook,
    google_service_account_iam_member.webhook_receiver_as_vm_creator,
    google_cloud_tasks_queue_iam_binding.runner_launch_enqueuer,
    google_cloudfunctions2_function_iam_binding.runner_launch_worker_invoker,
    google_cloud_run_service_iam_binding.runner_launch_worker_invoker,
  ]
}

// Deletes any stopped or stuck vms.
resource "google_cloudfunctions2_function" "runner_cleanup" {
  name     = "runner-cleanup"
  location = var.region

  build_config {
    runtime     = "go127"
    entry_point = "RunnerCleanup"
    source {
      storage_source {
        bucket = google_storage_bucket.cf_upload_bucket.name
        object = google_storage_bucket_object.cf_upload_object.name
      }
    }
  }
  service_config {
    available_memory      = "256M"
    service_account_email = google_service_account.vm_creator.email
    environment_variables = local.cf_env_vars
    timeout_seconds       = 300
  }
  depends_on = [
    google_project_service.enabled_apis,
    google_project_iam_binding.project_artifactregister_reader
  ]
}

//////////////// Scheduler

resource "google_cloud_scheduler_job" "runner_build_image" {
  name        = "runner-build-image"
  description = "Schedule the HTTPS trigger for runner-build-image cloud function"
  schedule    = "44 1 * * 1" # Monday at 01:44
  project     = google_cloudfunctions2_function.runner_build_image.project
  region      = google_cloudfunctions2_function.runner_build_image.location

  attempt_deadline = format("%ss", google_cloudfunctions2_function.runner_build_image.service_config[0].timeout_seconds + 30)

  http_target {
    uri         = google_cloudfunctions2_function.runner_build_image.service_config[0].uri
    http_method = "POST"
    oidc_token {
      audience              = "${google_cloudfunctions2_function.runner_build_image.service_config[0].uri}/"
      service_account_email = google_service_account.vm_maintenance_scheduler.email
    }
  }
}

resource "google_cloud_scheduler_job" "runner_cleanup" {
  name        = "runner-cleanup"
  description = "Schedule the HTTPS trigger for runner-cleanup cloud function"
  schedule    = "*/10 * * * *" # every 10 minutes
  project     = google_cloudfunctions2_function.runner_cleanup.project
  region      = google_cloudfunctions2_function.runner_cleanup.location

  attempt_deadline = format("%ss", google_cloudfunctions2_function.runner_cleanup.service_config[0].timeout_seconds + 30)

  http_target {
    uri         = google_cloudfunctions2_function.runner_cleanup.service_config[0].uri
    http_method = "POST"
    oidc_token {
      audience              = "${google_cloudfunctions2_function.runner_cleanup.service_config[0].uri}/"
      service_account_email = google_service_account.vm_maintenance_scheduler.email
    }
  }
}

//////////////// Hardware runners

locals {
  hw_runners = toset([
    "kor0",
    "kor1",
  ])
}

resource "google_pubsub_topic" "hw_runner_requests" {
  name                       = "hw-runner-requests"
  message_retention_duration = "3600s"
}

resource "google_pubsub_subscription" "hw_runner_requests" {
  name  = google_pubsub_topic.hw_runner_requests.name
  topic = google_pubsub_topic.hw_runner_requests.name

  ack_deadline_seconds       = 20
  retain_acked_messages      = false
  message_retention_duration = "3600s"
  expiration_policy {
    ttl = ""
  }
  enable_exactly_once_delivery = true
}

resource "google_service_account" "hw_runners" {
  for_each   = local.hw_runners
  account_id = "hw-runner-${each.key}"
}

//////////////// IAM Bindings

resource "google_pubsub_topic_iam_binding" "hw_runner_requests" {
  role    = "roles/pubsub.publisher"
  project = var.project_id
  topic   = google_pubsub_topic.hw_runner_requests.name
  members = [
    "serviceAccount:${google_service_account.vm_creator.email}",
  ]
}

resource "google_pubsub_subscription_iam_binding" "hw_runner_requests" {
  role         = "roles/pubsub.subscriber"
  project      = var.project_id
  subscription = google_pubsub_subscription.hw_runner_requests.name
  members      = [for r in google_service_account.hw_runners : "serviceAccount:${r.email}"]
}

resource "google_project_iam_binding" "project_artifactregister_reader" {
  project = var.project_id
  role    = "roles/artifactregistry.reader"
  members = [
    "serviceAccount:${google_service_account.vm_creator.email}",
    "serviceAccount:${google_service_account.vm_maintenance_scheduler.email}",
    "serviceAccount:${google_service_account.webhook_receiver.email}",
  ]
}
resource "google_project_iam_binding" "project_compute_instanceadmin" {
  project = var.project_id
  role    = "roles/compute.instanceAdmin.v1"
  members = [
    "serviceAccount:${google_service_account.vm_creator.email}",
  ]
}
resource "google_secret_manager_secret_iam_binding" "github_webhook" {
  secret_id = google_secret_manager_secret.github_webhook.secret_id
  role      = "roles/secretmanager.secretAccessor"
  members = [
    # Keep vm_creator during rollout so existing runner-launch revisions don't
    # lose webhook secret access before traffic shifts to webhook_receiver.
    "serviceAccount:${google_service_account.vm_creator.email}",
    "serviceAccount:${google_service_account.webhook_receiver.email}",
  ]
}
resource "google_secret_manager_secret_iam_binding" "github_private_key" {
  secret_id = google_secret_manager_secret.github_private_key.secret_id
  role      = "roles/secretmanager.secretAccessor"
  members = [
    "serviceAccount:${google_service_account.vm_creator.email}",
  ]
}

resource "google_project_iam_member" "ai_runner_vertex_ai" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.ai_runner.email}"
}

resource "google_service_account_iam_member" "vm_creator_as_ai_runner" {
  service_account_id = google_service_account.ai_runner.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.vm_creator.email}"
}

resource "google_project_iam_member" "reporter_vertex_ai" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = "serviceAccount:${google_service_account.reporter.email}"
}

resource "google_service_account_iam_member" "vm_creator_as_reporter" {
  service_account_id = google_service_account.reporter.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.vm_creator.email}"
}

resource "google_service_account_iam_member" "webhook_receiver_as_vm_creator" {
  service_account_id = google_service_account.vm_creator.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.webhook_receiver.email}"
}

resource "google_cloud_tasks_queue_iam_binding" "runner_launch_enqueuer" {
  project  = var.project_id
  location = google_cloud_tasks_queue.runner_launch.location
  name     = google_cloud_tasks_queue.runner_launch.name
  role     = "roles/cloudtasks.enqueuer"
  members = [
    "serviceAccount:${google_service_account.webhook_receiver.email}",
  ]
}

resource "google_cloudfunctions2_function_iam_binding" "runner_launch_worker_invoker" {
  location       = google_cloudfunctions2_function.runner_launch_worker.location
  cloud_function = google_cloudfunctions2_function.runner_launch_worker.name
  role           = "roles/cloudfunctions.invoker"
  members = [
    "serviceAccount:${google_service_account.vm_creator.email}",
  ]
}

resource "google_cloud_run_service_iam_binding" "runner_launch_worker_invoker" {
  location = google_cloudfunctions2_function.runner_launch_worker.location
  service  = google_cloudfunctions2_function.runner_launch_worker.name
  role     = "roles/run.invoker"
  members = [
    "serviceAccount:${google_service_account.vm_creator.email}",
  ]
}

resource "google_cloudfunctions2_function_iam_binding" "runner_cleanup_invoker" {
  location       = google_cloudfunctions2_function.runner_cleanup.location
  cloud_function = google_cloudfunctions2_function.runner_cleanup.name
  role           = "roles/cloudfunctions.invoker"
  members = [
    "serviceAccount:${google_service_account.vm_maintenance_scheduler.email}",
  ]
}
resource "google_cloudfunctions2_function_iam_binding" "runner_build_image_invoker" {
  location       = google_cloudfunctions2_function.runner_build_image.location
  cloud_function = google_cloudfunctions2_function.runner_build_image.name
  role           = "roles/cloudfunctions.invoker"
  members = [
    "serviceAccount:${google_service_account.vm_maintenance_scheduler.email}",
  ]
}
resource "google_cloud_run_service_iam_binding" "runner_cleanup_invoker" {
  location = google_cloudfunctions2_function.runner_cleanup.location
  service  = google_cloudfunctions2_function.runner_cleanup.name
  role     = "roles/run.invoker"
  members = [
    "serviceAccount:${google_service_account.vm_maintenance_scheduler.email}",
  ]
}
resource "google_cloud_run_service_iam_binding" "runner_build_image_invoker" {
  location = google_cloudfunctions2_function.runner_build_image.location
  service  = google_cloudfunctions2_function.runner_build_image.name
  role     = "roles/run.invoker"
  members = [
    "serviceAccount:${google_service_account.vm_maintenance_scheduler.email}",
  ]
}

// Github doesn't call with any IAM creds; function is responsible for verifying
// identity using the webhook secret instead
resource "google_cloud_run_v2_service_iam_binding" "runner_launch" {
  location = google_cloudfunctions2_function.runner_launch.location
  name     = google_cloudfunctions2_function.runner_launch.name

  role = "roles/run.invoker"
  members = [
    "allUsers"
  ]
}

output "runner_launch_uri" {
  value = google_cloudfunctions2_function.runner_launch.service_config[0].uri
}
