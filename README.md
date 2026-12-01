# ZeroDown

Zero-downtime CI/CD pipeline on AWS for [FinImperium](https://github.com/vatsalparmar007):
Jenkins, Docker, AWS (VPC, EC2, IAM, ECR, S3), Nginx and Bash.

> Work in progress. Full architecture, screenshots and runbook come in a later phase.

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

Delete everything: `bash infra/teardown.sh` (add `--all` to also remove the budget).

Day-to-day helpers:

| Script | Use it when |
|---|---|
| `infra/stop-all.sh` | You finish working: stops every ZeroDown instance so it stops costing money |
| `infra/start-all.sh` | You start working: starts them and prints the new public IPs |
| `infra/update-my-ip.sh` | Your IP changed: `MY_IP=<new IP> bash infra/update-my-ip.sh --add` |
| `infra/jenkins-down.sh` | Permanently delete the Jenkins instances |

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
