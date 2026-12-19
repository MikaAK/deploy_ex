# How to Run Postgres on the App Instance (No RDS)

By default deploy_ex gives your project a separate RDS Postgres. For a small app that runs on a single instance, you can run PostgreSQL on that app's own EC2 instance instead, and skip RDS entirely.

This fits single-node apps that do not need RDS's managed failover, point-in-time recovery or separate scaling. If you need any of those, keep RDS.

## Enable it

1. Build without RDS (new projects), or set `resource_databases = {}` in an existing `variables.tf`:

   ```bash
   mix terraform.build --no-database
   ```

2. In `deploys/terraform/variables.tf`, turn the option on for the app. The app needs a secondary EBS volume (the database lives on it) and a single instance:

   ```hcl
   my_app_project = {
     my_app = {
       name = "My App"

       ebs = {
         enable_secondary = true
         secondary_size   = 20
       }

       postgres_database = {
         enabled = true
         # snapshot_retention_count = 7
       }
     }
   }
   ```

3. Apply, regenerate the Ansible files, and run setup:

   ```bash
   mix terraform.apply
   mix ansible.build          # adds the inventory variables and the role to setup playbooks
   mix ansible.setup --only my_app
   ```

Terraform rejects `postgres_database.enabled = true` when `ebs.enable_secondary` is not `true`, when `instance_count` is more than 1, or when autoscaling is on.

## What gets created

Terraform (`postgres_database.tf`), only for apps with `enabled = true`:

- A 32-character random password (`random_password`), kept in Terraform state.
- An SSM SecureString parameter holding it: `/deploy_ex/<env>/<project>/<app>/postgres_password`. The existing instance role, shared by every app in the environment, can already read it (see [Warnings](#warnings)).
- A `PostgresDatabase` tag on the app's instance (its value is the SSM parameter name). Ansible uses it to find the instances, and the snapshot policy uses it to find what to back up.
- A Data Lifecycle Manager policy that snapshots the `/data` volume daily at 03:00 UTC and keeps the last `snapshot_retention_count` (default 7). It also creates one IAM role for DLM per project and environment.
- An output `postgres_databases` with each app's SSM parameter name.

No security group rule is added. Postgres is never reachable from the network.

Ansible (the `postgres_database` role in every app's setup playbook, skipped on instances without the tag):

- Fails if `/data` is not a mounted volume, so the database never lands on the root volume.
- Installs `postgresql` from the Debian archive.
- On first setup, moves the new cluster to `/data/postgresql/<major>/main`. If `/data` already holds a cluster for that major version, it uses it as is.
- Sets `listen_addresses = 'localhost'`. Debian's default `pg_hba.conf` already allows only local socket and loopback connections, with a password for TCP.
- Adds a systemd drop-in so Postgres starts only after `/data` is mounted.
- Reads the password from SSM and creates the role and database (both named after the app) if they are missing. It re-applies the password on every run, so the role always matches SSM.
- Writes `DATABASE_URL=ecto://<app>:<password>@localhost/<app>` to `/etc/deploy_ex/<app>/postgres_database.env` (root only, mode 0600). It loads that file into the app's systemd unit through a drop-in, `/etc/systemd/system/<app>.service.d/postgres-database.conf`, and restarts the app if the file changed and the app is running.

Override the names with `postgres_database_name` / `postgres_database_user` (1-63 letters, digits, `_` or `-`; the role refuses anything else), and the variable name with `postgres_database_env_var` (default `DATABASE_URL`), in `group_vars` if needed.

## Give the app its DATABASE_URL

The role gives the app its URL at runtime. The app's systemd unit gets `DATABASE_URL=ecto://<app>:<password>@localhost/<app>` from a root-only env file, so an app that reads it in `config/runtime.exs` needs no other setup:

```elixir
# config/runtime.exs
config :my_app, MyApp.Repo, url: System.fetch_env!("DATABASE_URL")
```

Things to know:

- **The URL exists only after `ansible.setup` has run** on the instance. This is the same moment the database itself appears. Until then, including on a freshly replaced instance, the app has no `DATABASE_URL` and cannot connect.
- **Deploys keep it.** The URL lives in a systemd drop-in. `ansible.deploy` and the instance's boot script rewrite only the main unit file, so they leave the drop-in alone. Nothing needs to change in CI.
- **If a build-time `DATABASE_URL` also exists** (for example a `__DEPLOY_EX__DATABASE_URL` secret read in `config/config.exs` or `config/prod.exs`), whichever config the app reads last wins. `config/runtime.exs` runs at boot, after the compile-time config, so a `runtime.exs` that reads `DATABASE_URL` uses the instance's value. A URL read only at compile time is baked into the release, and the instance's value is ignored. Set it in one place only.
- **The password is alphanumeric.** Terraform generates it without special characters, and the role refuses any other SSM value, so the URL needs no encoding.
- **Turning the option off** removes the env file and the drop-in on the next `ansible.setup`. After that, the app no longer gets the URL. PostgreSQL stays installed and the data stays on `/data`. Remove them by hand if you no longer need them.

To read the password yourself:

```bash
aws ssm get-parameter --with-decryption \
  --name /deploy_ex/<env>/<project>/<app>/postgres_password \
  --query Parameter.Value --output text
```

The password is never written to a committed file.

## Reboots and instance replacement

- **Reboot:** `/data` is in `/etc/fstab`, and Postgres waits for it, so the database comes back with the instance.
- **Instance replacement:** the `/data` volume is a separate Terraform resource. It is re-attached to the new instance, and cloud-init keeps its existing filesystem. The new instance has no Postgres until `ansible.setup` runs (the `setup-new-nodes` workflow does this, or run it by hand). The role then finds the cluster on `/data` and uses it. Until then the app cannot connect.
- **PostgreSQL major version change:** if a newer base image ships a different major version, the role stops with an error instead of starting an empty cluster. Upgrade the cluster by hand (`pg_upgradecluster`) first.

## Backups

The daily DLM snapshots are crash-consistent copies of `/data`. Postgres keeps its WAL on the same volume, so a snapshot restores like a server that lost power. They are not point-in-time recovery: you can lose up to a day of writes.

Take an extra snapshot before risky changes:

```bash
mix terraform.create_ebs_snapshot my_app --description "before migration"
```

### Restore from a snapshot

This runbook has been checked against the Terraform and Ansible code only. It has not been run against AWS yet. Expect the app to be down from step 3 until step 7 completes.

1. **Find the snapshot.** DLM tags its snapshots with the policy ID. List the newest ones for the app:

   ```bash
   aws ec2 describe-snapshots --owner-ids self \
     --filters "Name=tag:PostgresDatabase,Values=/deploy_ex/<env>/<project>/<app>/postgres_password" \
     --query 'reverse(sort_by(Snapshots,&StartTime))[].[SnapshotId,StartTime,VolumeSize]' --output table
   ```

   If the filter returns nothing, filter on `tag:aws:dlm:lifecycle-policy-id` instead. Find the ID with `aws dlm get-lifecycle-policies`.

2. **Snapshot the current volume**, so the restore itself can be undone:

   ```bash
   mix terraform.create_ebs_snapshot my_app --description "before restore"
   ```

3. **Stop writes and release the volume.** Terraform detaches the current volume during the apply, and AWS can hang on a volume that is still mounted. On the instance (`mix deploy_ex.ssh my_app`):

   ```bash
   systemctl stop my_app
   systemctl stop postgresql
   umount /data
   ```

   The app is down from here.

4. **Point the volume at the snapshot.** In `variables.tf`:

   ```hcl
   ebs = {
     enable_secondary      = true
     secondary_size        = 20                 # at least the snapshot's size
     secondary_snapshot_id = "snap-0123456789abcdef0"
   }
   ```

5. **Plan, then apply.**

   ```bash
   mix terraform.plan
   mix terraform.apply
   ```

   The plan must show these replacements and nothing unexpected:
   - the app's `aws_ebs_volume` (a new `snapshot_id` forces a new volume)
   - its `aws_volume_attachment`
   - its `aws_instance`, because the volume ID is part of the instance's user data

   The old data volume is **deleted**, which is why step 2 matters. The password, SSM parameter and snapshot policy do not change.

6. **Wait for the new instance to boot.** cloud-init mounts the restored volume on `/data` (it keeps the existing filesystem), then starts the app from the release bucket. Postgres is not installed yet, so the app cannot connect and systemd keeps restarting it.

7. **Run setup.** The `setup-new-nodes` workflow picks up the new instance within 15 minutes, or run it yourself:

   ```bash
   mix ansible.setup --only my_app
   ```

   If the role stops with "/data is not mounted", the volume attached after cloud-init stopped waiting for it (120 s). Run `/usr/local/sbin/prepare-ebs-volume.sh` on the instance, then run setup again.

   The role finds the cluster on `/data` and uses it. It also writes the app's `DATABASE_URL` drop-in again. It re-applies the password from SSM, so the restored role matches the current password. Postgres replays its WAL on start, as after a power loss. The app connects on its next restart.

8. **Check the data,** for example with `psql` on the instance (`sudo -u postgres psql my_app`). If the restore is wrong, repeat from step 3 with the snapshot from step 2.

9. **Leave `secondary_snapshot_id` in place.** Removing it later changes the volume's `snapshot_id` again, so Terraform would replace the volume with an empty one.

If you need logical backups as well, run `pg_dump` on the instance (`mix deploy_ex.ssh my_app`). `mix terraform.dump_database` and `mix terraform.restore_database` work with RDS only.

## Warnings

- Removing `ebs.enable_secondary`, removing the app, or `terraform destroy` deletes the data volume and the database with it. DLM snapshots that already exist are kept.
- QA nodes do not get the tag, so a QA node of this app has no database.
- **The password is not isolated per app.** All instances in an environment share one IAM role, and that role has `ssm:GetParameter` and `ssm:PutParameter` on `/deploy_ex/<env>/*`. Any instance in the environment can read every app's Postgres password. It can also overwrite one, and the owning app's next `ansible.setup` would then apply the new value. Postgres listens on localhost only, so a read password is usable only from that app's own instance. Treat every instance in the environment as trusted with these passwords.
- The identity that runs `terraform.apply` needs Data Lifecycle Manager permissions (`dlm:*`) and `ssm:PutParameter`, which an RDS-only setup did not use.

See also: [Terraform Variables](../reference/terraform_variables.md#postgres_database) | [Database Operations](database_operations.md)
