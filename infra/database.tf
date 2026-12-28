resource "google_service_account" "db" {
  account_id   = "food-db"
  display_name = "Food database VM"
  depends_on   = [google_project_service.apis]
}

resource "google_compute_address" "db" {
  name         = "food-db"
  region       = var.region
  subnetwork   = google_compute_subnetwork.db.id
  address_type = "INTERNAL"
  address      = "10.10.1.2"
}

# Google-managed encryption is enough here; own keys add cost and a way to lose the data.
#trivy:ignore:GCP-0034
resource "google_compute_disk" "data" {
  name = "food-db-data"
  zone = var.zone
  type = "pd-standard"
  size = 20

  depends_on = [google_project_service.apis]

  lifecycle {
    prevent_destroy = true
  }
}

# Google-managed encryption is enough here; own keys add cost and a way to lose the data.
#trivy:ignore:GCP-0033
resource "google_compute_instance" "db" {
  name                      = "food-db"
  zone                      = var.zone
  machine_type              = "e2-micro"
  tags                      = ["food-db"]
  deletion_protection       = true
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = "debian-cloud/debian-13"
      type  = "pd-standard"
      size  = 10
    }
  }

  attached_disk {
    source      = google_compute_disk.data.id
    device_name = "pgdata"
  }

  network_interface {
    subnetwork = google_compute_subnetwork.db.id
    network_ip = google_compute_address.db.address

    dynamic "access_config" {
      for_each = var.db_vm_external_ip ? [1] : []
      content {}
    }
  }

  metadata = {
    enable-oslogin         = "TRUE"
    block-project-ssh-keys = "TRUE"
  }

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  service_account {
    email  = google_service_account.db.email
    scopes = ["cloud-platform"]
  }

  lifecycle {
    ignore_changes = [boot_disk[0].initialize_params[0].image]
  }
}

# Google-managed encryption is enough here; own keys add cost and a way to lose the data.
# Dump names are unique and the only writer can create objects, not overwrite or delete them.
#trivy:ignore:GCP-0066
#trivy:ignore:GCP-0078
resource "google_storage_bucket" "backups" {
  name                        = "${var.project_id}-food-backups"
  location                    = "US-WEST1"
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  lifecycle_rule {
    condition {
      age = 365
    }
    action {
      type = "Delete"
    }
  }
}

resource "google_storage_bucket_iam_member" "db_writes_backups" {
  bucket = google_storage_bucket.backups.name
  role   = "roles/storage.objectCreator"
  member = google_service_account.db.member
}
