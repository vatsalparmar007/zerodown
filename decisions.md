# Decisions

Every design decision in ZeroDown, with the reason and what it costs. New decisions are
added at the bottom; changed decisions are marked **Superseded by #N** rather than deleted.

---

## 1. Run infrastructure scripts in AWS CloudShell — **Superseded by #17**
- **Date:** 2026-10-28 · **Phase:** 1
- **Context:** The laptop (Windows 11) has no WSL, Docker or AWS CLI, and the goal is to use
  AWS resources rather than the laptop.
- **Decision:** All `infra/` scripts are run from AWS CloudShell.
- **Why:** CloudShell already has Bash, git and the AWS CLI, is free, and uses the console
  login's temporary credentials, so no long-lived access keys ever exist.
- **Trade-off:** Needs a browser and an AWS console session. CloudShell's public IP isn't the
  laptop's, so `MY_IP` has to be passed in by hand.

## 2. Jenkins controller and agent on EC2
- **Date:** 2026-10-28 · **Phase:** 1 (used in Phase 3)
- **Context:** The options were Jenkins in Docker on the laptop (free) or on EC2 (small cost).
- **Decision:** EC2 for both the controller and the SSH build agent.
- **Why:** Doesn't depend on the laptop, is closer to a real company setup, and lets the
  agent use an IAM role to push to ECR.
- **Trade-off:** Costs money while running. Stop the instances when not in use.

## 3. Email alerts and a DuckDNS domain
- **Date:** 2026-10-28 · **Phase:** 1 (used in Phases 5–6)
- **Decision:** Billing and monitoring alerts go by email. The public domain is a free DuckDNS
  subdomain with a Let's Encrypt certificate.
- **Why:** Free, and needs no Slack workspace or purchased domain.
- **Trade-off:** Email is slower to notice than Slack. A DuckDNS name looks less polished than
  an owned domain.

## 4. Commits use one personal git identity
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** All commits are made with Vatsal's own git name and his verified GitHub email.
- **Why:** Every commit links to the GitHub profile, so the history shows who did the work.

## 5. No NAT gateway
- **Date:** 2026-10-28 · **Phase:** 1
- **Context:** Instances in a private subnet need a NAT gateway to reach the internet (to pull
  images, packages, etc.).
- **Decision:** No NAT gateway. Jenkins, agent and app instances go in the public subnet,
  protected by tight security groups. The private subnet has only the local route and is
  reserved for a future managed database.
- **Why:** A NAT gateway costs about $35/month even when idle, which goes against the
  near-zero cost goal.
- **Trade-off:** The instances have public IPs, so security depends on the security groups.
  In production, the app and agent would sit in private subnets behind a NAT gateway or
  VPC endpoints, with a load balancer in front.

## 6. Single availability zone
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** One public subnet (`10.0.1.0/24`) and one private subnet (`10.0.2.0/24`), both in
  `ap-south-1a`, inside VPC `10.0.0.0/16`.
- **Why:** There's one app server, so a second AZ would add complexity without adding
  availability.
- **Trade-off:** If that AZ goes down, so does everything. The zero-downtime goal covers
  deployments, not AZ failure. RDS or a load balancer would need subnets in a second AZ later.

## 7. Find resources by Name tag (no state file)
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** Each script looks a resource up by its `Name` tag (e.g. `zerodown-vpc`) and only
  creates it if it's missing. Every resource is also tagged `Project=zerodown`.
- **Why:** Makes scripts idempotent (safe to re-run) and lets teardown find everything without
  saving IDs to a file that could be lost or go stale.
- **Trade-off:** If someone creates a resource with the same Name tag by hand, the scripts
  will adopt it. Terraform solves this with a state file, but it's out of scope for v1.

## 8. Admin access limited to one IP
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** SSH (22) and the Jenkins UI (8080) are open only to `MY_IP/32`. Those rules are
  marked `admin-ip`, and re-running `02-security-groups.sh` with a new IP removes the old ones.
  The agent accepts SSH only from the Jenkins security group, and the app server accepts SSH
  from the agent's security group for deployments.
- **Why:** Least exposure. Referencing security groups instead of IPs keeps working when
  instance IPs change.
- **Trade-off:** A home IP that changes means re-running the script (shortcut:
  `infra/update-my-ip.sh`). GitHub webhooks can't reach Jenkins yet, so either poll or open
  8080 to GitHub's IP ranges (decide in Phase 3).
- **Update:** The webhook question is decided in #14.

## 9. Two least-privilege IAM roles
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** `zerodown-ci-role` (Jenkins machines) can push to the `finimperium` ECR repo and
  read/write `jenkins-backups/`. `zerodown-app-role` (app server) can pull from that repo and
  read/write `db-backups/`. Neither can delete objects, because lifecycle rules handle cleanup.
- **Why:** No access keys on servers, and a compromised machine can only touch what its job needs.
- **Trade-off:** The controller and agent share one role. Splitting them would be tighter but
  adds another role to manage.

## 10. Immutable ECR tags, tagged by git SHA
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** The ECR repo uses `IMMUTABLE` tags, and images are tagged with the git commit
  SHA (no `latest`). Lifecycle policy: untagged images expire after 1 day, and only the 10
  newest images are kept.
- **Why:** A tag always means exactly one build, so staging and prod run the identical image
  and rollbacks are exact. The lifecycle policy keeps storage near free.
- **Trade-off:** Only the last 10 builds can be rolled back to from ECR.

## 11. One private, encrypted backup bucket with expiry
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** One bucket, `zerodown-backups-<account>-<region>`, with all public access
  blocked, SSE-S3 encryption, `db-backups/` expiring after 7 days, `jenkins-backups/` after 14
  days, and incomplete uploads aborted after 1 day. Versioning is off.
- **Why:** Backups hold user data. Automatic expiry keeps cost flat. The account ID in the
  name makes it globally unique.
- **Trade-off:** No versioning means a deleted or overwritten backup can't be recovered. That's
  acceptable because each backup is a new, date-stamped object.

## 12. $5/month budget, credits excluded, kept on teardown
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** An AWS Budget emails at 50% and 100% of actual spend and at 100% of forecast.
  `IncludeCredit=false`. `teardown.sh` keeps the budget unless run with `--all`.
- **Why:** Excluding credits means alerts reflect real usage even while free-tier credits are
  paying for it. Budgets are free, so keeping one after teardown is a safety net.
- **Trade-off:** You may get alerts while credits still cover the bill.

## 13. Run scripts with `bash`, force LF line endings
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** Scripts are run as `bash infra/x.sh`, and `.gitattributes` forces `*.sh` to LF.
- **Why:** Git on Windows doesn't keep the executable bit, and CRLF line endings break Bash on
  Linux.

## 14. GitHub webhooks reach Jenkins through GitHub's published IP ranges
- **Date:** 2026-10-28 · **Phase:** 1 (used in Phase 3)
- **Context:** Jenkins port 8080 was open only to `MY_IP`, so GitHub couldn't deliver push
  webhooks and builds could only be started by polling.
- **Decision:** `02-security-groups.sh` downloads GitHub's webhook IP ranges from
  `api.github.com/meta` and opens 8080 to those IPv4 ranges only (rules marked `github-hooks`).
  Ranges GitHub no longer lists are removed on each run. `GITHUB_HOOKS=0` skips this.
- **Why:** Builds start seconds after a push instead of waiting for a poll, and the port is
  still closed to the rest of the internet.
- **Trade-off:** Webhooks travel over plain HTTP on 8080. Phase 3 should set a webhook secret
  so Jenkins can verify each request really came from GitHub; HTTPS via Nginx in front of
  Jenkins would be the next step. GitHub's ranges can change, so re-run the script now and then.

## 15. Free S3 gateway endpoint
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** `01-network.sh` adds an S3 gateway VPC endpoint (`zerodown-s3-endpoint`) to both
  the public and private route tables. `teardown.sh` removes it before the route tables.
- **Why:** Gateway endpoints are free. Backup uploads to S3 stay on the AWS network instead of
  going out through the internet gateway, and anything placed in the private subnet later can
  still reach S3 without a NAT gateway (see #5).
- **Trade-off:** Covers S3 only. Pulling from ECR in a private subnet would still need ECR
  interface endpoints (paid) or a NAT, which is why instances stay in the public subnet for now.

## 16. Stop instances when not working
- **Date:** 2026-10-28 · **Phase:** 1
- **Decision:** `infra/stop-all.sh` and `infra/start-all.sh` stop and start every EC2 instance
  tagged `Project=zerodown`. Every instance created in later phases must carry that tag.
- **Why:** Three instances (Jenkins needs at least 2 GB of RAM) plus a public IPv4 address per
  instance would go past the $5 budget if left running all month. Compute and auto-assigned
  public IPs are not charged while an instance is stopped.
- **Trade-off:** Disks (EBS) are still charged while stopped. Without Elastic IPs, each start
  gives new public IPs, so DuckDNS and the Jenkins URL must be updated; Elastic IPs would fix
  that but cost money while their instance is stopped.

## 17. Run infrastructure scripts from the laptop (supersedes #1) — **Superseded by #18**
- **Date:** 2026-11-03 · **Phase:** 1
- **Context:** #1 ran everything in AWS CloudShell so no access keys existed. The plan changed
  to running the scripts from the laptop instead.
- **Decision:** The scripts run in Git Bash on Windows using the AWS CLI, with an access key for
  the IAM admin user (never root) set up by Vatsal himself with `aws configure`. The key is
  stored only on the laptop and is deactivated when the project is not being worked on.
  `config.sh` strips Windows `\r` line endings from `aws` output and sets `MSYS_NO_PATHCONV=1`.
- **Why:** Lets the infrastructure steps be run, checked and fixed directly from the laptop.
- **Trade-off:** A long-lived access key now exists on the laptop, which #1 avoided. Mitigated by
  MFA on the IAM user, never sharing or committing the key, and deactivating it between work
  sessions. CloudShell still works with no changes.

## 18. Back to CloudShell, no access keys (supersedes #17)
- **Date:** 2026-11-21 · **Phase:** 1
- **Context:** #17 planned an access key on the laptop. In practice Phase 1 was run from AWS
  CloudShell as `vatsal-admin` (MFA on), so the key was never created.
- **Decision:** Infrastructure scripts run in CloudShell, as in #1. No IAM access keys exist for
  `vatsal-admin`. The Windows fixes in `config.sh` from #17 stay, since they are harmless on Linux.
- **Why:** Same result with no long-lived credentials anywhere.
- **Result:** `up.sh` ran successfully on 2026-11-21 in `ap-south-1` (exit code 0).

## 19. Keep MongoDB Atlas as the database
- **Date:** 2026-11-21 · **Phase:** 2
- **Context:** The plan assumed PostgreSQL, but FinImperium uses Prisma with **MongoDB Atlas**.
- **Decision:** The app connects to Atlas through `DATABASE_URL`. No database container runs on
  the app server.
- **Why:** Atlas is already set up and free (M0). Prisma on MongoDB needs a replica set, which is
  awkward to self-host on one small EC2 instance, and the app server only has about 1 GB of RAM.
- **Trade-off:** The database is outside AWS and outside the VPC. Phase 6 backups use `mongodump`
  from Atlas to the S3 bucket instead of `pg_dump`.

## 20. Docker image: multi-stage, standalone output, non-root, secrets at runtime only
- **Date:** 2026-11-21 · **Phase:** 2
- **Decision:** The FinImperium `Dockerfile` has three stages (deps → builder → runner) on
  `node:22-alpine`, uses Next.js `output: "standalone"`, runs as user `nextjs` (uid 1001), and has
  a Docker `HEALTHCHECK` on `/api/health`. Only the Clerk *publishable* key is a build argument,
  because Next.js bakes `NEXT_PUBLIC_*` values into the bundle; every secret is passed when the
  container starts. The git SHA is baked in as `APP_VERSION` and shown by `/api/health`.
- **Why:** Small image, no secrets inside image layers, no root in the container, and the running
  version can be checked from outside.
- **Result:** Built and tested in CloudShell on 2026-11-21: image 325 MB, Next.js build 106 s,
  `/api/health` HTTP 200 directly and through Nginx, container reported `healthy`, runs as uid 1001.
- **Trade-off:** One image per Clerk instance, since the publishable key is inside the bundle.
