# Deployment runbook

Commands run on the Mac in zsh unless marked **VM**. The VM and GCP commands are untested, so run them one block at a time.

Leave the Mac's food stack running and its data untouched until step 9.

## 1. Accounts and tools

Do these by hand:

1. Create a GCP project used only for this, and link a billing account.
2. Check that no other project on that account uses the free `e2-micro`.
3. Install the CLI with `brew install --cask gcloud-cli`.
4. Sign in with `gcloud auth login` and `gcloud auth application-default login`.

Set these in the shell:

```bash
export PROJECT_ID="YOUR_PROJECT_ID" REGION="us-west1" ZONE="us-west1-b"
gcloud config set project "$PROJECT_ID"
gcloud auth application-default set-quota-project "$PROJECT_ID"
```

## 2. Bootstrap

Create the state bucket and the APIs Terraform itself needs:

```bash
gcloud services enable cloudresourcemanager.googleapis.com serviceusage.googleapis.com storage.googleapis.com
gcloud storage buckets create "gs://${PROJECT_ID}-tfstate" --location="$REGION" --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update "gs://${PROJECT_ID}-tfstate" --versioning
```

Copy the example variables file and fill in your own values. Git ignores `terraform.tfvars`.

```bash
cp infra/terraform.tfvars.example infra/terraform.tfvars
```

The Terraform in [infra/](../infra/) requires the exact version set in `versions.tf`.

## 3. Create the network, VM and alerts

The app stays off. The VM gets a temporary public IPv4 so it can install packages; the firewall still blocks inbound internet traffic.

```bash
cd infra
terraform init -backend-config="bucket=${PROJECT_ID}-tfstate"
terraform plan -var db_vm_external_ip=true -out setup.tfplan
```

**Review the plan.** It should only create resources, with no Cloud Run service. Then:

```bash
terraform apply setup.tfplan
```

If the apply fails partway, fix the cause and plan again. A saved plan cannot be reused after a partial apply.

Set up the [spend cap](operations.md#spend-cap) before the app becomes public. If the console will not accept Cloud Run before it has been used, do it straight after step 6.

## 4. Prepare the database

```bash
gcloud compute ssh food-db --zone="$ZONE" --tunnel-through-iap
```

**VM:** mount the data disk before installing Postgres, so the cluster is created on it. The check stops an existing filesystem from being formatted.

```bash
D=/dev/disk/by-id/google-pgdata
sudo blkid "$D" || sudo mkfs.ext4 -L pgdata "$D"
sudo mkdir -p /var/lib/postgresql
echo 'LABEL=pgdata /var/lib/postgresql ext4 defaults,nofail 0 2' | sudo tee -a /etc/fstab
sudo mount /var/lib/postgresql
findmnt /var/lib/postgresql
```

**VM:** add swap, then install Postgres. Debian 13 ships version 17, matching the Mac. The image already includes `unattended-upgrades`.

```bash
sudo fallocate -l 1G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
sudo apt-get update && sudo apt-get install -y postgresql-17
```

**VM:** make Postgres wait for the data disk at boot, then confirm the cluster is on that disk and owned by `postgres`. Without the drop-in, `nofail` lets Postgres start before the mount and fail.

```bash
sudo mkdir -p /etc/systemd/system/postgresql@17-main.service.d
printf '[Unit]\nRequiresMountsFor=/var/lib/postgresql\n' | sudo tee /etc/systemd/system/postgresql@17-main.service.d/mount.conf
sudo systemctl daemon-reload
sudo stat -c '%U %n' /var/lib/postgresql/17/main
findmnt -T /var/lib/postgresql/17/main
```

**VM:** listen on every interface and accept only Cloud Run's subnet. Binding to `10.10.1.2` alone can fail at boot if Postgres starts before the address is assigned, leaving it on localhost only. The firewall and `pg_hba.conf` do the restricting.

```bash
sudo tee /etc/postgresql/17/main/conf.d/food.conf <<'CONF'
listen_addresses = '*'
max_connections = 20
shared_buffers = 128MB
password_encryption = 'scram-sha-256'
CONF
echo 'host opennutrition opennutrition 10.10.0.0/26 scram-sha-256' | sudo tee -a /etc/postgresql/17/main/pg_hba.conf
sudo systemctl restart postgresql
```

**VM:** create the role and database. `\password` prompts, so the password stays out of shell history.

```bash
sudo -u postgres createuser opennutrition
sudo -u postgres createdb -O opennutrition -T template0 -E UTF8 --locale=C.UTF-8 opennutrition
sudo -u postgres psql -c '\password opennutrition'
```

Use a new, long, randomly generated password with letters and digits only. Do not reuse the Mac's.

**Mac:** store the full connection string. The prompt hides it, and it never reaches Terraform state.

```bash
read -rs "DBPASS?Database password: "; echo
printf 'postgres://opennutrition:%s@10.10.1.2:5432/opennutrition' "$DBPASS" | gcloud secrets versions add food-database-url --data-file=-
unset DBPASS
```

Traffic between Cloud Run and Postgres stays inside the VPC, but Postgres TLS is not enforced.

## Spike: test the design before moving data

Do this with the empty database. It exercises the image pull, the secret, private networking, the startup probe, a reboot and the backup upload, with no personal data in GCP.

1. Add `app_enabled = true` to `terraform.tfvars`, then plan and apply **without** `-var db_vm_external_ip=true`. This starts the app privately and removes the VM's public address. The app creates its schema in the empty database on first start.
2. Time the cold starts from the Mac. Discard the first request, which also runs the migrations. Then repeat five times, each after 20 minutes idle:

   ```bash
   URL="$(terraform output -raw app_url)"
   curl -s -o /dev/null -w '%{http_code} %{time_total}\n' -H "Authorization: Bearer $(gcloud auth print-identity-token)" "$URL/api/v1/health"
   ```

   If this returns `403`, your account lacks the invoke permission. Grant it and retry:

   ```bash
   gcloud run services add-iam-policy-binding food --region="$REGION" --member="user:YOUR_EMAIL" --role=roles/run.invoker
   ```

3. **VM:** run `sudo reboot`. After two minutes, repeat the `curl` once. It must return `200` with no manual step on the VM.
4. Set up the [nightly backup](operations.md#backups), which also runs it once, and confirm from the Mac that the file arrived. The VM has no public address at this point, so this tests the real upload path.

Compare the results with items 1 and 6 of the [go/no-go list](../README.md#gono-go). If either fails, stop here: deleting the project removes everything.

**Reset before moving data.** Set `app_enabled = false` and apply, so nothing is connected. Then, on the **VM**, replace the database the app initialised, because the restore in step 5 needs an empty one:

```bash
sudo -u postgres dropdb opennutrition
sudo -u postgres createdb -O opennutrition -T template0 -E UTF8 --locale=C.UTF-8 opennutrition
```

## 5. Move the data

First, in the Mac's app, change the account password in Settings to a new, long, generated one. The dump carries the password to a public login page, where the only guessing limit is 10 attempts per 15 minutes.

Then open the app on the phone while online and wait until nothing is pending. Stop logging food until step 7.

**Mac:** dump and upload from the directory holding your local Docker Compose setup, which is not part of this repository. The commands assume its services are named `food-app` and `food-db`.

```bash
cd /path/to/your/opennutrition-compose-project
mkdir -p data/backups
umask 077
docker compose exec -T food-db pg_dump -U opennutrition -d opennutrition -Fc > data/backups/food-gcp-migration.dump
gcloud compute scp data/backups/food-gcp-migration.dump food-db:/tmp/ --zone="$ZONE" --tunnel-through-iap
```

**VM:** restore as the application's role. These flags were rehearsed locally.

```bash
sudo chown postgres /tmp/food-gcp-migration.dump
sudo -u postgres pg_restore -d opennutrition --role=opennutrition --no-owner --no-privileges --no-comments --exit-on-error /tmp/food-gcp-migration.dump
sudo -u postgres psql -d opennutrition -Atc "select (select count(*) from foods),(select count(*) from users),(select count(*) from diary_entries)"
sudo rm /tmp/food-gcp-migration.dump
```

Run the same count on the Mac and compare. As of 2026-12-28 there are 13,588 foods and 1 user; foods will grow with barcode scans.

```bash
docker compose exec -T food-db psql -U opennutrition -d opennutrition -Atc "select (select count(*) from foods),(select count(*) from users),(select count(*) from diary_entries)"
```

If you skipped the spike, set up the [nightly backup](operations.md#backups) now, while the VM is open.

## 6. Start the app privately

Set `app_enabled = true` in `terraform.tfvars`. The plan also removes the VM's temporary public address if it is still attached.

```bash
terraform plan -out app.tfplan
terraform apply app.tfplan
gcloud compute instances describe food-db --zone="$ZONE" --format='value(networkInterfaces[0].accessConfigs)'
```

The last command should print nothing. Check the app before opening it to the internet:

```bash
URL="$(terraform output -raw app_url)"
curl -s -o /dev/null -w '%{http_code}\n' "$URL/api/v1/health"
curl -s -H "Authorization: Bearer $(gcloud auth print-identity-token)" "$URL/api/v1/health"
```

Expect `403`, then `"ok":true`.

**VM:** take the first real backup now that the public address is gone, then list the bucket from the Mac:

```bash
sudo systemctl start food-backup.service
```

```bash
gcloud storage ls -l "gs://${PROJECT_ID}-food-backups/"
```

## 7. Open it and move the phone

Set `app_public = true` in `terraform.tfvars`, then plan, review and apply again. This also creates the uptime check and its alert.

1. Open the new address in Safari on the iPhone.
2. Sign in with the **password**. The old passkey belongs to the old address and will not work.
3. Register a new passkey and add the app to the Home Screen.
4. Remove the old Home Screen icon so nothing gets logged in two places.

## 8. Acceptance tests

| Test | Pass |
|---|---|
| Registration | A signed-out visitor cannot create an account |
| Data | The diary matches the Mac's, and a USDA food shows its micronutrients |
| Barcode | The camera scans a product and the entry saves. Scan it again: it now comes from the database |
| Cold start | Leave it idle until instances reach 0, then time the first load. Repeat five times |
| Offline | In airplane mode **with Wi-Fi off**, log one item from Recent. Reconnect: it appears exactly once |
| Exposure | Port 5432 is unreachable, as the VM has no public address |
| Alerts | A test notification reaches email, and the uptime check shows as passing |
| Reboot | After `sudo reboot` on the VM, the app answers again with no manual step |
| Backup | A dump from the bucket restores locally, with matching counts |
| Restore onto the VM | The [procedure](operations.md#restore-onto-the-vm) works end to end, with matching counts. Do this before logging anything new |

Compare the results with the [go/no-go list](../README.md#gono-go).

## 9. After a week

If everything passes, stop the Mac's food containers with `docker compose stop food-app food-db`. Keep the volume and the migration dump for at least a month. Deleting them is a separate, deliberate decision.

## Rollback

**Before any new food is logged on GCP:** set `app_public = false`, apply, and go back to the Mac's address.

**After logging on GCP:** the Mac copy is out of date. Dump the GCP database and restore it into a **new** local database, check the counts, then point the local app at it. Do not overwrite the original Mac database.
