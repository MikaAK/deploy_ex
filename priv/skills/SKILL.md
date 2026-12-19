---
name: deploy-ex
description: Use for anything involving deploy_ex, the Elixir library that deploys releases to AWS or Oracle Cloud with Terraform and Ansible — running deploy_ex mix tasks (terraform.*, ansible.*, deploy_ex.*), deploying or rolling back releases, SSH, logs, remote IEx, QA nodes, autoscaling, load tests, generating or applying infrastructure, databases and EBS snapshots, CI workflows, customizing or upgrading the generated ./deploys templates, OCI, diagnosing a broken deploy, or changing deploy_ex's own source code.
---

# deploy_ex

deploy_ex has six skills. Pick the one that matches the task and read it before acting.

| Task | Read |
|------|------|
| Run commands against running infrastructure: deploy or roll back a release, upload to S3, SSH, logs, remote IEx, restart, QA nodes, autoscaling, load tests, health checks | [deploy-ex-ops](references/deploy-ex-ops/SKILL.md) |
| Generate or change infrastructure: `terraform.*` and `ansible.setup`/`ansible.build`, provider selection, databases, EBS snapshots, state bucket, CI workflow install, teardown, new project setup | [deploy-ex-infra](references/deploy-ex-infra/SKILL.md) |
| Something deployed is broken and the cause is unknown: failed deploy, app crashing on boot, unreachable instance, Ansible errors, failing health check | [deploy-ex-debug](references/deploy-ex-debug/SKILL.md) |
| Customize, export or upgrade the generated `./deploys` templates: `deploy_ex.export_priv`, `deploy_ex.upgrade_priv`, the hash manifest, lost template edits | [deploy-ex-priv-templates](references/deploy-ex-priv-templates/SKILL.md) |
| Run deploy_ex against Oracle Cloud (`--provider oci`): OCI CLI, OCIDs, compartments, instance principals, OCI errors | [deploy-ex-oci](references/deploy-ex-oci/SKILL.md) |
| Change deploy_ex's own source: new mix tasks, AWS wrappers, `priv/` templates, Ansible roles, tests | [deploy-ex-dev](references/deploy-ex-dev/SKILL.md) |

Diagnose with deploy-ex-debug first when the cause is unknown, then fix with deploy-ex-ops or deploy-ex-infra.
