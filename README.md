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
| `infra/06-billing-alert.sh` | $5/month AWS Budget with email alerts |

Delete everything: `bash infra/teardown.sh` (add `--all` to also remove the budget).

Day-to-day helpers:

| Script | Use it when |
|---|---|
| `infra/stop-all.sh` | You finish working: stops every ZeroDown instance so it stops costing money |
| `infra/start-all.sh` | You start working: starts them and prints the new public IPs |
| `infra/update-my-ip.sh` | Your home IP changed: `MY_IP=<new IP> bash infra/update-my-ip.sh` |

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
