# Going live: the runbook

This directory declares production for the wedding site, and this file applies it. Follow it top to bottom, once, to go live; the sections after "The checks only AWS can run" are for later. Every step gives the command, what it creates and costs, how to tell it worked, and how to undo it.

Run everything from the repository's root, in the `infra` dev shell, which adds OpenTofu, Caddy 2.11.9 and the validators to the usual one:

```
nix develop path:./nix#infra
```

Nothing here has been applied. The files were checked offline (`tofu validate`, `tofu test` with mocked providers, `tflint` with the AWS ruleset, `trivy config`, `cloud-init schema`, `systemd-analyze`, `caddy validate`, `actionlint`) and the server's set-up was run in an Ubuntu 24.04 container against the development database; "What was measured before go-live" at the end lists what that showed. The region is `us-east-1`.

Output from `tofu output`, `aws` and the server names the account, the instance and the database's endpoint. Keep it out of commits, pull requests and issues, as guest data is. Files that hold it go in `data/`, which git ignores.

## What it creates and costs

On-demand prices in us-east-1, for 730 hours a month.

| Resource | What it is for | Monthly |
| --- | --- | --- |
| EC2 `t3.micro`, `wedding-server` | Caddy and wedding-server | $7.59 |
| EBS gp3, 8 GB, the server's disk | Ubuntu, the releases, Caddy's certificate | $0.64 |
| Elastic IP, on the server's network interface | The A record's address; AWS bills every public IPv4 address | $3.65 |
| RDS `db.t4g.micro`, PostgreSQL 18, one zone | The database | $11.68 |
| RDS gp3, 20 GB | Its storage | $2.30 |
| RDS automated backups, 7 days | Point-in-time restore | $0, up to 20 GB of backups |
| S3 bucket `wedding-releases-<account>` | Release tarballs, 4.4 MB each, expired after 90 days | under $0.01 |
| S3 bucket for the state, made by hand | OpenTofu's state | under $0.01 |
| VPC, subnets, route table, internet gateway, security groups | The network; no NAT gateway | $0 |
| Parameter Store, 8 standard parameters, AWS's own key `alias/aws/ssm` | Production's settings and secrets | $0 |
| IAM roles, instance profile, GitHub's OIDC provider | The server's and CI's permissions | $0 |
| SNS topic and one email subscription | The note that wedding-server restarted | $0, under 1,000 emails |
| Session Manager preferences document | The 20-minute idle timeout | $0 |
| Systems Manager Run Command and Session Manager | Deploys and the tunnel | $0 |
| **Total** | | **about $25.86** |

That is under the design's "roughly $27". What can add to it: data out past 100 GB a month (free tier), which a wedding site will not reach; T3 and T4g burst credits, billed at $0.05 and $0.09 per vCPU-hour only while the server or the database runs above its baseline for a long stretch; each manual snapshot past the free backup allowance, $0.095 per GB-month of data it holds, cents for this database; and the restore drill, about $0.02 an hour while its scratch instance runs.

## What the owner provides first

- An AWS account, and an AWS login in this shell with administrator rights for the apply: `aws sts get-caller-identity` answers with the account. No agent uses a key of its own.
- The email address the restart notes go to.
- `EMAIL_FROM`, such as `Jared and <partner> <hello@wedding.jaredramirez.omg.lol>`, on the domain Resend will verify.
- A Resend account, and an API key with sending access only, made once the domain is added there.
- Access to the omg.lol dashboard for `jaredramirez.omg.lol`.
- Admin on the GitHub repository, to set its secrets and variable.

## 1. Make the state bucket

OpenTofu's state lives in an S3 bucket of its own, versioned so an old state can be brought back, encrypted at rest and closed to the public; OpenTofu locks it with a lock file beside the state. The state holds no secret: every password goes through a write-only attribute and never reaches it. It does hold the account id, the instance id and the database's endpoint, which is why it is not in the repository, and why the bucket's name, which holds the account id, is given at `tofu init` and written in no file here.

```
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
STATE_BUCKET="wedding-tofu-state-$ACCOUNT"
aws s3api create-bucket --region us-east-1 --bucket "$STATE_BUCKET"
aws s3api put-public-access-block --bucket "$STATE_BUCKET" --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-versioning --bucket "$STATE_BUCKET" --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket "$STATE_BUCKET" --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
```

- Creates: one bucket, under a cent a month.
- Worked: `aws s3api get-bucket-versioning --bucket "$STATE_BUCKET"` says `Enabled`.
- Undo: `aws s3 rb "s3://$STATE_BUCKET"`, only while it is empty, before step 3.

`$STATE_BUCKET` lasts only as long as this shell. In a new one, set it again with the same two lines, `ACCOUNT=...` and `STATE_BUCKET=...`, before any command here that names it. `tofu` needs it only at `init`, since `infra/.terraform/` remembers the bucket after that.

## 2. Write the choices file

`infra/prod.tfvars`, which git ignores because it holds the owner's email address:

```
email_from      = "Names <hello@wedding.jaredramirez.omg.lol>"
email_daily_cap = 100
alert_email     = "you@example.com"
# Let's Encrypt's staging service first; step 6 switches to production.
acme_ca = "https://acme-staging-v02.api.letsencrypt.org/directory"
# false if the account already has GitHub's OIDC provider:
#   aws iam list-open-id-connect-providers
create_github_oidc_provider = true
```

## 3. The first apply

```
cd infra
tofu init -backend-config="bucket=$STATE_BUCKET"
# Only if the account already has Session Manager preferences, which the console makes the
# first time someone opens Session Manager's preferences page:
#   aws ssm describe-document --name SSM-SessionManagerRunShell
# then:
#   tofu import -var-file=prod.tfvars aws_ssm_document.session_preferences SSM-SessionManagerRunShell
tofu plan -var-file=prod.tfvars -out=prod.tfplan
tofu apply prod.tfplan
cd ..
```

- Creates: everything in the table above but the state bucket. RDS takes about 10 minutes.
- Read the plan before applying it: about 40 resources to add, none to change or destroy, and no secret shown in it (write-only values print as `(write-only attribute)`).
- Worked:
  - `tofu -chdir=infra output` lists the outputs.
  - AWS has emailed the alert address a confirmation; follow its link, or no restart note arrives. `aws sns list-subscriptions-by-topic --topic-arn "$(tofu -chdir=infra output -raw alerts_topic_arn)"` then shows a subscription ARN, not `PendingConfirmation`.
  - The server finished its set-up, about 3 minutes after the apply. Open a shell on it, the only way in, since there is no SSH: `aws ssm start-session --region us-east-1 --target "$(tofu -chdir=infra output -raw server_instance_id)"` (this needs an administrator login; the operator's policy in step 11 allows only the tunnel). On it, `cloud-init status --long` says `status: done`; `systemctl is-active caddy` says `active`; `systemctl status wedding-server` says the condition `/etc/wedding/env` is unmet, which is right until the first deploy; `ls -l /etc/wedding/` shows `rds-global-bundle.pem`; `sysctl net.ipv4.tcp_syn_retries` says 3; `/snap/bin/aws --version` answers. `exit` ends the session.
  - If `cloud-init status --long` says `error`, `sudo cat /var/log/cloud-init-output.log` shows the first command that failed; fix `infra/server/cloud-init.yaml` and apply again, which replaces the server.
- **If an apply fails on `aws_db_instance.main` or `aws_ssm_parameter.owner_password`**, RDS and `/wedding/prod/owner-password` may hold different passwords: each run generates a new one, and a failed run may have given it to one and not the other. Before anything else, raise `owner_password` in `local.secret_versions` in `infra/parameters.tf` by one and apply again, which gives both the same new value. If the apply was cut off while RDS was making the instance, OpenTofu marks it tainted, and the next plan says `aws_db_instance.main` is tainted and must be replaced; that replacement would fail on deletion protection. Then, once `aws rds describe-db-instances --region us-east-1 --db-instance-identifier wedding --query 'DBInstances[0].DBInstanceStatus' --output text` says `available`, run `tofu -chdir=infra untaint aws_db_instance.main` first, then raise the version and apply; the plan must change the instance in place, not replace it. If `tofu` was killed hard while RDS was making the instance, the instance is in AWS and not in the state, and the next apply fails with `DBInstanceAlreadyExists`: once the instance is `available`, bring it into the state with `tofu -chdir=infra import -var-file=prod.tfvars aws_db_instance.main wedding`, the import id being the instance's identifier (the AWS provider's documentation at 6.75.0), then raise the version and apply as above. This has not been rehearsed. Check 1 below shows whether they differ: the first deploy's `migrate` fails to log in as `wedding` with `password authentication failed`.
- Undo: "Tearing it all down", at the end.

The four secrets are now in Parameter Store and the master password is on RDS. `/wedding/prod/resend-api-key` does not exist yet: step 8 makes it.

## 4. The DNS records at omg.lol

In the omg.lol dashboard for `jaredramirez.omg.lol`, DNS. The dashboard may want only the part of a name before `.jaredramirez.omg.lol`, such as `wedding`.

| Type | Name | Value | TTL |
| --- | --- | --- | --- |
| A | `wedding.jaredramirez.omg.lol` | `tofu -chdir=infra output -raw server_ip` | 300 |

Add nothing else yet: Resend's records come in step 7. The Elastic IP stays with the server's network interface, so a rebuilt server keeps it and this record never changes.

- Worked: `dig +short wedding.jaredramirez.omg.lol A @1.1.1.1` prints the Elastic IP.
- Undo: delete the record.

## 5. A certificate from Let's Encrypt's staging service

Caddy asked for a certificate at boot, failed while the A record was missing, and keeps retrying with a growing wait. To have it try now, from a shell on the server (step 3): `sudo systemctl restart caddy`.

- Worked: `curl -svk https://wedding.jaredramirez.omg.lol/healthz 2>&1 | grep -i 'issuer'` names a `(STAGING)` issuer. The answer is 502 until the first deploy, since nothing listens on 8080 yet. `sudo journalctl -u caddy -n 50` on the server says `certificate obtained successfully`.
- If it fails: the journal names Let's Encrypt's reason. Usually the A record has not spread yet, or port 80 is not reaching the server.
- Undo: nothing to undo; a staging certificate is worth nothing.

## 6. Switch to Let's Encrypt's production service

Let's Encrypt issues at most five certificates a week for one name, so switch only once the set-up stops changing. The directory is in the server's set-up, so switching replaces the server, which is quick while no release runs on it.

In `infra/prod.tfvars`: `acme_ca = "https://acme-v02.api.letsencrypt.org/directory"`. Then:

```
tofu -chdir=infra plan -var-file=prod.tfvars -out=prod.tfplan
tofu -chdir=infra apply prod.tfplan
```

- The plan replaces `aws_instance.server` and nothing else. The old server goes first, then the new one takes the same network interface and Elastic IP, so two servers tagged `wedding-server` never run at once.
- Worked: after about 3 minutes, `curl -sv https://wedding.jaredramirez.omg.lol/healthz 2>&1 | grep -iE 'issuer|SSL certificate verify ok'` shows a Let's Encrypt issuer without `(STAGING)`, and curl trusts it with no `-k`.
- Undo: set the staging directory back and apply again. Go back to staging whenever later changes to the server's set-up mean several rebuilds in a week.

## 7. The Resend domain and its records

In Resend, Domains, add `wedding.jaredramirez.omg.lol`, region `us-east-1`. Resend shows the records to add; copy its values exactly, since the DKIM key is the account's own. For that domain they have this shape:

| Type | Name | Value | Priority |
| --- | --- | --- | --- |
| TXT | `resend._domainkey.wedding.jaredramirez.omg.lol` | `p=MIGfMA0...`, the DKIM key Resend shows | |
| MX | `send.wedding.jaredramirez.omg.lol` | `feedback-smtp.us-east-1.amazonses.com` | 10 |
| TXT | `send.wedding.jaredramirez.omg.lol` | `v=spf1 include:amazonses.com ~all` | |
| TXT | `_dmarc.wedding.jaredramirez.omg.lol` | `v=DMARC1; p=none;` | |

The last is optional; Resend recommends it, and some inboxes trust a sender more with it.

- Worked: Resend shows the domain as Verified, usually within minutes.
- Undo: delete the records and the domain in Resend.

## 8. Fill in Resend's key

In Resend, API Keys, create a key with Sending access, for this domain only. Store it without putting it in an argument or the shell's history: `read -rs` takes it with nothing shown, so paste it and press Enter. `printf %s` passes it on without the newline Enter adds, which `sync-env` would refuse.

```
read -rs KEY
printf %s "$KEY" | aws ssm put-parameter --region us-east-1 --name /wedding/prod/resend-api-key --type SecureString --overwrite --value file:///dev/stdin
unset KEY
```

Every parameter written by hand in this runbook goes in this way, or from a command's output through `printf %s "$(...)"`, which drops the trailing newline the same way. Never type a secret after `--value`, and never end one with Enter and Ctrl-D into `file:///dev/stdin`: the newline stays in the value.

- Worked: `aws ssm describe-parameters --region us-east-1 --parameter-filters Key=Name,Values=/wedding/prod/resend-api-key --query 'Parameters[].[Name,Type]' --output text` says `SecureString`. Never run `get-parameter` with `--with-decryption` in a conversation with an agent.
- A key stored as `String`, or with a newline or space at its end, is refused by `sync-env`, naming the parameter; store it again as above.
- Undo: `aws ssm delete-parameter --region us-east-1 --name /wedding/prod/resend-api-key`, and revoke the key in Resend.

## 9. The repository's settings

The deploy workflow reads two secrets, kept as secrets so the log masks the account id they hold, and one variable that turns it on. Until `DEPLOY_ENABLED` is `true`, every deploy job is skipped, so merging to `main` before this point fails nothing.

```
gh secret set AWS_DEPLOY_ROLE_ARN --body "$(tofu -chdir=infra output -raw deploy_role_arn)"
gh secret set RELEASES_BUCKET --body "$(tofu -chdir=infra output -raw releases_bucket)"
gh variable set DEPLOY_ENABLED --body true
```

- Worked: `gh secret list` and `gh variable list` show them.
- Undo: `gh variable set DEPLOY_ENABLED --body false` stops deploys at once; `gh secret delete` removes the others.

**A run on `main` is root on the server.** The CI role may send Run Command only with `AWS-RunShellScript` to the one server, but that document runs any script as root, and root can read every parameter through the instance's role, the owner's password and Resend's key included. So whoever can push to `main`, or change a workflow that runs on it, holds every secret. Keep `main` to the owner: no other collaborator with write access, and branch protection if one is ever added.

## 10. The first deploy

```
HEAD_SHA="$(gh api 'repos/{owner}/{repo}/commits/main' --jq .sha)"
gh workflow run deploy.yml --ref main
sleep 10
gh run watch "$(gh run list --workflow deploy.yml --event workflow_dispatch --commit "$HEAD_SHA" --limit 1 --json databaseId --jq '.[0].databaseId')"
```

The run is picked by its commit and its event, so an earlier run, such as the skipped one of the last push, is never the one watched. If `gh run watch` says no run was given, the new one has not appeared yet: run the last line again.

Every later push to `main` deploys on its own. The four jobs, each needing the one before:

1. **test**: `ci.yml`'s checks.
2. **build**: builds `wedding-server` and `wedding-release` on Ubuntu 24.04 with `-Doptimize=ReleaseSafe -Dbuild-id=<commit> -Dcpu=x86_64_v3`, packs them with `static/` and nothing else (the `wedding` tool and the tests' stub are never built into it), and uploads `releases/<commit>.tar.gz`. It builds from nothing: the compiler is downloaded afresh from ziglang.org and checked against its published SHA-256, and no Actions cache is restored, since every workflow on `main` can write that cache. A build from an empty cache took 1 minute 51 seconds in the test container; on GitHub's 4-core runner expect a few minutes.
3. **migrate**: on the server, downloads the release, checks its SHA-256 against the one the build job computed, unpacks it into `/opt/wedding/releases/<commit>/`, runs `wedding-release sync-env` and then `wedding-release --env-file /etc/wedding/owner.env migrate`.
4. **deploy**: on the server, `wedding-release activate <commit>`. Once it exits 0, and only then, it removes every release in `/opt/wedding/releases/` but `current`, `previous` and the five newest, so the 8 GB disk never fills. A failure there prints `could not remove old releases; the deploy is live` and the job still passes. The tarballs in the bucket expire after 90 days.

**Only the head of `main` deploys.** Jobs 2 and 3 each first check that the run's commit is `main`'s newest, and otherwise stop with one line, `<commit> is not the head of main, <head> is`, before they change anything; job 4 checks the same on a rerun. Its first attempt does not: it runs only after this run's own migrate, and refusing it then would leave the migration without its release. So rerunning an old run, or its failed jobs, never deploys an older commit. If GitHub cannot be asked, the line says `could not read the head of main`, and running the failed jobs again is safe. Going back is a revert on `main`, pushed as a new commit. The reason: migrations never go back. Each one leaves the schema usable by the release before it (design.md, "Migrations"), and no further: a release two or more migrations old must never meet the newer schema.

How a job on the server fails and shows its output:

- Jobs 3 and 4 send a fixed list of single commands through Systems Manager Run Command (`AWS-RunShellScript`), which runs the list as one script. Its first line is `set -eu`, so the first command that fails stops it with that command's status, and Run Command reports `Failed`. The job then prints the script's standard output and standard error (up to 24,000 characters of each), its status and exit code, and fails on any status but `Success`. A step that never ends is cut by the script's 9-minute timeout, and the job's 15.
- No command prints a secret: `sync-env` names parameters and never their values, `migrate` and `activate` print no setting, and the instance id is masked in the log.
- Job 4 prints `activate`'s exit status and what it means: 0 live; 1 the new release failed its check and the one before is running again; 2 stopped before anything changed; 3 no release is proved to answer; 4 a standard descriptor was closed. **During a database outage every release answers 503, so `activate` rolls a good release back, the one before fails too, and it exits 3 with the site as down as it was.** Deploy again once the database answers.
- If `sync-env` or `migrate` fails, job 4 never runs and the running release is untouched. A failed checksum or unpack leaves no tarball behind; job 4 also removes any left by a killed run. One exception: after a failed `migrate`, `/etc/wedding/env` may hold an app password the role does not have yet; see "Rotating a password".

Two pushes close together: the whole workflow is one concurrency group with `cancel-in-progress: false`, so the second run waits until the first has finished all four jobs. A third push made while the second waits replaces the second, so the newest commit is the one deployed and a commit in between is skipped. **A push that lands while a run is under way turns that run red**, at job 2 or 3 with `is not the head of main`, before it changes anything: this is expected, since the newer run deploys both commits. A run whose job 3 has passed goes on to activate its commit all the same, and the newer run follows.

- Worked: job 4 ends `activate: releases/<commit> answers /healthz` and exit 0, and `curl -s https://wedding.jaredramirez.omg.lol/healthz` answers `ok`. On the server, `ls -l /opt/wedding/` shows `current` pointing at the release.
- Undo: revert the commit on `main` and push, which deploys the revert; only `main` may deploy, since the CI role trusts no other ref. Faster, from a shell on the server, and only to the one release before: `P=$(readlink /opt/wedding/previous | cut -d/ -f2)`, then `sudo /opt/wedding/releases/$P/wedding-release activate "$P"`. Never activate a release older than `previous` by hand, for the reason above. After a by-hand rollback, the next commit that brings a migration is refused until one without a migration has deployed, which the revert does ("A migration without its release"). A migration is undone only by a point-in-time restore ("Restoring the database").

## 11. The operator's access

What the owner's own login needs for every `prod` command, as a policy to attach by hand. OpenTofu does not make it: the owner's login is not this configuration's. It allows `ec2:DescribeInstances`; `ssm:StartSession` with `AWS-StartPortForwardingSessionToRemoteHost` only, through the instance tagged `wedding-server` only; `ssm:TerminateSession`, `ssm:ResumeSession` and `ssmmessages:OpenDataChannel` on the owner's own sessions, which AWS's sample policies pick by the tag Session Manager puts on each session, `aws:ssmmessages:session-id`, equal to the caller's `aws:userid`; `ssm:DescribeSessions`; and `ssm:GetParameters` and `kms:Decrypt` on `database-host`, `app-password` and `query-password`, never `owner-password`, `secret-key` or `resend-api-key`.

That last "never" is a convention, not a limit. AWS's port-forwarding document forwards to any host and port the server can reach, the instance's metadata service at 169.254.169.254 included, and the credentials it hands out are the server's role, which reads every parameter. So this login can get every secret if it tries; the policy only keeps `wedding` from reading the rest by accident. A session document of our own that fixes the host would close it, and this configuration does not make one. Give this policy only to someone trusted with every secret.

```
tofu -chdir=infra output -raw operator_policy_json > data/operator-policy.json
aws iam put-user-policy --user-name <your IAM user> --policy-name wedding-operator --policy-document file://data/operator-policy.json
curl -fsSo data/rds-global-bundle.pem https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem
```

For a role, such as one IAM Identity Center gives, use `aws iam put-role-policy --role-name <role>` instead, or add it to the permission set. An administrator login needs none of this; the policy is for a login that should do nothing else.

- Worked: `wedding report prod` prints the report (check 6 below).
- Undo: `aws iam delete-user-policy --user-name <your IAM user> --policy-name wedding-operator`.

## 12. The checks only AWS can run

In this order: each needs the ones before it. These are design.md's "What 7b and 7c provide" and implementing.md's owner checks, with the commands. Record each result in the coordinator's thread.

0. **`wedding` builds and runs on a Mac**, before the first `prod` command from one. Nobody has built it there: a cross-build from Linux stops in pg.zig's translate-c for lack of macOS OpenSSL headers. On each Mac that will send invitations: `nix develop path:./nix -c zig build`, then `wedding report dev` after `wedding dev-db`. If it fails, stop and tell the coordinator.
1. **RDS's certificate chains to the global bundle, over verify-full.** From the server: the first deploy's `migrate` connected with `sslmode=verify-full` (job 3's log says what it applied), and `sudo journalctl -u wedding-server | grep 'database: connected'` shows the server did. Then through the tunnel from a laptop, where `wedding` checks the chain and that the certificate names the host in `/wedding/prod/database-host`: `wedding report prod` prints the report. If job 3's `migrate` instead says `password authentication failed` for `wedding`, RDS and `/wedding/prod/owner-password` differ, as after a failed first apply: raise `owner_password`'s version and apply again (step 3), then run the deploy again.
2. **RDS takes the five session settings.** The settings are the session's own, so they show in the query's own session:

   ```
   wedding query prod "select name, setting, source from pg_settings where name in ('tcp_keepalives_idle', 'tcp_keepalives_interval', 'tcp_keepalives_count', 'tcp_user_timeout', 'client_connection_check_interval') order by name"
   ```

   Expected: `client_connection_check_interval` 5000, `tcp_keepalives_count` 3, `tcp_keepalives_idle` 30, `tcp_keepalives_interval` 10, `tcp_user_timeout` 60000, each with source `client`. Anything else, tell the coordinator with the output: RDS changed or refused one. The parameter group sets none of them: `aws rds describe-db-parameters --region us-east-1 --db-parameter-group-name wedding-postgres18 --source user --query 'Parameters[].ParameterName'` lists `rds.force_ssl` alone.
3. **The master user can run `migrate`'s role step.** Job 3's log of the first deploy says each role is made. Then, as `wedding_query`, `pg_authid` is refused: `wedding query prod "select rolpassword from pg_authid"` exits non-zero with a `permission denied` from Postgres.
4. **The instance role reads the eight parameters, decrypted.** Job 3's log says `sync-env: wrote /etc/wedding/env and /etc/wedding/owner.env, mode 0600, from 8 parameters`. On the server, `sudo ls -l /etc/wedding/` shows both files `-rw------- root root`.
5. **`activate` against the real unit: a restart, a rollback, and a crash loop rolled back.** The first deploy was the restart. For the rest, from a shell on the server:

   ```
   GOOD=$(readlink /opt/wedding/current | cut -d/ -f2)
   BAD=badc0de000000000000000000000000000000000000000000000000000000001
   sudo install -d -m 0755 /opt/wedding/releases/$BAD
   sudo cp -R /opt/wedding/releases/$GOOD/static /opt/wedding/releases/$BAD/
   printf '#!/bin/sh\nexit 1\n' | sudo tee /opt/wedding/releases/$BAD/wedding-server > /dev/null
   sudo chmod 0755 /opt/wedding/releases/$BAD/wedding-server
   sudo /opt/wedding/releases/$GOOD/wedding-release activate $BAD; echo "exit $?"
   sudo /opt/wedding/releases/$GOOD/wedding-release activate $GOOD; echo "exit $?"
   sudo rm -r /opt/wedding/releases/$BAD
   ```

   Expected: the first says it failed its check and went back, and exits 1 after about 40 seconds, with `systemctl show -p Result wedding-server` still `success` (no start limit hit); the restart note arrives by email, at most three; the second exits 0. In the container it took 40.6 seconds and 14 restarts.
6. **The tunnel**, with a login that has the operator's policy from step 11 and nothing more, not an administrator's: an administrator passes every check here whatever the policy says. `wedding report prod` runs, opening its session within 60 seconds. Then `aws ssm describe-sessions --region us-east-1 --state History --max-results 5 --query 'Sessions[].[SessionId,Status,EndDate]' --output text` shows that session `Terminated`. Run `wedding tunnel prod`, press Ctrl-C, and check the same: `Terminated`, not `Connected` or `TimedOut`, proves the plugin ends the session on the SIGINT `wedding` sends; if not, the plugin takes another signal, and `endSession` in `src/tools/env.zig` must send that one. Last, the idle timeout: run `wedding tunnel prod`, leave it for 21 minutes with no client connected, and check the session ended on its own (`TimedOut` in the history, and the local port closed). Whether Session Manager's idle timeout applies to a port-forwarding session is unverified.
7. **The real CLI's JSON matches the tests' stub.** Checks 4 and 6 passing show it: `sync-env` parses `get-parameters`' `Parameters`, `InvalidParameters`, `Name`, `Type` and `Value`, and the tunnel parses `describe-instances` with its `--query`.
8. **A real Resend send from the server**, once the domain is verified: implementing.md's owner check for package 6. With the guest list imported (`wedding import prod data/guests.csv`, dry run first), sign in on the site with your own email: the code arrives once, and `wedding outbox prod` shows it sent. Then store a wrong key the way step 8 stores one (`read -rs KEY`, typing any letters, then the `printf` line and `unset KEY`, so the value is wrong and not malformed: a newline would have `sync-env` refuse it before the server sees it), and on the server run `sudo /opt/wedding/current/wedding-release sync-env` and `sudo systemctl restart wedding-server`; ask for a code, see `wedding outbox prod` show `account_refused`, put the right key back the same way, run `sync-env` and restart again, and see that row go once.
9. **Caddy in front of the real server.** From a laptop:
   - `curl -s -o /dev/null -w '%{http_code}\n' "https://wedding.jaredramirez.omg.lol/$(head -c 9000 /dev/zero | tr '\0' a)"` answers 431 at once.
   - `curl -s -o /dev/null -w '%{http_code} %{http_version}\n' https://wedding.jaredramirez.omg.lol/` answers `200 2`.
   - On the server, `sudo journalctl -u wedding-server | grep -c 'X-Forwarded-For is missing'` is 0: Caddy writes the header.
   - Static files, with the deployed commit, `main`'s head: `curl -sI "https://wedding.jaredramirez.omg.lol/static/css/site.css?v=$(gh api 'repos/{owner}/{repo}/commits/main' --jq .sha)"` shows `cache-control: public, max-age=31536000, immutable`; `curl -sI https://wedding.jaredramirez.omg.lol/` shows `cache-control: no-store`.
   - Once, from a real phone on mobile data, over HTTP/2: open an invite link, sign in with the emailed code, and save an RSVP. Over HTTP/2 the 3 KB header budget covers the path and every header together, not the request line alone: with curl's few headers, a 3,045-byte path went through and 3,046 got 431. A phone sends more headers, a cookie and a long user agent among them, so this is the check that the site's real requests fit. A page that answers 431, or a connection error on an ordinary page, means they do not: tell the coordinator.
10. **The service cannot reach the instance's credentials.** On the server: `sudo systemd-run --wait --pipe -p IPAddressDeny=169.254.0.0/16 curl -s -m 3 http://169.254.169.254/latest/meta-data/ ; echo $?` fails with a timeout, as wedding-server's own unit does; and `sudo systemd-analyze security wedding-server` says about 1.3, `OK`.
11. **A snapshot restored into a scratch instance**: "The restore drill", below. Package 7 is not done without it.
12. The other owner checks in implementing.md that need a Mac or a phone: `wedding fuzz` failing on a Mac (package 0), the calendar file in Apple and Google Calendar (package 3), and the test round of texts with one phone without iMessage (package 5), before any real invitation.

## What to watch in the first hour

- **Restart emails.** Each is a crash, a panic or an OOM kill; a deploy's restart sends none. One is worth reading the journal for; three in an hour means something is wrong. On the server, `systemctl show -p NRestarts wedding-server` counts them since the last deploy.
- **The server's log**: `sudo journalctl -u wedding-server -f`. Each request is one line. Look for `error` lines, `StoredRowInvalid`, `database: ` lines, and the warning that `X-Forwarded-For is missing`, which means the proxy is not the Caddy here.
- **Email**: `wedding outbox prod`. `account_refused` means Resend refuses the key or the domain: every email waits until it is fixed. `provider_unavailable` needs only waiting.
- **Caddy**: `sudo journalctl -u caddy -n 100`: certificate errors, or `dial tcp 127.0.0.1:8080: connect: connection refused` lines outside a deploy, which mean the server is down. Those lines hold no path or header: the log filter deletes them, since an invite link's token is in its path. Caddy is restarted whenever it exits, as the server is, and sends the same restart note, naming `caddy.service`; `systemctl show -p NRestarts caddy` counts its restarts.
- **RDS**: in the console, the instance's CPU, free memory and connections. Connections stay at about 10 (the server's pool, the worker's and a tunnel).
- The site from a phone on mobile data: the link in a text, the sign-in code, the RSVP.

## The restore drill

Package 7 is not done until a snapshot has been restored into a scratch instance, its guest counts compared, and the instance deleted. About 20 minutes and a few cents.

```
aws rds create-db-snapshot --region us-east-1 --db-instance-identifier wedding --db-snapshot-identifier wedding-drill
aws rds wait db-snapshot-available --region us-east-1 --db-snapshot-identifier wedding-drill
aws rds restore-db-instance-from-db-snapshot --region us-east-1 --db-instance-identifier wedding-drill --db-snapshot-identifier wedding-drill --db-instance-class db.t4g.micro --db-subnet-group-name wedding --vpc-security-group-ids "$(aws ec2 describe-security-groups --region us-east-1 --filters Name=group-name,Values=wedding-database --query 'SecurityGroups[0].GroupId' --output text)" --db-parameter-group-name wedding-postgres18 --no-publicly-accessible --no-multi-az --no-deletion-protection
aws rds wait db-instance-available --region us-east-1 --db-instance-identifier wedding-drill
DRILL_HOST="$(aws rds describe-db-instances --region us-east-1 --db-instance-identifier wedding-drill --query 'DBInstances[0].Endpoint.Address' --output text)"
```

Compare the counts: the live database's first, then the copy's, through a tunnel of its own to the copy on local port 55432. The snapshot holds the roles and their passwords, so `wedding_query`'s password works on it.

```
wedding query prod "select (select count(*) from parties) as parties, (select count(*) from guests) as guests, (select count(*) from email_outbox) as emails"
aws ssm start-session --region us-east-1 --target "$(tofu -chdir=infra output -raw server_instance_id)" --document-name AWS-StartPortForwardingSessionToRemoteHost --parameters "host=$DRILL_HOST,portNumber=5432,localPortNumber=55432"
```

In a second terminal, while that session runs:

```
PGPASSWORD="$(aws ssm get-parameters --region us-east-1 --names /wedding/prod/query-password --with-decryption --query 'Parameters[0].Value' --output text)" psql "host=$DRILL_HOST hostaddr=127.0.0.1 port=55432 dbname=wedding user=wedding_query sslmode=verify-full sslrootcert=data/rds-global-bundle.pem" -c "select (select count(*) from parties) as parties, (select count(*) from guests) as guests, (select count(*) from email_outbox) as emails"
```

- Worked: the counts match, taking into account anything changed since the snapshot.
- Undo, which is the drill's last step: Ctrl-C the session, then

  ```
  aws rds delete-db-instance --region us-east-1 --db-instance-identifier wedding-drill --skip-final-snapshot --delete-automated-backups
  aws rds delete-db-snapshot --region us-east-1 --db-snapshot-identifier wedding-drill
  ```

## Manual snapshots

Take one before the invitations go out and one before the wedding. A manual snapshot stays until it is deleted, and costs $0.095 per GB-month of the data it holds, cents here.

```
aws rds create-db-snapshot --region us-east-1 --db-instance-identifier wedding --db-snapshot-identifier wedding-before-invitations
aws rds describe-db-snapshots --region us-east-1 --db-instance-identifier wedding --snapshot-type manual --query 'DBSnapshots[].[DBSnapshotIdentifier,Status,SnapshotCreateTime]' --output table
```

## Restoring the database

For a migration that damaged data, or any mistake: restore to a moment in the last 7 days into a new instance, check it, then make the app use it.

```
aws rds restore-db-instance-to-point-in-time --region us-east-1 --source-db-instance-identifier wedding --target-db-instance-identifier wedding-restored --restore-time 2027-05-01T14:00:00Z --db-instance-class db.t4g.micro --db-subnet-group-name wedding --vpc-security-group-ids <the wedding-database group> --db-parameter-group-name wedding-postgres18 --no-publicly-accessible --no-multi-az
```

Check it as in the drill. To switch: put its endpoint in the parameter, `aws ssm put-parameter --region us-east-1 --name /wedding/prod/database-host --type String --overwrite --value "<its endpoint>"`, and on the server run `sync-env` and `activate` of the current release (as in "Rotating a password").

**The next `tofu apply` puts the old endpoint back.** OpenTofu manages `/wedding/prod/database-host` as the old instance's address, so any apply, for any reason, sets the parameter back to `wedding`, and the next deploy's `sync-env` points the site at the damaged database. Run no apply until the configuration names the new instance. To make it do so, tell the coordinator, who decides; the steps would be to set `identifier = "wedding-restored"` in `infra/database.tf`, then `tofu -chdir=infra state rm aws_db_instance.main` and `tofu -chdir=infra import -var-file=prod.tfvars aws_db_instance.main wedding-restored`, and then read the plan: it must not replace the instance, and must leave `database-host` at the new endpoint. The old instance is then outside OpenTofu, to delete by hand once nobody needs it. None of this has been rehearsed.

## Rotating a password

`sync-env` puts a new `wedding_app` password in `/etc/wedding/env` before `migrate` sets it on the role, so between the two a restart of the server cannot log in. Rotate in this order, from a laptop and then a shell on the server:

Before step 1, note the parameter's version, which step 3 puts back if `migrate` fails: `aws ssm get-parameter --region us-east-1 --name /wedding/prod/app-password --query Parameter.Version --output text`, say 4.

1. Raise the password's version in `local.secret_versions` in `infra/parameters.tf`, and apply: OpenTofu writes a new value to the parameter. For the owner's password the same version changes RDS's master password too, and RDS applies it at once.
2. On the server, with `C=$(readlink /opt/wedding/current | cut -d/ -f2)`: `sudo /opt/wedding/current/wedding-release sync-env`, then `sudo /opt/wedding/current/wedding-release --env-file /etc/wedding/owner.env migrate`, then `sudo /opt/wedding/current/wedding-release activate "$C"`. Do not wait for a push.
3. If `migrate` fails: put the value from before step 1 back in Parameter Store and run `sync-env` again before anything restarts the server. Put the version noted before step 1 back by its number, without printing it and without the newline `--output text` ends it with, which `printf %s "$(...)"` drops:

   ```
   N=/wedding/prod/app-password
   V=4
   printf %s "$(aws ssm get-parameter --region us-east-1 --name "$N:$V" --with-decryption --query Parameter.Value --output text)" | aws ssm put-parameter --region us-east-1 --name "$N" --type SecureString --overwrite --value file:///dev/stdin
   ```

   Named by its version, it is safe to run again: each run puts back the same value. Never pick the value by its place in `get-parameter-history`, since each put moves it. The next apply leaves it, since a write-only value is sent only when its version in `local.secret_versions` changes. Leave that raised version as it is: lowering it is a change too, and the next apply would write a new password again.

The owner's and the query role's passwords have no such gap: nothing running logs in with them. After a new owner password, the next `migrate` logs in with it.

## Changing a database parameter

The parameter group sets only `rds.force_ssl`, and every parameter in it is `pending-reboot`: a change reaches the database only at a reboot the owner chooses. Never apply a parameter at once while guests use the site: a reload of a setting Postgres reports to clients, such as `TimeZone`, `DateStyle` or `default_transaction_read_only`, reaches every session, and pg.zig can end the server when that message arrives between a failed statement's error and its ReadyForQuery (`upstream-bugs.md`). The server restarts in about 5 seconds, behind Caddy's retries, but the statement is lost.

To change one: add it to `aws_db_parameter_group.main` with `apply_method = "pending-reboot"`, apply, and at a quiet hour `aws rds reboot-db-instance --region us-east-1 --db-instance-identifier wedding`. A reboot takes a minute or two; the site's `/healthz` answers 503 meanwhile, and the first request on each pooled connection afterwards answers 500 once. Minor version upgrades, on by default, happen the same way in the Tuesday maintenance window, 03:00 to 03:30 Eastern standard time.

## Rebuilding the server

The server keeps no data. `tofu -chdir=infra apply -replace=aws_instance.server -var-file=prod.tfvars` replaces it: the old one goes first, the new one takes the same network interface and Elastic IP, runs cloud-init, and gets a new certificate (mind Let's Encrypt's five a week). It has no release until a deploy: `gh workflow run deploy.yml --ref main`. The site is down from the old server's end until that deploy's job 4, about 15 minutes in all. A changed `infra/server/` file replaces it the same way at the next apply, so read every plan.

## A tunnel left open

A `wedding` killed with SIGKILL or a panic leaves its session open, a port on 127.0.0.1 to the production database, until the 20-minute idle timeout ends it. On the laptop, `pgrep -af session-manager-plugin` lists it; `kill -INT <pid>` ends it. In AWS, `aws ssm describe-sessions --region us-east-1 --state Active` lists it and `aws ssm terminate-session --region us-east-1 --session-id <id>` ends it.

## A migration without its release

Job 3 writes the commit to `/opt/wedding/migrated` on the server when it applied a migration, and job 4 writes it once `activate` has made that commit current. When the file does not name the running release, a commit was migrated and never made current: its job 4 failed its health check and `activate` went back, the run was cancelled while job 3 ran on the server, which Run Command finishes even after GitHub cancels, or a release was activated by hand. The running release is then one migration behind, which is allowed. Another migration would make it two, so job 3 of a commit whose tree holds a migration the database lacks stops with `migrate: refused: releases/<m>, the last release migrated or deployed, is not the running release (releases/<c>), so another migration would leave the running release two behind; see "A migration without its release" in infra/README.md`, changing nothing. Any commit on top of the refused one still holds its migration file, so it is refused too, until a commit whose tree holds no migration the database lacks has deployed.

A revert of the migrated commit is such a commit: it deploys and satisfies the guard, while the old migration stays applied and unknown to the running release, and the migration after it would then pass with no warning. design.md's Migrations rule forbids that push: a migration that removes or changes what an earlier one replaced waits until the earlier one's release is live, and a reverted one never was.

The guard catches a migration whose release never went live. It cannot catch two migrations reaching one deploy, which happens when they are pushed together, or when the second is pushed while the first one's run is still in its test or build job or waiting its turn. design.md's Migrations rule covers that: push a migration that removes or changes what an earlier one replaced only once the earlier one's release is live. Job 3 prints a warning naming the pending migrations whenever more than one is pending, and goes on. It fires only when two are pending in one migrate, so a run without it proves nothing about the rule.

When job 3 fails at or after its `migrate` line, the schema may be migrated although the marker was not written: `migrate` may have committed before reporting a timeout (design.md, Migrations), or the list died between the two. Before pushing anything that brings a migration, ask the failed commit's own binary, which job 3 unpacked before its `migrate` line: `sudo /opt/wedding/releases/<commit>/wedding-release --env-file /etc/wedding/owner.env migrate --status`. The running release's binary cannot tell, since it does not know the new migration and says `0 pending` either way. If the failed commit's binary lists its migration as pending, the migration failed cleanly and nothing is behind. If it shows nothing pending, the migration is applied: run that run's failed jobs again, which finds nothing pending, activates the commit and records it. If `/opt/wedding/releases/<commit>/` is gone, because a later deploy's cleanup removed it or the server was rebuilt, running the failed jobs again while the commit is still `main`'s head unpacks it again and does the same; once it is not, tell the coordinator before pushing a migration.

If job 4 printed `could not record the running release; the deploy is live`, fix what stopped the write, such as a full disk, and run job 4 again, which records it. Until then the next commit with a migration is refused although nothing is behind.

To go on, from a shell on the server:

- If the migrated release answers now, as after a passing database outage: `M=$(cat /opt/wedding/migrated)`, then `sudo /opt/wedding/releases/$M/wedding-release activate "$M"`. Once it exits 0, run the refused run's failed jobs again (`gh run rerun <run id> --failed`).
- If it does not, push one commit that reverts the refused commit's migration file together with the fix, so its tree holds no migration the database lacks; it deploys and becomes current. Once it is live, push the migration again. A fix alone, on top of the refused commit, is refused too, since it still carries that migration.

## Turning deploys off

`gh variable set DEPLOY_ENABLED --body false`. The next push runs no deploy job; the one running finishes.

## Tearing it all down

Everything but the state bucket, after the wedding or to start again. Deletion protection stops the database's destroy until it is turned off, and the destroy still leaves a final snapshot, `wedding-final`, and the automated backups until their 7 days pass.

1. `gh variable set DEPLOY_ENABLED --body false`.
2. In `infra/database.tf`, set `deletion_protection = false`, and apply.
3. Empty the releases bucket, which the destroy cannot delete while it holds anything: `aws s3 rm "s3://$(tofu -chdir=infra output -raw releases_bucket)" --recursive`. Then `tofu -chdir=infra destroy -var-file=prod.tfvars`.
4. Delete `/wedding/prod/resend-api-key`, which OpenTofu never made (step 8's undo), the A record and Resend's records at omg.lol, and revoke the key in Resend.
5. Detach the operator's policy (step 11's undo), and delete the repository's two secrets.
6. When the final snapshot is no longer wanted: `aws rds delete-db-snapshot --region us-east-1 --db-snapshot-identifier wedding-final`, and every manual snapshot likewise.
7. Last, the state bucket: every version of the state must go first, `aws s3api delete-objects` on each version `aws s3api list-object-versions` lists, then `aws s3 rb "s3://$STATE_BUCKET"`.

## What was measured before go-live

Measured on the development machine, with nothing in AWS. A ReleaseSafe `wedding-server` ran against the development database with `MAILER=resend`, a made-up key and `api.resend.com` resolving to 192.0.2.1 only, and an empty outbox; Caddy 2.11.9, the build cloud-init installs, ran this Caddyfile with the site's name replaced by a plain-HTTP port. Where a number could only come from the raw head Caddy sends, a stand-in upstream recorded it.

### What the Caddyfile's limits do

| Attack | Straight to the server | Through Caddy |
| --- | --- | --- |
| A request line of 9,000 bytes | No answer; reset after 10.9 s | 431 at once |
| 300 idle connections held, then `/healthz` | 10.02 s | 0.015 s |
| 300 connections holding half a header block, then `/healthz` | 10.01 s | 0.001 s |
| A header sent a byte every 0.5 s | Closed at 9.5 s | 400 at 10.0 s, never forwarded |
| A body sent a byte every 0.5 s | Closed at 9.5 s | Cut at 10.0 s, never forwarded |
| 64 chunked bodies of 64,000 bytes that never end, then a `GET` | | None reached the upstream; the `GET` answered in 0.001 s. With `request_buffers` equal to `max_size`, all 64 reached it and held every slot, and the `GET` took 9.0 s |
| 200 requests at once, 2 s each at the upstream | | All 200; at most 64 at the upstream at once; the last waited 7.96 s in Caddy |

- The largest request line Caddy forwards is 7,213 bytes over HTTP/1.1, under http.zig's 8,192; 7,150 or more gets 431 from Caddy. Over HTTP/2 the 3 KB counts the path and every header together: with curl's few headers, a 3,045-byte path went through and 3,046 got 431; from 3,500 bytes curl got a framing error and no answer.
- Header lines: a phone's htmx POST arrives with 27 header lines. Through Caddy to the real server, 56 extra headers still answered 200, and 60 got the server's own 431 at 64 lines, so a request can fill the table only by sending about 60 headers itself, and then gets 431 as designed.
- `X-Forwarded-For`: a visitor's `X-Forwarded-For: 203.0.113.7`, or two such lines, reached the upstream as the one line `X-Forwarded-For: 127.0.0.1`, the address Caddy accepted the connection from; over HTTP/2 the same, `::1`. No `trusted_proxies` is set anywhere. Caddy passes `Forwarded` and `X-Real-Ip` through as sent, which nothing reads.
- A restart: requests every 50 ms through Caddy during a SIGTERM and an immediate start, as `systemctl restart` does: 580 requests, all 200, the slowest 0.25 s. During a SIGKILL and a 5-second wait, as a crash and `RestartSec=5`: 612 requests, all 200, the slowest 5.26 s. Straight to the server, the same crash failed 196 of 608.
- Caching: a static file keeps `cache-control: public, max-age=31536000, immutable`, a page `cache-control: no-store`, and the calendar file and redirects their own headers. Compressed answers add `Vary: Accept-Encoding`.
- A body cut off part-way, with a `Content-Length` or chunked: with gzip, zstd or no compression, curl reported the answer incomplete (exit 18) in every case, so compression never turns a cut-off file into one that looks whole.
- Caddy's log never holds an invite token. Its access log is off, its default. Its own log does log the request with a 502, a 504 and `aborting with incomplete response`; with an invite path, and without the filter, the token was in 5 such lines. With the filter, over every failure tried (the server down, a hang, the upstream closing, a cut-off body, a client that left, a 431, a 413, an over-long HTTP/2 path, TLS for the wrong name, plain HTTP to the TLS port and a dribbled header), it was in none, and each line kept its message and status. Caddy wrote no line at all for the 431, the 413, the HTTP/2 and the TLS errors.
- The server listens on `127.0.0.1` alone; the security group opens 80 and 443 and nothing else.

### What the unit does under systemd

Run in an Ubuntu 24.04 container with systemd 255 as its init, with the units, the Caddyfile and the directories cloud-init makes, a stand-in `aws` that answered from a file and reached nothing, name lookups from `/etc/hosts` alone, where `api.resend.com` was 192.0.2.1, an empty outbox, and the release built on Ubuntu 24.04 as the build job builds it.

- The deploy's commands, as `deploy.yml`'s `jq` writes them: the checksum, the unpack, `sync-env` (both files root's, 0600), then `activate`, which exited 0 after 10.5 s. A wrong checksum stopped the list with exit 1 before `sync-env` ran.
- `kill -9` five times: `/healthz` answered again 5.21 to 5.33 s later each time, `NRestarts` counted 1 to 5, and three restart notes went, then the start limit of the note's unit, `wedding-failed@wedding-server.service.service`, refused the rest. The notes said 1, 2 and 3. A `systemctl restart` set `NRestarts` back to 0.
- Caddy `kill -9`ed four times: it answered through its port again 2.17 to 2.25 s later each time, and sent its own three notes, naming `caddy.service`, through `wedding-failed@caddy.service.service`, whose start limit is its own: the server's notes do not use up Caddy's.
- The prune, as `deploy.yml`'s `jq` writes it, after `activate` exited 0, with eleven entries in `releases/` and `previous` the oldest release: it left `current`, `previous`, the five newest and a name that is not a hash, and removed the other three. With the removal made to fail, the list printed `could not remove old releases; the deploy is live` and exited 0.
- `systemctl stop`: the server's shutdown lines, exit 0, `Result=success`.
- A release that exits at once: `activate` rolled back, exit 1, after 40.6 s and 14 restarts, with no start limit hit. One that answered for 3 seconds and then died: rolled back, exit 1, after 13.6 s.
- In the unit: descriptor 0 is `/dev/null` and 1 and 2 the journal; 4,096 open files allowed; 16 threads and about 16 MB resident; `systemd-analyze security` 1.3, `OK`, and Caddy's unit 3.6. An address in 169.254.0.0/16 answered outside the unit and timed out inside wedding-server's and Caddy's. The service's user could read the certificate bundle and not `/etc/wedding/owner.env`.

### The kernel's connect timeout

A connect to an address that never answers, in a network namespace on Linux 7.3: 136.4 s at `tcp_syn_retries` 6, 19.7 s at 3, 7.2 s at 2. The server sets 3 (`server/60-wedding.conf`).

### What the validators say

`tofu fmt -check`, `tofu validate`, `tofu test` (the plan with mocked providers: every security group's description in the characters EC2 takes, and the user data within EC2's 16 KB), `tflint` with the AWS ruleset 0.50.0 (`infra/.tflint.hcl`), `cloud-init schema`, `systemd-analyze verify`, `caddy validate`, `caddy fmt` and `actionlint` (with shellcheck) pass with nothing to report. `trivy config infra` reports nine findings, each left as it is:

| Finding | Why it stays |
| --- | --- |
| AWS-0104, critical, twice: egress to any address on 443 and 80 | The server reaches Resend, S3, Systems Manager, Let's Encrypt and Ubuntu's mirrors, whose addresses change. VPC endpoints for S3 and Systems Manager would cost about $22 a month and still leave Resend. |
| AWS-0095: the SNS topic is not encrypted | Its messages say a restart happened and hold nothing else. A key of its own costs $1 a month. |
| AWS-0132: the releases bucket uses S3's key, not one of our own | A release is built from this public repository and holds no secret. |
| AWS-0090: the releases bucket is not versioned | Each release has its own name and is never overwritten; any can be built again from its commit. |
| AWS-0089: the releases bucket logs no access | Only the server's and CI's roles may read or write it. CloudTrail records neither's reads by default, since S3 object reads are data events; a release holds nothing secret, so who read one does not matter. |
| AWS-0178: no VPC flow logs | CloudWatch storage costs money, and only 80, 443 and the database's port are open. |
| AWS-0133: no Performance Insights on RDS | Not needed for this load; the console's metrics suffice. |
| AWS-0176: no IAM database authentication | pg.zig logs in with SCRAM passwords; IAM tokens would need code it does not have. |
