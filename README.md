# ZeroDown

Zero-downtime CI/CD pipeline on AWS for [FinImperium](https://github.com/vatsalparmar007):
Jenkins, Docker, AWS (VPC, EC2, IAM, ECR, S3), Nginx and Bash.

> Work in progress. Full architecture, screenshots and runbook come in a later phase.

**Live:** [finimperium.duckdns.org](https://finimperium.duckdns.org) (EC2, while the servers run) ·
[always-on link](https://txdcymaczowzu2cvvda757f4k40dhbcf.lambda-url.ap-south-1.on.aws/) (AWS Lambda)

## Base infrastructure (Phase 1)

All scripts run in **AWS CloudShell**, so no access keys are needed and nothing runs on a laptop.

```bash
git clone https://github.com/vatsalparmar007/zerodown.git && cd zerodown
MY_IP=<your laptop's public IP> ALERT_EMAIL=<you@example.com> bash infra/up.sh
```

| Script | Creates |
|---|---|
| `infra/01-network.sh` | VPC `10.0.0.0/16`, public subnet `10.0.1.0/24`, private subnet `10.0.2.0/24`, internet gateway, route tables, S3 gateway endpoint |
| `infra/02-security-groups.sh` | `jenkins-sg` (your IP + GitHub webhook ranges), `agent-sg`, `app-sg` |
| `infra/03-iam.sh` | `zerodown-ci-role`, `zerodown-app-role` + instance profiles |
| `infra/04-ecr.sh` | ECR repo `finimperium` (immutable tags, lifecycle policy) |
| `infra/05-s3.sh` | Private encrypted backup bucket with expiry rules |
| `infra/06-billing-alert.sh` | $5/month AWS Budget plus a $0.60/day "left running" alert |
| `infra/07-jenkins.sh` | Jenkins controller (t3a.small) + SSH build agent (t3a.medium) on EC2 |
| `infra/08-app.sh` | App server (t3a.small) with Docker + Nginx, deploy files in S3, `zerodown-deploy` SSM document |
| `infra/09-lambda.sh` | Lambda function `zerodown-web` + public URL running the same image |
| `infra/10-https.sh` | DuckDNS names + Let's Encrypt HTTPS for the app and Jenkins (after `infra/duckdns.sh`) |

Delete everything: `bash infra/teardown.sh` (add `--all` to also remove the budget).

Day-to-day helpers:

| Script | Use it when |
|---|---|
| `infra/stop-all.sh` | You finish working: stops every ZeroDown instance so it stops costing money |
| `infra/start-all.sh` | You start working: starts them and prints the new public IPs |
| `infra/update-my-ip.sh` | Your IP changed: `MY_IP=<new IP> bash infra/update-my-ip.sh --add` |
| `infra/jenkins-down.sh` | Permanently delete the Jenkins instances |
| `infra/app-down.sh` | Permanently delete the app server |
| `infra/secrets.sh <env>` | Enter the app's secrets for `prod` or `staging` (hidden prompt, stored encrypted in SSM) |
| `infra/deploy-remote.sh <env> <tag>` | Deploy, roll back (`--rollback`) or check (`--status`) by hand |

Every script is idempotent: it finds resources by their `Name` tag and only creates what's missing.

### Decisions
Highlights below; the full list with reasons and trade-offs is in [decisions.md](decisions.md).
- **No NAT gateway** (~$35/month). Instances sit in the public subnet behind tight security
  groups; the private subnet is reserved for a future managed database.
- **IAM roles, not access keys**, on every EC2 instance, scoped to one ECR repo and one S3 prefix.
- **Immutable image tags**: each image is tagged with its git commit SHA and can never be overwritten.

## Containerized app (Phase 2)

FinImperium is packaged as a Docker image (see its `Dockerfile`):

- **Multi-stage build** on `node:22-alpine` with Next.js standalone output: 325 MB final image
- **Non-root** container user (`nextjs`, uid 1001)
- **Health check** at `/api/health`, which reports the git commit the container was built from
- **No secrets in the image**: only the public Clerk key is a build argument; everything else is
  passed when the container starts
- `docker-compose.yml` runs the app behind **Nginx**, which only starts once the app is healthy

## Jenkins on EC2 (Phase 3)

```
 GitHub ──webhook──▶ zerodown-jenkins (controller, 0 executors)
                          │  SSH (ed25519 key, host key pinned)
                          ▼
                     zerodown-agent (label: docker linux)
                     Java 21 · git · Docker · AWS CLI via zerodown-ci-role
```

- **Controller schedules, agent builds:** the controller runs no builds itself.
- **No keys to copy:** the controller generates its SSH key at boot; only the public key travels (via
  S3) to the agent, and the Jenkins credential is created from the key file on the server.
- **No SSH key pairs for admins:** shells are opened with AWS Session Manager.
- **Verified:** the `agent-smoke-test` job ran on the agent with Java 21, git, Docker 25 and the IAM role.

## CI pipeline (Phase 4)

FinImperium's `Jenkinsfile` runs on the build agent for every branch and pull request:

| Stage | What happens |
|---|---|
| Prepare | Short commit SHA becomes the build name and image tag |
| Lint | ESLint in a throwaway `node:22-alpine` container (errors fail the build) |
| Build image | Multi-stage Docker build, tagged `finimperium:<sha>` |
| Security scan | Trivy (pinned by digest) scans the image; a fixable CRITICAL issue fails the build |
| Push to ECR | `main` only, using the agent's IAM role; skipped if the tag already exists |
| Cleanup | ECR logout, image removed, workspace wiped |

First run: lint 0 errors → image built (325 MB) → pushed to ECR (121 MB compressed) in about 4.5 minutes,
and GitHub shows Jenkins' ✅ on the commit.

### Security scan (Phase 4b)

Every image is scanned with Trivy before it can reach ECR. The scanner is pinned by digest (after the
March 2026 Trivy supply-chain incident), runs without root or the Docker socket, and scans an exported
copy of the image.

| | Before | After |
|---|---|---|
| Fixable CRITICAL | 4 | 0 |
| Fixable HIGH | 27 | 0 |
| Fixes | | Next.js 16.1.6 → 16.4.6, npm removed from the runtime image |

## Zero-downtime deployment (Phase 5)

```
              ┌────────────────────────── zerodown-app (EC2) ──────────────────────────┐
 visitors ──▶ │ Nginx :80  ──▶ prod blue  :3001  ┐  only one colour is live; a deploy   │
              │            ╲─▶ prod green :3002  ┘  starts the other, checks it, then   │
 admin IPs ─▶ │ Nginx :8080 ─▶ staging blue/green :3011/:3012     reloads Nginx        │
              └─────────────────────────────▲───────────────────────────────────────────┘
                                            │ SSM Run Command (no SSH): "deploy <sha> to <env>"
 Jenkins: CI ─▶ staging ─▶ tests ─▶ [Approve] ─▶ production ─▶ Lambda live link (alias switch)
```

**How a release works** (`deploy/deploy.sh`):
1. Pull the image for the commit from ECR; build the env file from SSM Parameter Store.
2. Start it as the idle colour on a localhost-only port.
3. **Health gate:** `/api/health` must report the exact commit SHA within 90 s. Otherwise the new
   container is removed and users never notice (**automatic rollback**).
4. Point Nginx at the new colour and reload. Reloads are graceful, so no request is dropped. Then check
   through Nginx, and switch back if that fails.
5. Drain the old colour for 15 s, then stop it. `--rollback` redeploys the previous good image the
   same way.

**Verified on AWS (2026-12-01):**

| Test | Requests during the test | Failed | Outcome |
|---|---|---|---|
| Deploy `5790f22` → `163cac2` | 174 | **0** | 74 answered by the old version, then 100 by the new one; deploy took 31 s |
| Broken release (simulated) + rollback | 599 | **0** | Broken release refused after 90 s; rollback to `5790f22` with no errors |
| Full pipeline, `010ed97` | | | CI → staging → tests → approval → production → Lambda, all green in 3 min 38 s |

**Security choices:** no SSH port on the app server; Jenkins can only send the `zerodown-deploy`
command (checked parameters) to that one server; containers run with no Linux capabilities, memory and
process limits, and can't reach the server's AWS credentials; secrets live encrypted in SSM and never
pass through Jenkins.

**Always-on link:** the same image runs on AWS Lambda (Lambda Web Adapter) behind a public function
URL, so recruiters can open the app even while the EC2 servers are stopped, for about $0. A release
publishes a new Lambda version and moves the `live` alias to it (one atomic switch), and moves it back
if the health check fails. Cold start about 3 s, warm responses in milliseconds.

**Fixed names and HTTPS:** each server keeps its own `*.duckdns.org` name pointed at its current IP
and renews a Let's Encrypt certificate (DNS check, so no extra port is opened). Jenkins is only
reachable through HTTPS (`zerodown-ci.duckdns.org`), and a GitHub webhook starts builds within seconds
(with a daily scan as a backup).

**Pipeline (FinImperium `Jenkinsfile`):**

| Stage | Runs | What happens |
|---|---|---|
| CI: lint, build, Trivy scan, push | every branch / PR (push: `main` only) | as in Phase 4 |
| Deploy to staging | `main`, app server running | blue-green deploy on port 8080 |
| Staging tests | ″ | version check + key pages through Nginx |
| Approve production | ″ | a person clicks "Deploy to production" (60 min limit, no agent held) |
| Deploy to production | ″ | blue-green deploy on port 80, automatic rollback |
| Update live link | ″ | Lambda version + alias switch, switched back on failure |

## Operations: backups, monitoring, cost guard (Phase 6)

```
 EventBridge Scheduler (India time)          CloudWatch alarms ──▶ SNS "zerodown-alerts" ──▶ email
   02:00  ─▶ Lambda db-backup  ─▶ S3 db-backups/<date>/  (30 days)        ▲
   */15m  ─▶ Lambda uptime     ─▶ always-on link + app server health      │ errors, missed runs
   01:00  ─▶ Lambda autostop   ─▶ stops any ZeroDown server left running ─┘
 On each server (systemd timers): disk alert at 80 %, daily Docker cleanup,
   Jenkins home ─▶ S3 jenkins-backups/ every 6 h and at every shutdown
```

| Piece | What it does | Cost |
|---|---|---|
| `ops/db-backup.mjs` | Exports every collection as gzipped Extended JSON + a manifest (counts, indexes) | free tier |
| `ops/db-restore.mjs` | Restores a day into a scratch database, checks counts, can drop it again | — |
| `ops/uptime.mjs` | `/api/health` must say `ok`; skips the EC2 check while the server is stopped on purpose | free tier |
| `ops/autostop.mjs` | Caps a forgotten server at one evening, emails what it stopped | free tier |
| `deploy/ops-setup.sh` | Disk alert, journald cap, Docker/build-cache cleanup, Jenkins backups | — |
| 6 alarms + SNS email | failed backup, no successful backup in 24 h, site down twice in a row, uptime not running, live-link errors, auto-stop failed | free (≤ 10 alarms) |

Set up with `ALERT_EMAIL=you@example.com bash infra/11-ops.sh` (safe to re-run). Every function has its
own IAM role: the backup can read one parameter and write one S3 prefix; the auto-stop can stop only
instances tagged `Project=zerodown`.

**Verified on AWS (2026-12-01):** uptime check healthy on both URLs; auto-stop stopped all three
servers and Jenkins backed itself up on the way down; the newest Jenkins backup (72 MB) passed
`infra/jenkins-backup-check.sh`. The database backup is waiting on a valid database connection string
(the configured Atlas host no longer resolves), and its failure alarm fired as intended.
