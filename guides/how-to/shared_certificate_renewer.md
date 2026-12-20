# Renewing the shared certificates

One scheduled GitHub Actions job per project asks Let's Encrypt for one certificate per host name and publishes it into AWS SSM Parameter Store, where the `shared_certificate` role of every node reads it (see "Shared Certificates (node side)" in the README). Nothing on a node renews anything.

```bash
mix deploy_ex.install_certificate_renewer
```

writes `.github/workflows/deploy-ex-renew-certificates.yml` and `.github/deploy-ex-renew-certificates-to-ssm.sh`. Commit both. Re-run the task after a deploy_ex upgrade (`--force` overwrites).

## What one run does, per host

1. Reads `<prefix>/<host>/current` and that set's `not_after`. Renews only when there is no pointer, or fewer than `CERTIFICATES_RENEW_DAYS` (30) days are left. A store that cannot be read is a failure; nothing is issued then.
2. Restores the ACME account from `<prefix>/_acme_account/accounts` (SecureString) into a private temporary directory. The first run registers a new account and stores it, so every later run uses the same one.
3. Writes the DNS token to a mode 0600 file in that directory and runs `certbot certonly --dns-cloudflare --key-type ecdsa`. The directory is removed when the script exits, also on failure and on TERM.
4. Measures `cert.pem`, `chain.pem` and `privkey.pem`. Any part over 4,096 bytes (the limit of a standard parameter) fails the host loudly and writes nothing for it ("use the advanced tier for this parameter"); the next host goes on.
5. Checks what a node checks, before the first write: `cert` is exactly one certificate block and `chain` only certificate blocks, each an X.509 certificate, with nothing else in either; the key matches the certificate; the certificate has not expired; the chain validates the certificate against the system trust store. A set every node would refuse is never published.
6. Writes the four parts of the new set, each with `--no-overwrite`, then the pointer `current` with `--overwrite`, last:
   - `<prefix>/<host>/sets/<set_id>/cert` (String), `chain` (String), `privkey` (SecureString), `not_after` (String, `2027-03-19T19:39:41Z`, from the certificate)
   - `<prefix>/<host>/current` = `{"set_id": "<set_id>", "rollback": false}`
   - `set_id` is the certificate serial in lowercase hex without leading zeros; the node compares it after the same normalisation.
7. Retention: reads `current` again, then deletes every set except the one `current` names and the one `mix deploy_ex.certificates.rollback` would choose for it (the other set with the latest `not_after`). So the way back is always there, also after a rollback, and the set `current` names is never deleted. Within a deleted set `not_after` goes first, so a half-deleted set never looks like a whole one.

Values are passed to `aws` as `file://` arguments, never on the command line, and the script never prints the token, a key or the ACME account.

A run that stops anywhere before step 6 completes leaves `current` on the last whole set; a set written without its pointer is removed by a later run's retention (or is what rollback chooses, if it is complete).

At the end a status pass prints every host's set, `notAfter` and days left. The job exits 1 when any host failed this run or has fewer than `CERTIFICATES_ALERT_DAYS` (21) days left or no pointer.

## Staging first

The workflow runs against Let's Encrypt staging unless `DEPLOY_EX_CERTIFICATES_ACME_SERVER` is `production`, and a manual run offers `acme_server: staging | production` with staging selected. With staging the SSM prefix gets a `-staging` suffix (`<prefix>-staging/...`), which no node reads, so a staging certificate can never be installed. Production is a deliberate switch.

### The first staging run

You need, by name:

| Kind | Name | Value |
|---|---|---|
| secret | `CERTIFICATES_DNS_API_TOKEN` | Cloudflare token with `Zone:DNS:Edit` and `Zone:Zone:Read` for the zone, placed by you |
| variable | `DEPLOY_EX_CERTIFICATES_AWS_ROLE_ARN` | the OIDC role below |
| variable | `DEPLOY_EX_CERTIFICATES_AWS_REGION` | the region of the Parameter Store |
| variable | `DEPLOY_EX_CERTIFICATES_ACME_EMAIL` | the ACME account e-mail; required, there is no default |
| variable | `DEPLOY_EX_CERTIFICATES_HOSTS` | optional; default: the hosts of `certificate_hosts` at install time |
| variable | `DEPLOY_EX_CERTIFICATES_SSM_PREFIX` | optional; default: `certificate_ssm_prefix` at install time |
| variable | `DEPLOY_EX_CERTIFICATES_KMS_KEY_ID` | optional; default `alias/aws/ssm` |
| variable | `DEPLOY_EX_CERTIFICATES_ACME_SERVER` | leave unset (staging) until production is wanted |

1. Create the OIDC identity provider and the role below.
2. Start the workflow by hand (`workflow_dispatch`, `acme_server: staging`) with `DEPLOY_EX_CERTIFICATES_HOSTS` set to one throwaway name in the zone.
3. Read the job log: it must end with the status line of that host, and `<prefix>-staging/<host>/current` must exist. Check with `mix deploy_ex.certificates.status` after setting `certificate_ssm_prefix` to the staging prefix for that one command, and a read by a node's instance role of one set's `privkey` (the name only, never the value).
4. Delete the staging parameters and the throwaway DNS record. Then set `DEPLOY_EX_CERTIFICATES_ACME_SERVER=production` and the real hosts.

## Inputs of the script

| Variable | Meaning | Default |
|---|---|---|
| `CERTIFICATES_HOSTS` | host names, space or comma separated | required |
| `CERTIFICATES_SSM_PREFIX` | SSM path prefix, starts with `/` | required |
| `CERTIFICATES_AWS_REGION` | AWS region | required |
| `CERTIFICATES_ACME_EMAIL` | ACME account e-mail | required, no default |
| `CERTIFICATES_DNS_API_TOKEN` | Cloudflare token (secret) | required |
| `CERTIFICATES_ACME_SERVER` | `staging` or `production` | `staging` |
| `CERTIFICATES_RENEW_DAYS` | renew when fewer days are left | `30` |
| `CERTIFICATES_ALERT_DAYS` | fail when fewer days are left after the run | `21` |
| `CERTIFICATES_KEY_TYPE` | `ecdsa` or `rsa` | `ecdsa` |
| `CERTIFICATES_KMS_KEY_ID` | key for the SecureString parts | `alias/aws/ssm` |
| `CERTIFICATES_PREFERRED_CHAIN` | passed to `certbot --preferred-chain`; a shorter chain needs the client to trust that root | off |
| `CERTIFICATES_AWS_TIMEOUT` | seconds per `aws` call (killed after, also when it ignores TERM) | `30` |
| `CERTIFICATES_CERTBOT_TIMEOUT` | seconds for one certbot run | `900` |

The script needs GNU coreutils (`date -d`, `timeout`, `shred`), `openssl`, `python3`, `tar`, `base64`, `aws` and `certbot` with `certbot-dns-cloudflare`; an `ubuntu` runner has them. It can be run by hand with the same variables.

## IAM

Permissions of the role the job assumes. Replace the placeholders; `<prefix>` is the SSM prefix without its leading slash.

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "RenewerParameters",
      "Effect": "Allow",
      "Action": [
        "ssm:PutParameter",
        "ssm:GetParameter",
        "ssm:GetParametersByPath",
        "ssm:DeleteParameter"
      ],
      "Resource": [
        "arn:aws:ssm:<region>:<account-id>:parameter/<prefix>/*",
        "arn:aws:ssm:<region>:<account-id>:parameter/<prefix>-staging/*"
      ]
    },
    {
      "Sid": "KeyOfTheSecureStrings",
      "Effect": "Allow",
      "Action": ["kms:Encrypt", "kms:Decrypt"],
      "Resource": "arn:aws:kms:<region>:<account-id>:key/<key-id>",
      "Condition": {
        "StringEquals": {"kms:ViaService": "ssm.<region>.amazonaws.com"}
      }
    }
  ]
}
```

With the AWS managed `alias/aws/ssm` key, `<key-id>` is that key's id in the account. The nodes' instance role needs `ssm:GetParameter` and `ssm:GetParametersByPath` on `<prefix>/*` and `kms:Decrypt` on the same key with the same `kms:ViaService` condition; it never needs the `-staging` path.

Trust policy, limited to one repository and its `main` branch (scheduled runs and manual runs on `main` both present this subject):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<account-id>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
          "token.actions.githubusercontent.com:sub": "repo:<owner>/<repository>:ref:refs/heads/main"
        }
      }
    }
  ]
}
```

The workflow never uses a static AWS key; there is no `AWS_ACCESS_KEY_ID` anywhere in it.

## Failure behaviour

| What fails | What happens |
|---|---|
| certbot, the DNS challenge | nothing written for that host, the next host goes on, the job fails |
| a part over 4,096 bytes | nothing written for that host, the job fails; move that one parameter to the advanced tier |
| a set the nodes would refuse (extra block, wrong key, chain that does not validate, expired) | nothing written, the job fails |
| a write fails or the runner dies between two writes | `current` still names the last whole set |
| Parameter Store unreachable | nothing issued, the job fails |
| the job stops running | no job fails, but each node's textfile metric `deploy_ex_certificate_not_after_seconds` ages; alert on it |

To go back to the previous set: `mix deploy_ex.certificates.rollback --host <host>`.
