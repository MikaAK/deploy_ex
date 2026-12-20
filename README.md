# DeployEx

> ⚠️ **Status: WIP — not yet on Hex.** Requires OTP 27+; [erlexec fails to compile on OTP 26](https://github.com/saleyn/erlexec/issues/189).

Add full AWS deployment to any Elixir application — umbrella or single-app — backed by Terraform, Ansible, and S3.

DeployEx ships **68 Mix tasks**, EEx templates for Terraform and Ansible, an interactive TUI wizard, smart change-detection releases, ephemeral QA nodes with optional CI-gated deploys, and a priv-template upgrade pipeline with optional LLM-assisted merging.

## What You Get as a Developer

You write Elixir. deploy_ex handles the rest — but exposes everything as plain Mix tasks so you can drop into any layer when you need to.

### Push to main, get a deploy
```bash
git push origin main
```
GitHub Actions builds, uploads, and deploys via Ansible. Only apps that actually changed rebuild — change detection runs against `git diff`, `mix.lock`, and `mix deps.tree`. Phoenix asset pipelines (esbuild, sass, tailwind, phx.digest) run automatically when assets are detected.

### Multiple releases? Each gets its own EC2 fleet
Define them in `mix.exs` as releases. Each release becomes an EC2 instance group with its own systemd unit, optional load balancer, optional autoscaling group, and per-app log/metric streams. Umbrella apps can be split into multiple deployable services, or bundled into one — your call.

### Roll back without leaving your terminal
```bash
mix ansible.rollback              # last release
mix ansible.rollback --select     # interactive history picker
```
Release history lives in S3 alongside the artifacts.

### Test a real branch on real infrastructure
```bash
mix deploy_ex.qa.create my_app --sha abc1234 --tag canary
```
Spins up an ephemeral EC2 instance running that exact SHA, optionally attaches it to your load balancer, and (if you opt in) fronts it with a Let's Encrypt cert on its public IP. `mix deploy_ex.qa.destroy` cleans everything up.

### Connect to a running node
```bash
eval "$(mix deploy_ex.ssh -s my_app --iex)"   # remote IEx
eval "$(mix deploy_ex.ssh -s my_app --log)"   # tail journalctl
eval "$(mix deploy_ex.ssh -s my_app --root)"  # sudo shell
```
The `eval` pattern means you can wrap it in shell aliases — `my-app-iex` from anywhere.

### Run Ecto migrations against deployed instances
```bash
ssh into a node, then: /srv/<app>/bin/migrate.sh migrate
# or rollback:         /srv/<app>/bin/migrate.sh rollback 20240101120000
```
A single `migrate.sh` ships in every release tarball; it discovers `:ecto_repos` from your loaded apps automatically.

### Cluster nodes automatically
deploy_ex tags every instance with `Group` and `InstanceGroup`. Pair with [`libcluster_ec2_tag_strategy`](https://github.com/MikaAK/libcluster_ec2_tag_strategy) and your nodes find each other on boot — no static IP lists, no DNS configuration. `Node.list()` works.

### Take ownership of the templates when you outgrow defaults
```bash
mix deploy_ex.export_priv          # render templates into ./deploys/ — now they're yours
# ... edit anything ...
mix deploy_ex.upgrade_priv         # later: merge upstream changes back in
```
Three upgrade modes — interactive per-hunk, LLM-assisted review, or fully autonomous merge. Modifications are tracked by SHA256 so unmodified files update silently.

### Browse every command interactively
```bash
mix deploy_ex
```
TUI wizard with search, form-based inputs, and progress streams. Auto-disables in CI / non-TTY environments.

### What's underneath (when you need to know)
Terraform for AWS provisioning (VPC, EC2, RDS, ALB, IAM, S3, DynamoDB state lock). Ansible for server config (BEAM tuning, log shipping, monitoring agents). All templates live in `priv/` and render to `./deploys/` — fully owned by you. The one exception is `deploys/ansible/roles/`: deploy_ex copies its own roles over it at the start of `mix ansible.build` and the `mix deploy_ex.qa.*` tasks, and prints one line per file it replaces (`* replaced roles/...`) and per file it adds (`* new roles/...`). Put your own roles under other names.

Optional services, toggle off with `--no-*` at build time: Postgres, Redis, Grafana UI, Loki, Prometheus, Mimir, Sentry.

Sentry runs upstream's `errors-only` profile on a `t3.large` node (clears upstream's 2 vCPU / 7000MB floor for that profile; `feature-complete` needs ≥ 4 vCPU / 14000MB — see the guide for the exact upgrade steps) and is reachable only via SSH tunnel, never a public IP — see [Monitoring → Sentry](guides/how-to/monitoring.md#sentry).

## Quickstart

Each step is one action. Run them in order; deploys flow through GitHub Actions, not your machine.

### Step 1 — Add the dependency

Edit `mix.exs`:

```elixir
def deps do
  [
    {:deploy_ex, "~> 0.1"}
  ]
end
```

Make sure every release in `mix.exs` ends its `steps:` list with `:tar`.

### Step 2 — Fetch deps

```bash
mix deps.get
```

### Step 3 — Bootstrap AWS infrastructure

```bash
mix deploy_ex.full_setup -ya
```

**What it does:** creates the Terraform state bucket + lock table, generates `./deploys/{terraform,ansible}/`, runs `terraform apply` to provision VPC + EC2 + RDS + S3 + IAM, then runs `ansible.setup` to bootstrap the instances. It does **not** deploy any release — that's CI's job (Step 6 onward).

**Flags:** `-y` auto-approves terraform, `-a` pulls AWS credentials from `~/.aws/credentials` into Ansible group_vars, `-p` skips the wait + ansible.setup steps if you want infra-only.

**Time:** 10–25 minutes for the first run (mostly EC2 instance boot and Ansible bootstrap).

### Step 4 — Review per-app config

```bash
$EDITOR deploys/terraform/variables.tf
```

The `<app>_project` map declares per-app infrastructure: instance type, count, EBS, load balancer, autoscaling. Defaults are conservative (`t3.nano`, single instance, no LB) — adjust before applying real workloads. See [Terraform Variables](guides/reference/terraform_variables.md) for the schema.

### Step 5 — Apply your config

```bash
mix terraform.plan
mix terraform.apply -y
```

`plan` previews the diff — read it. `apply` executes.

### Step 6 — Generate CI workflows

```bash
mix deploy_ex.install_github_action
```

Writes `.github/workflows/deploy-ex-release.yml` (build + upload + deploy on every push) and `.github/workflows/setup-new-nodes.yml` (every 15 min: detects instances missing the `SetupComplete` tag and runs `ansible.setup`).

### Step 7 — Generate the migration script

```bash
mix deploy_ex.install_migration_script
```

Writes `rel/overlays/bin/migrate.sh` — Mix copies it into every release tarball, so on the server it lives at `/srv/<release>/bin/migrate.sh`.

### Step 8 — Commit the generated files

```bash
git add .github rel/overlays deploys
git commit -m "chore: deploy_ex bootstrap"
```

You own everything in `deploys/`. Subsequent `mix terraform.build` / `mix ansible.build` runs are additive — they merge new app entries into your customised files without overwriting them.

### Step 9 — Add GitHub repository secrets

In GitHub: **Settings → Secrets and variables → Actions → New repository secret**.

| Secret | Value |
|---|---|
| `DEPLOY_EX_AWS_ACCESS_KEY_ID` | AWS access key (the deploy IAM user, not your console login) |
| `DEPLOY_EX_AWS_SECRET_ACCESS_KEY` | matching secret key |
| `EC2_PEM_FILE` | full contents of `deploys/terraform/*.pem`. Copy with `cat deploys/terraform/*.pem \| pbcopy` (macOS) |

### Step 10 — Add runtime env-var secrets (`__DEPLOY_EX__*`)

For every env var your app needs at compile or runtime, add a secret prefixed `__DEPLOY_EX__`. Examples:

| Secret name | Becomes env var |
|---|---|
| `__DEPLOY_EX__DATABASE_URL` | `DATABASE_URL` |
| `__DEPLOY_EX__SECRET_KEY_BASE` | `SECRET_KEY_BASE` |
| `__DEPLOY_EX__SENTRY_DSN` | `SENTRY_DSN` |

The prefix is stripped automatically. Available during `mix compile` (so runtime config can read them) and exported on deployed instances.

### Step 11 — Allow workflow write permissions

In GitHub: **Settings → Actions → General → Workflow permissions** — select **"Read and write permissions"**. Required for the workflow's auto-commit step (when `terraform.build` adds drift to `deploys/`).

### Step 12 — Handle branch protections (if any)

If you have branch protection on `main`, the auto-commit step will fail. Either:

- **Disable protection on `main`** (simplest, fine for solo / small teams), or
- **Add a PAT or GitHub App token with bypass permissions** and replace `${{ secrets.GITHUB_TOKEN }}` references in the workflow with your token. Document the rotation owner in your team runbook.

See [Configuration → GitHub Actions Setup](guides/reference/configuration.md#github-actions-setup) for full details.

### Step 13 — Trigger your first CI deploy

```bash
git push origin main
```

Watch progress at `https://github.com/<owner>/<repo>/actions`. The workflow:

1. Compiles your project with `__DEPLOY_EX__*` secrets injected as env vars
2. `mix deploy_ex.ssh.authorize` — whitelists the runner IP
3. `mix deploy_ex.release` — builds changed apps only
4. `mix deploy_ex.upload` — pushes tarballs to S3 (auto-`--qa` for `qa/*` branches)
5. Writes the PEM file from the secret onto the runner
6. `mix ansible.deploy --target-sha <sha>` — deploys to instances
7. `mix deploy_ex.ssh.authorize -r` — deauthorizes the runner IP

### Daily loop

After Step 13, your day-to-day is just:

```bash
git push origin main          # CI handles release → upload → deploy
```

Change detection compares git SHAs, `mix.lock` diffs, and `mix deps.tree` — only changed apps rebuild. To roll back: `mix ansible.rollback` or `mix ansible.rollback --select` for a picker.

For SSH and ops commands, see [SSH (Eval Pattern)](#ssh-eval-pattern) below.

## Prerequisites

- **Git** (required for change detection)
- **Terraform / OpenTofu** — auto-installed on macOS, Debian/Ubuntu, Alpine, Amazon Linux
- **Ansible** — auto-installed via pip3 if missing
- **`gh` CLI** — required by the default CI build flow on `qa.create` (skipped with `--use-local-build`); auto-installed when invoked
- **AWS credentials** — env vars, AWS CLI profile, or instance role
- **Windows** is not supported. Use WSL.

Every release in your `mix.exs` must end its `steps:` list with `:tar`.

## What `full_setup` Actually Does

The `mix deploy_ex.full_setup` step from the Quickstart chains:

1. `terraform.create_state_bucket` + `create_state_lock_table` — S3 + DynamoDB for Terraform state
2. `terraform.build` → `apply` → `refresh` — generate and apply infra
3. `ansible.build` → wait → `ping` → `setup` — generate inventory + bootstrap servers

It stops there. Releases are deployed by CI (or manually with `mix deploy_ex.release && mix deploy_ex.upload && mix ansible.deploy`).

## Filtering Releases and Rollbacks

```bash
mix deploy_ex.release --only app1 --only app2     # build subset
mix deploy_ex.release --except app3               # exclude
mix deploy_ex.release --force                     # rebuild everything

mix ansible.deploy --target-sha abc1234           # specific SHA
mix ansible.deploy --target-sha auto              # newest on current branch
mix ansible.rollback                              # previous release
mix ansible.rollback --select                     # interactive picker
```

Phoenix apps automatically run `mix assets.deploy` (esbuild + sass + tailwind + phx.digest) when assets are detected.

## SSH (Eval Pattern)

`mix deploy_ex.ssh -s` prints the ssh command instead of running it, so you can chain it into a shell:

```bash
eval "$(mix deploy_ex.ssh -s my_app)"             # SSH directly
eval "$(mix deploy_ex.ssh -s --root my_app)"      # as root
eval "$(mix deploy_ex.ssh -s --log my_app)"       # tail logs
eval "$(mix deploy_ex.ssh -s --iex my_app)"       # remote IEx
```

Wrap it in a shell function so you can `my-app-ssh app_name --log` from anywhere:

```bash
# bash / zsh
alias my-app-ssh='pushd ~/path/to/project >/dev/null && mix compile --quiet && eval "$(mix deploy_ex.ssh -s $@)" && popd >/dev/null'

# fish
function my-app-ssh
  pushd ~/path/to/project &&
  set ssh_command (mix deploy_ex.ssh $argv -s) &&
  eval $ssh_command &&
  popd
end
```

Authorise SSH access first — by default ingress is locked down:

```bash
mix deploy_ex.ssh.authorize       # add current IP
mix deploy_ex.ssh.authorize --remove
```

Full reference: [Connecting to Nodes](guides/how-to/connecting_to_nodes.md).

## Managing Infrastructure (Terraform Variables)

Per-app infrastructure — instance type, count, EBS, load balancer, **autoscaling** — is declared in `deploys/terraform/variables.tf`. Edit the file, then `mix terraform.apply`. Don't manage scale or instance type via the AWS console; deploy_ex is the source of truth.

```hcl
my_app_project = {
  my_app = {
    instance_type = "t3.small"
    instance_count = 2

    load_balancer = { enable = true, port = 80, instance_port = 4000 }

    autoscaling = {
      enable                  = true
      min_size                = 2
      max_size                = 10
      desired_capacity        = 3
      cpu_target_percent      = 60
      ignore_capacity_changes = false   # see Terraform Variables guide
    }
  }
}
```

Standard workflow:

```bash
mix terraform.plan          # preview changes
mix terraform.apply         # apply
mix ansible.build           # if instance count or apps changed
mix ansible.setup --only my_app
mix ansible.deploy --only my_app
```

`mix deploy_ex.autoscale.scale` and `mix deploy_ex.autoscale.refresh` are runtime levers (manual override, rolling deploy) — they call AWS APIs directly and don't edit `variables.tf`. The `ignore_capacity_changes` flag controls whether those runtime overrides survive the next `terraform.apply`.

A single-instance app can run Postgres on its own instance instead of RDS: build with `--no-database` and set `postgres_database = { enabled = true }` (plus `ebs = { enable_secondary = true }`) on the app. Postgres listens on localhost only, its password lives in SSM, and the data volume gets scheduled EBS snapshots (daily by default, down to hourly). See [On-Instance Postgres](guides/how-to/on_instance_postgres.md).

The full schema (templates, scheduled scaling, EBS pool, multi-Launch-Template setups) is in [Terraform Variables](guides/reference/terraform_variables.md). Autoscaling internals: [Autoscaling Explanation](guides/explanation/autoscaling.md).

## QA Nodes

Ephemeral EC2 instances for testing specific SHAs:

```bash
mix deploy_ex.qa.create my_app                                       # prompt for SHA, CI build (default)
mix deploy_ex.qa.create my_app --sha abc1234 --tag canary --attach-lb
mix deploy_ex.qa.create my_app --public-ip-cert --tag canary         # CI-gated, public-IP TLS
mix deploy_ex.qa.create my_app --use-local-build                     # opt out of CI build
mix deploy_ex.qa.deploy my_app --sha def5678
mix deploy_ex.qa.list
mix deploy_ex.qa.destroy my_app
mix deploy_ex.qa.cleanup --dry-run
```

`--public-ip-cert` issues a Let's Encrypt cert via HTTP-01 and triggers an LLM-assisted rewrite of host config so the node serves traffic from its public IP. Originals are restored automatically by `qa.destroy`. Requires `:llm_provider` configured.

By default `qa.create` commits + pushes the rewrites to a QA branch, finds the matching GitHub Actions workflow (parsing `on.push.branches` globs and looking for jobs that run `mix deploy_ex.release`), patches it with a `Deploy to QA Node` step that runs after the build, waits up to `--build-timeout` minutes for the build, and prompts a 4-option recovery menu on failure (rollback / leave / destroy node only / revert + repush). Pass `--use-local-build` to fall back to a locally-built release.

See [QA Nodes guide](guides/how-to/qa_nodes.md) for the full flow.

## Shared Certificates (node side)

One certificate per host name, issued elsewhere and read by every node, instead of one Let's Encrypt order per node. A project that never applies the `shared_certificate` role is unchanged: `save_ami` then runs one read-only look for the role's marker, finds nothing and changes nothing (the strip task reports `ok`, not `changed`), and `aws-instance` renders the same first-boot script unless `fetch_shared_certificate = true`. The only part behind a variable is the `prometheus_exporter` textfile flag (`shared_certificate_enabled: true` in group vars); it has no security weight, without it the expiry metric is written to a directory the exporter does not read.

```elixir
config :deploy_ex,
  certificate_hosts: %{my_app: "app.example.com"},
  certificate_ssm_prefix: "/deploy_ex/certificates/prod",  # default: /deploy_ex/certificates/<env>
  certificate_alert_days: 21                                # default
```

The certificate lives in AWS SSM Parameter Store. A standard parameter holds at most 4,096 bytes and a full chain can be longer, so certificate and chain are separate parameters and the node joins them into `fullchain.pem`:

- `<prefix>/<host>/current` - JSON `{"set_id": "<serial in hex>", "rollback": false}`, written last
- `<prefix>/<host>/sets/<set_id>/cert`, `chain`, `privkey` (SecureString) and `not_after`

A node reads `current` first, then exactly that set.

| Task | What it does |
|---|---|
| `mix deploy_ex.certificates.status` | Per host: set id, notAfter, days left. Exits non-zero under `certificate_alert_days` or when a parameter is missing ("not set", never "0 days"). |
| `mix deploy_ex.certificates.fetch --host <h> --to <dir>` | Writes `cert.pem`, `chain.pem`, `fullchain.pem` (0644) and `privkey.pem` (0600) after the checks below. For tests and by hand. |
| `mix deploy_ex.certificates.rollback --host <h> [--force]` | Points `current` at the previous set with `"rollback": true`. Ignores an incomplete set (the leftover of a killed renewer run, which the next renewer run removes) with one line naming its id and missing parts; refuses when the chosen set is expired or a complete set's `not_after` cannot be read, and when `current` already is a rollback (a second rollback would undo the first) unless `--force`. |

Before replacing anything a node checks that `cert` is exactly one certificate block and `chain` one or more, with nothing else in either part (a private key or any other block rejects the whole set), that the certificate's serial equals the `set_id`, the key matches the certificate, notAfter is in the future and not earlier than the installed certificate's (unless the pointer says `rollback`), and the chain validates the certificate against the system trust store. On any failure the old files stay, `ERROR: shared certificate not fetched: <reason>` is printed and logged, and the unit fails; nothing is restarted. The node also keeps the SSM Version of `current` it last applied in `/var/lib/deploy_ex/shared-certificate/<host>.version` and refuses a pointer with a lower Version; the same Version is "already up to date" only when the installed key, `fullchain.pem` and chain still verify, otherwise the set is installed again. If the parameter is deleted and created again, Versions start at 1 and every node refuses it until `rm /var/lib/deploy_ex/shared-certificate/<host>.version` is run on that node; the next fetch then applies whatever `current` says.

The `shared_certificate` Ansible role installs `/usr/local/bin/fetch-shared-certificate.sh`, a oneshot `shared-certificate-fetch.service` and a daily `shared-certificate-fetch.timer` (`Persistent=false`), writes the files where apps already read them (`/etc/letsencrypt/live/<host>/`) with a root-only marker file `.deploy_ex_shared_certificate` beside them, writes `deploy_ex_certificate_not_after_seconds{host="<host>"}` for the node exporter's textfile collector, and, once a first fetch has worked, removes this host's certbot renewal file. certbot's own units (`cert-initial`, `cert-renewal.timer`, the packaged timers) are turned off only when no renewal file is left on the node, so a node that serves one shared host and one per-node host keeps renewing the other. Variables: `shared_certificate_host` (required), `shared_certificate_ssm_prefix`, `shared_certificate_region`, `shared_certificate_restart_units` (default the app's own unit).

After a fetch that installs a NEW set (a different serial than the installed one), the script runs `systemctl try-restart` on `shared_certificate_restart_units`, after both files are renamed into place, so the app loads a matching pair. `try-restart` never starts a stopped unit; an empty list restarts nothing. Repeating the same set restarts nothing. The two renames (`fullchain.pem`, then `privkey.pem`) are not one atomic step: an app that re-reads the files in that millisecond and is not restarted could see a new chain with the old key; the restart is what closes this.

### Renewer

`mix deploy_ex.install_certificate_renewer` writes a daily GitHub Actions workflow and `.github/deploy-ex-renew-certificates-to-ssm.sh`. The job issues one Let's Encrypt certificate per host name (certbot, `dns-cloudflare`, ECDSA) and publishes it into the layout above: the four parts of the new set first, never overwriting, then the pointer. It checks everything a node checks before it writes, refuses any part over 4,096 bytes, keeps only the set `current` names and the one rollback would choose, and ends with a status pass that fails under `CERTIFICATES_ALERT_DAYS`. It runs against Let's Encrypt staging (under `<prefix>-staging`, which no node reads) until the repository variable `DEPLOY_EX_CERTIFICATES_ACME_SERVER` is `production`, and reaches AWS by OIDC only. See [Renewing the shared certificates](guides/how-to/shared_certificate_renewer.md) for every variable, the secret, the IAM and trust policies and the first staging run.

`save_ami` decides what is a shared key by the disk alone, never by a variable: the fetch writes the marker `.deploy_ex_shared_certificate` in the host's directory BEFORE it renames any key file, at the first install and at every later fetch (a killed fetch can leave a marker without a new key, never a key without a marker), and keeps `<state>/<host>.version`; a host with either is shared. For every shared host `save_ami` moves the key files, that host's old certbot `archive/<host>/privkey*.pem`, and the stored pointer versions to a root-only directory on tmpfs before `create-image`, and back right after it, also when `create-image` fails; work or staging directories a dead fetch or install left (`.fetch.*`, `.stage-*`) are shredded and removed, not restored. This holds whether `shared_certificate_enabled` is unset, false or true, and whatever the host's certbot renewal file says. The paths follow `shared_certificate_live_dir` and `shared_certificate_state_dir`. A certbot-managed lineage without the marker or a version file is left in place: emptying it would make every new node ask Let's Encrypt for a certificate again. `shred -u` is best effort on a copy-on-write filesystem. Files written by a build older than the marker are found through their `.version` file; re-run the role (or one fetch) before the next image all the same.

Run a production setup play for this role one node at a time (`serial: 1`, or a small batch behind the load balancer): the first install on a node restarts its app once, like every later new set, and a play over all nodes at once would restart them together.

A host gets its marker at the START of its first shared fetch, even a fetch that then fails (the marker is written before anything is read or renamed, and the fetch stops loudly when it cannot write it). From then on that host's key is stripped from every image, even while certbot still serves it; the restore puts the files back on the node, so the node itself keeps renewing. To take the role off a host, remove `live/<host>/.deploy_ex_shared_certificate` and `<state>/<host>.version`, otherwise the host is stripped from every later image.

Limits:
- `shred -u` covers the live key copy and stale work or staging directories; earlier keys replaced by `mv -f`, and the fetch's own work files, sit in freed blocks, and a snapshot copies free blocks. Not measured on a real filesystem.
- The two renames (`fullchain.pem`, `privkey.pem`) leave a window of about a millisecond in which an application that re-reads both files and is not restarted can see a new chain with the old key; the restart after a new set closes it for the units in `shared_certificate_restart_units`.
- The first install on a node restarts its app, and so does every later new set: use `serial: 1` for the setup play. The nodes of one app restart within the timer's one-hour random delay, uncoordinated.
- The Elixir fetch task overwrites a dead `.stage-*` directory's files before removing it; the node script does the same for `.fetch.*`.
- The node script reads `not_after` only as a completeness check and takes the end date from the certificate.

Set the `aws-instance` module's `fetch_shared_certificate = true` to run the fetch script once in the first-boot script, before the swap and before the certificate wait.

### IAM

- **Nodes** run `aws ssm get-parameter --with-decryption` only. Grant them `ssm:GetParameter` on `<prefix>/*` (the default prefix `/deploy_ex/certificates/<env>` is NOT inside a `/deploy_ex/<env>/*` grant, so add it), and `kms:Decrypt` on the key that encrypts the SecureString, through SSM only (a `kms:ViaService` condition naming the regional SSM service). Whether `kms:Decrypt` is needed for the default `alias/aws/ssm` key was not confirmed from AWS documentation, which says reading a SecureString needs it.
- **Give nodes read only on the certificate prefix.** "A node only reads" is a property of the script, not of the permissions: an instance role that can write the prefix could replace the pointer and every set. Do not choose a prefix inside a tree whose `ssm:PutParameter` is granted to nodes.
- `mix deploy_ex.certificates.status` and `.fetch` (an operator's machine) also call `ssm:GetParametersByPath`; `mix deploy_ex.certificates.rollback` additionally needs `ssm:PutParameter` on `<prefix>/<host>/current`. The nodes never call either.

## Configuration

```elixir
config :deploy_ex,
  aws_region: "us-west-2",
  aws_resource_group: "MyApp Backend",
  aws_release_bucket: "myapp-elixir-deploys-prod",
  deploy_folder: "./deploys",
  llm_provider: {LangChain.ChatModels.ChatAnthropic, model: "claude-sonnet-4-6"}
```

`llm_provider` is required for `--ai-review`, `--llm-merge`, and `--public-ip-cert`. Pass an API key via LangChain config: `config :langchain, anthropic_key: System.get_env("ANTHROPIC_API_KEY")`.

See the [Configuration Reference](guides/reference/configuration.md) for every key, environment variable, and the redeploy whitelist/blacklist format.

## Customising Templates

The Terraform / Ansible templates live inside the dependency. To take ownership:

```bash
mix deploy_ex.export_priv
```

This renders every template with your project's config and writes them to `./deploys/`, plus a `.deploy_ex_manifest.exs` recording each file's SHA256. From here, you own the files.

After upgrading the `deploy_ex` dep, sync upstream changes:

```bash
mix deploy_ex.upgrade_priv               # interactive per-hunk DiffViewer
mix deploy_ex.upgrade_priv --ai-review   # LLM proposes accept/reject per file
mix deploy_ex.upgrade_priv --llm-merge   # LLM applies all changes (with backup)
```

The upgrade pipeline uses `DeployEx.ChangePlanner` to detect renames, splits, and merges via Jaro distance + LLM disambiguation, so renamed-but-edited files don't get clobbered.

## Tear Down

```bash
mix terraform.drop                       # destroy infrastructure
mix deploy_ex.full_drop                  # destroy + remove ./deploys + .github workflows + state bucket
```

## Agent Skills

deploy_ex ships agent skills (deploy, operate, debug, infrastructure, templates, OCI, and contributing) in `priv/skills/`, in the format the [`elixir_skills`](https://github.com/MikaAK/elixir_skills) package discovers. In a project that depends on deploy_ex:

```elixir
{:elixir_skills, "~> 0.2", only: :dev, runtime: false}
```

```bash
mix skills.list      # deploy_ex shows up as deploy-ex
mix skills.install   # links it into .claude/skills/elixir-skills (or your agent's dir)
```

## Documentation

The [`guides/`](guides/) folder is the canonical documentation:

- [Introduction](guides/introduction.md)
- **Tutorial** — [Getting Started](guides/tutorials/getting_started.md) (covers multi-Phoenix-app config)
- **How-to**
  - [Deploying Releases](guides/how-to/deploying_releases.md)
  - [QA Nodes](guides/how-to/qa_nodes.md) — including CI build flow / `--use-local-build`, public-IP TLS, QA tag schema
  - [Connecting to Nodes](guides/how-to/connecting_to_nodes.md) — SSH, eval pattern, alias recipes
  - [Managing Infrastructure](guides/how-to/managing_infrastructure.md) — terraform, priv upgrades, EBS, teardown
  - [Autoscaling](guides/how-to/autoscaling.md) — scale, refresh, deployment strategies
  - [Database Operations](guides/how-to/database_operations.md)
  - [On-Instance Postgres](guides/how-to/on_instance_postgres.md) — Postgres on the app's own instance instead of RDS
  - [Load Testing](guides/how-to/load_testing.md) — k6 runners + Prometheus remote-write
  - [Monitoring](guides/how-to/monitoring.md) — Grafana, Loki, Prometheus, Mimir, Sentry, dashboards
  - [Replacing Prometheus with Mimir](guides/how-to/replacing_prometheus_with_mimir.md) — push-model swap runbook
  - [Clustering](guides/how-to/clustering.md) — libcluster + EC2Tag strategy
  - **[Troubleshooting](guides/how-to/troubleshooting.md)** — Ansible, SSH, autoscaling, RDS upgrades, monitoring, tags
- **Reference**
  - [Mix Tasks](guides/reference/mix_tasks.md) — every task with switches
  - [Configuration](guides/reference/configuration.md) — every config key, universal options, IaC switching, GitHub secrets
  - [Terraform Variables](guides/reference/terraform_variables.md) — per-app infrastructure schema
  - [Codebase Summary](guides/reference/codebase_summary.md) — module inventory
  - [Testing](guides/reference/testing.md)
- **Explanation**
  - [System Architecture](guides/explanation/architecture.md) — diagrams of every pipeline
  - [Autoscaling Internals](guides/explanation/autoscaling.md) — instance lifecycle, version consistency, IAM, deployment strategies
  - [Code Standards](guides/explanation/code_standards.md)

Or run `mix deploy_ex` to launch the interactive TUI wizard for live discovery.

## Contributing

Tests:

```bash
mix test                       # all
mix test test/deploy_ex/foo_test.exs:42
```

No mocks — dependency injection via parameters. See [Testing Guide](guides/reference/testing.md) and [Code Standards](guides/explanation/code_standards.md) before submitting changes.

## Goals / Roadmap

- [x] Deploy rollbacks
- [x] S3-backed Terraform state
- [x] Subnet AZ dispersal in networking layer
- [x] OpenTofu support via `:iac_tool`
- [ ] Canary deploys
- [ ] Automated IP whitelist removal lambda (paired with `mix deploy_ex.ssh.authorize`)
- [ ] Sentry integration (terraform node + `sentry_server` ansible role shipped; live apply + client-app integration pending)
- [ ] Vault integration
- [ ] Static way to set up Redis from apps
- [ ] Auto-run `ansible.setup` on nodes created via GitHub Actions

## Credits

Big thanks to [@alevan](https://github.com/alevan) for figuring out the Ansible side of things and providing the foundation for everything in `priv/ansible/`. This project wouldn't exist without his help.

Also leans on [`libcluster_ec2_tag_strategy`](https://github.com/MikaAK/libcluster_ec2_tag_strategy) for cluster discovery — see [Clustering](guides/how-to/clustering.md).

## License

See `LICENSE` (if present).
