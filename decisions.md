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

## 21. Session Manager instead of SSH keys for admin access
- **Date:** 2026-11-28 · **Phase:** 3
- **Decision:** Both instance roles have the AWS managed policy `AmazonSSMManagedInstanceCore`, and no
  EC2 key pair is used. Admin shells are opened from the AWS console with Session Manager.
- **Why:** No private key files to lose or leak, no need to reach port 22 from home, and every session
  is tied to an IAM user with MFA.
- **Trade-off:** Port 22 is still open to the admin IPs (harmless, but unused); it can be closed later.

## 22. Jenkins controller + SSH build agent, controller runs no builds
- **Date:** 2026-11-28 · **Phase:** 3
- **Decision:** `infra/07-jenkins.sh` launches `zerodown-jenkins` (t3a.small, 15 GB) and
  `zerodown-agent` (t3a.medium, 20 GB) on Amazon Linux 2023 with encrypted gp3 disks, IMDSv2 required
  and `zerodown-ci-role`. Jenkins LTS (2.580.3) comes from the official `rpm-stable` repository on
  Java 21 (Corretto). The controller has 0 executors; builds run on the agent (label `docker linux`).
- **Key flow:** the controller creates an ed25519 key pair at boot and uploads only the public key to
  `s3://<bucket>/jenkins-backups/`; the agent installs it as `authorized_keys`. The Jenkins credential
  `agent-ssh-key` is created from the key file on the controller through the Script Console, so the
  private key is never printed, copied or pasted. The agent's host key is trusted on first connect and
  then pinned.
- **Why:** Matches how teams run Jenkins: a small, stable controller and disposable build machines
  that hold the Docker daemon and AWS permissions.
- **Trade-off:** Two instances cost more than one. Both use on-demand pricing (Spot was considered and
  rejected for simplicity and reliability while learning).
- **Result:** Agent connected over SSH and the `agent-smoke-test` job passed on it: Java 21, git, Docker
  25 and the `zerodown-ci-role` identity. `ecr:DescribeRepositories` was denied, as intended by least
  privilege.

## 23. Several admin IPs
- **Date:** 2026-11-28 · **Phase:** 3
- **Decision:** `MY_IP` accepts up to 5 comma-separated addresses. `update-my-ip.sh --add` adds the
  current IP and keeps the others.
- **Why:** Home, office and mobile connections have different, changing public IPs.
- **Trade-off:** More allowed addresses means a slightly larger attack surface; Jenkins still needs a login.

## 24. Daily "left running" budget alert
- **Date:** 2026-11-28 · **Phase:** 3
- **Decision:** Besides the $5/month budget, `zerodown-daily` emails when one day's cost goes over $0.60.
- **Why:** A normal 2-hour work day costs about $0.20; Jenkins left running all day costs about $1.25,
  so the alert catches forgotten instances without firing on normal use.
- **Trade-off:** AWS updates cost data a few times a day, so the email can arrive hours later.

## 25. Lint with ESLint directly (Next.js 16 removed `next lint`)
- **Date:** 2026-11-28 · **Phase:** 4
- **Decision:** FinImperium's `lint` script is `eslint . --ext .js,.jsx` (ESLint 8 with
  `next/core-web-vitals`). Errors fail the pipeline; warnings are reported but allowed.
- **Why:** `next lint` was removed in Next.js 16 and now fails. The current code has 0 errors and 8
  warnings (unused imports, React hook dependencies), which can be cleaned up later.

## 26. Pipeline: lint in a container, build, push only from main
- **Date:** 2026-11-28 · **Phase:** 4
- **Decision:** FinImperium's `Jenkinsfile` runs on the agent (label `docker`): Prepare (short SHA) →
  Lint (in a throwaway `node:22-alpine` container, files owned by the jenkins user) → Build image
  (tagged `<ECR>/finimperium:<sha>`) → Push to ECR (main only; skipped if that tag already exists) →
  cleanup (ECR logout, remove image, prune, clean workspace). It is a multibranch job: every branch and
  same-repo pull request gets lint and build checks; fork PRs are not built.
- **Why:** The agent stays free of Node.js versions; CI uses the same Node as the Dockerfile. Only main
  produces deployable images, so ECR keeps a clean history of releases.
- **Result:** Build #1 of `main` passed in about 4.5 minutes; `finimperium:5790f22` (121 MB compressed)
  is in ECR, and GitHub shows `continuous-integration/jenkins/branch: This commit looks good`.

## 27. Clerk keys: publishable key as a build argument, secret key only at runtime
- **Date:** 2026-11-28 · **Phase:** 4
- **Decision:** Jenkins holds `clerk-publishable-key` (build argument, public by design) and
  `clerk-secret-key` (only for running containers, Phase 5). The publishable key was derived on the
  Jenkins server from the Clerk API (`/v1/domains` frontend API host) after the secret key was entered
  by mistake in its place.
- **Why:** Anything passed as a `NEXT_PUBLIC_*` build argument ends up in the browser bundle, so a
  secret must never be used there.

## 28. Poll GitHub every 2 minutes for now instead of webhooks — **Superseded by #74**
- **Date:** 2026-11-28 · **Phase:** 4
- **Decision:** The multibranch job scans GitHub every 2 minutes with the `github-token` credential
  (fine-grained: FinImperium only; contents read, commit statuses read/write, pull requests read).
- **Why:** The controller's public IP changes on every start, so a webhook URL would break. A stable
  DuckDNS name (Phase 5) will allow switching to webhooks.
- **Trade-off:** A build starts up to 2 minutes after a push instead of seconds; a few hundred API
  calls per hour, far under the 5,000/hour limit.

## 29. Trivy for image scanning (not Docker Scout)
- **Date:** 2026-12-01 · **Phase:** 4b
- **Decision:** A `Security scan` stage runs Trivy on every build, before anything is pushed. The build
  fails on any CRITICAL vulnerability that has a fix; HIGH findings are listed in a report archived with
  the build (`reports/trivy-report.txt`).
- **Why:** Trivy is free, open source, needs no account or login, and is widely used in CI. Docker Scout
  would need a Docker Hub account and credential in Jenkins, and its free tier is limited.
- **Trade-off:** Trivy downloads its vulnerability database (about 80 MB) on the first run; it is cached
  on the agent, so later runs only fetch updates.

## 30. Pin the Trivy image by digest and scan without the Docker socket
- **Date:** 2026-12-01 · **Phase:** 4b
- **Decision:** The pipeline runs `aquasec/trivy:0.76.2@sha256:8f6bb947…` as the jenkins user, with all
  Linux capabilities dropped and `no-new-privileges`. The built image is exported with `docker save` and
  scanned as a file, so the scanner container never gets `/var/run/docker.sock`.
- **Why:** In March 2026 the Trivy project itself was compromised (CVE-2026-33634): versions 0.69.4 to
  0.69.6 and the `latest` tag shipped malicious code. A tag can be moved; a digest cannot. A scanner with
  the Docker socket would effectively have root on the build agent.
- **Trade-off:** Upgrading Trivy is a deliberate change (new version and digest), not automatic.

## 31. Fix the findings: upgrade Next.js and remove npm from the runtime image
- **Date:** 2026-12-01 · **Phase:** 4b
- **Decision:** `next` 16.1.6 → 16.4.6 (exact version) and the runtime stage deletes npm, npx and
  corepack, because the container starts with `node server.js` and never needs them.
- **Why:** The first scan of `finimperium:5790f22` found 31 fixable issues (4 CRITICAL, 27 HIGH): Next.js
  had all 4 critical ones and about 14 high, sharp 3, and npm's own bundled dependencies 10. Alpine
  packages had none.
- **Result:** After the fix, all 29 scanned targets show 0 fixable HIGH or CRITICAL issues, the gate
  passes, and the container answers `/api/health` and `/` with HTTP 200 (image 335 MB).

## 32. Phase 5 plan: blue-green on EC2 first, an always-on Lambda link last
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Build the original Phase 5 plan (blue-green deploys behind Nginx on an EC2 app server,
  health-check-based automatic rollback, staging → manual approval → production) in this order:
  (1) app server + deploy script, (2) Jenkins stages for staging, approval and production,
  (3) DuckDNS name, HTTPS and GitHub webhooks, (4) the same image on AWS Lambda as a public link.
- **Why:** Blue-green on EC2 shows the deployment mechanics in a form that can be explained line by
  line. An EC2 server left on all month costs more than the $5 budget, so it runs only while working or
  demoing, and Lambda gives recruiters a link that works at any time for about $0.
- **Alternatives:** Plain `docker compose up` (seconds of downtime on every deploy); two servers
  behind an Application Load Balancer (real high availability, but the load balancer alone is about
  $16/month); canary releases (need real traffic to mean anything); ECS/Fargate or App Runner (AWS does
  the switching, which hides the mechanics, and costs more); Kubernetes (not learned yet, too big).

## 33. Real monthly cost: disks are charged while stopped; credits cover it for now
- **Date:** 2026-12-01 · **Phase:** 5
- **Finding:** gp3 storage in ap-south-1 is $0.0912 per GB-month (AWS Price List API) and is charged
  even while an instance is stopped. Jenkins (15 GB) + agent (20 GB) + app server (8 GB) = 43 GB ≈ $3.92
  per month before anything runs. About 30 working hours a month adds about $1.90 (instance hours plus
  $0.005/hour per public IPv4 address), so the gross total is about $5.80, slightly over the $5 target.
  November's gross usage was $0.32 (the instances started on Nov 28).
- **Context:** The account has $98.39 of AWS credits left, which cover these charges, so the
  out-of-pocket cost is currently $0. The `zerodown-monthly` and `zerodown-daily` budgets have
  "include credits" switched off, so they alert on the real (gross) cost, not on the credited $0.
- **Decision:** Keep going and keep the app server disk at the minimum (8 GB). Options to get back
  under $5 gross, to be chosen by Vatsal: make the build agent disposable (terminate it after each
  session and recreate it at start, saving its 20 GB ≈ $1.82/month), or accept about $5.80 while
  credits last.

## 34. One app server for both staging and production, t3a.small
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `zerodown-app` (t3a.small: 2 vCPU, 2 GB RAM, $0.0123/hour) runs production on port
  80 and staging on port 8080, each with its own containers, secrets and Nginx upstream.
- **Why:** A second server would double the disk and hourly cost for no new skill. 2 GB instead of a
  t3a.micro's 1 GB because up to three app containers run at once (staging + production old + new)
  during a deploy; memory pressure would slow health checks and cause false rollbacks. The difference is
  about $0.18 for 30 hours a month.
- **Trade-off:** Staging and production share a machine, so a runaway staging container could affect
  production. Each container has a memory limit (#51) to contain that.

## 35. App server disk: 8 GB encrypted gp3
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** 8 GB root volume, encrypted, deleted with the instance.
- **Why:** The OS needs about 2 GB and each image about 335 MB; only images in use are kept (#52).
  Every GB costs $0.0912/month even while stopped (#33).

## 36. CPU credits in "standard" mode
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The app server is launched with `CpuCredits=standard`.
- **Why:** T3a instances default to "unlimited", which bills extra if the CPU stays above the
  baseline. In standard mode the instance slows down instead of charging, so a stuck process can never
  create a surprise bill.

## 37. Containers cannot reach the server's AWS credentials (IMDS hop limit 1)
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** IMDSv2 is required and the metadata response hop limit is 1.
- **Why:** Amazon Linux 2023 images default to a hop limit of 2, which lets Docker containers reach
  the instance metadata service and take the server's role credentials (ECR pull, secrets read). With 1,
  only processes on the host itself (the deploy script) get them; a compromised app container does not.

## 38. Public subnet, no load balancer, NAT gateway or Elastic IP
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The app server sits in the public subnet with an automatic public IP; only ports 80,
  443 and (restricted) 8080 are open.
- **Why:** A load balancer (~$16/month), NAT gateway (~$32/month) or Elastic IP ($3.65/month, charged
  even while the server is stopped) would each break the budget. The public IP changes on every start;
  step 3 adds a DuckDNS name that the server updates itself.

## 39. No SSH on the app server
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The app security group has no port 22 rule (the old admin and agent SSH rules were
  removed) and the server has no key pair. Admin shells use Session Manager; deploys use SSM Run
  Command (#40).
- **Why:** No open SSH port means nothing to brute-force and no private key to leak or rotate.
  Every Session Manager session and Run Command is logged by AWS. (Extends #21.)

## 40. Deploys run through a custom SSM document, not SSH or a generic shell command
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The `zerodown-deploy` SSM document is the only command the CI role may send, and only
  to the instance tagged `Name=zerodown-app`. It takes three checked parameters (environment
  `prod|staging`, an image tag that must look like a commit SHA or `--rollback`/`--status`, and an
  option from a fixed list), downloads `deploy.sh` from S3 and runs it.
- **Why:** With the generic `AWS-RunShellScript`, anyone who controlled a Jenkins build could run any
  command as root on the server. With this document, Jenkins can only ask for "deploy tag X to staging".
  Only admins (CloudShell) can write `s3://…/deploy/`, so Jenkins cannot change what the script does.
- **Trade-off:** Changing the deploy script means re-running `infra/08-app.sh` to upload it.

## 41. Nginx runs on the host, with its own main config
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Nginx is installed from Amazon Linux packages and managed by systemd. ZeroDown ships
  `nginx.conf` (replacing the default, whose built-in port-80 site would clash) and `zerodown.conf`.
  The access log records `upstream=` (which colour served each request); `server_tokens off`;
  `X-Content-Type-Options` and `Referrer-Policy` headers on every response.
- **Why:** On the host, Nginx survives any container change, reloads with one command and is easy to
  give a certificate in step 3. The upstream log field is the evidence in the zero-downtime test.
- **Later:** HSTS once HTTPS exists (step 3). Rate limiting stays in the app (Arcjet).

## 42. Blue-green layout on one server
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Each environment has two container slots: production blue on 127.0.0.1:3001 and
  green on :3002; staging blue :3011 and green :3012. Nginx reads the live port from
  `/etc/nginx/zerodown/<env>.upstream`. A deploy starts the idle colour, checks it, rewrites that one
  line and runs `systemctl reload nginx`.
- **Why:** A reload is graceful: Nginx starts new workers with the new upstream while old workers
  finish the requests they already have, so no request is dropped. Binding app ports to 127.0.0.1 means
  only Nginx can reach the containers.
- **Result (2026-12-01):** While `5790f22` was replaced by `163cac2`, a client sent a request every
  0.2 seconds from outside AWS: 174 requests, **0 failed**; 74 were answered by the old version, then 100
  by the new one. The new container was healthy 2 seconds after start; the whole deploy took 31 seconds.

## 43. Plain `docker run` on the server; Compose stays for local development
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `deploy.sh` starts containers with `docker run`; `docker-compose.yml` in FinImperium
  stays the way to run the app on a laptop.
- **Why:** Blue-green needs two copies of the same service with different names and ports, switched
  one at a time. That is clearer as a few explicit commands than as two Compose projects.

## 44. Health gate: the new container must report the expected version
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** After starting the new colour, `deploy.sh` polls `http://127.0.0.1:<port>/api/health`
  every 2 seconds for up to 90 seconds, and passes only if the JSON `version` equals the image tag (the
  commit SHA baked in at build time). If it never passes, or the container exits, the new container is
  removed and the deploy fails. Live traffic was never moved, so users see nothing.
- **Why:** Checking the version, not just "HTTP 200", proves the right build is running. Polling the
  endpoint directly is faster than waiting for Docker's own HEALTHCHECK interval (15 s).
- **Limit:** `/api/health` does not touch the database on purpose (it must stay fast), so a wrong
  database URL is not caught here. A smoke test in step 2 will cover pages that use the database.

## 45. Check through Nginx after the switch, and switch back if it fails
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** After the reload, `deploy.sh` checks `/api/health` through Nginx's own port for up to
  10 seconds. If Nginx is not serving the new version, the upstream is pointed back to the old colour,
  Nginx reloads again and the new container is removed.
- **Why:** It catches mistakes between Nginx and the container (wrong port, bad config) that the
  direct health check cannot see.

## 46. Drain 15 seconds, then stop the old colour (stop, not remove)
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** After a successful switch, wait 15 seconds, then `docker stop -t 30` the old
  container. It stays on disk, stopped, until the next deploy reuses that colour.
- **Why:** The pause lets requests that started before the switch finish. `-t 30` gives Node.js 30
  seconds to shut down cleanly after SIGTERM. Keeping the stopped container keeps its logs readable for
  debugging.

## 47. Rollback = redeploy the previous good image through the same checks
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `deploy.sh <env> --rollback` reads `/opt/zerodown/<env>/history` and deploys the
  last good tag before the current one, using exactly the same steps (pull, health gate, switch, verify).
- **Why:** One code path to trust. A rollback is just a deploy of a known-good image, so it is
  zero-downtime too and cannot skip the health check.
- **Note:** Running `--rollback` twice toggles between the last two good versions.

## 48. One deploy per environment at a time
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `deploy.sh` takes a lock (`flock`) on `/opt/zerodown/<env>/.lock`; a second deploy
  of the same environment fails immediately. Jenkins also uses `disableConcurrentBuilds()`.
- **Why:** Two deploys racing would both pick the same idle colour and fight over the Nginx upstream.

## 49. Runtime secrets in SSM Parameter Store, typed in by Vatsal
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Secrets live as encrypted SecureString parameters `/zerodown/<env>/<NAME>` (standard
  tier, AWS-managed key: free). Vatsal enters them with `infra/secrets.sh <env>` in CloudShell, which
  reads each value at a hidden prompt and hands it to the AWS CLI through a private temporary file
  (mode 600, deleted right away), so it is not echoed, not in shell history and not on a command line
  where other processes could see it. At each deploy `deploy.sh` writes them to a root-only env file
  (mode 600) for `docker run --env-file`. A deploy fails if `DATABASE_URL` or `CLERK_SECRET_KEY` is
  missing, unless `--allow-missing-secrets` is passed for a smoke test.
- **Why:** Secrets stay out of the image, the repository and Jenkins; access is controlled by IAM
  (only the app role can read them) and every read is logged in CloudTrail.
- **Trade-off:** The values are visible to root on the server (env file, `docker inspect`). That is
  accepted: root on the server can read the app's memory anyway.

## 50. Staging: own database, restricted port, same Clerk test instance
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Staging is served on port 8080, which the security group opens only to admin IPs and
  the build agent (for automated tests). It sends `X-Robots-Tag: noindex`. Its `DATABASE_URL` should
  use a separate database name on the same Atlas cluster (for example `finimperium-staging`). It uses the
  same Clerk test instance as production.
- **Why:** Staging should behave like production but must never change real data, and it should not
  be public or show up in search results. A second Clerk instance would add setup for no benefit while
  production is also on a test instance.

## 51. Container hardening on the server
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Every app container runs with `--cap-drop ALL`, `--security-opt no-new-privileges`,
  `--memory 512m`, `--pids-limit 256`, log rotation (10 MB × 3) and ports bound to 127.0.0.1, on top of
  the image's non-root user (#20).
- **Why:** If the app were compromised, the container has no Linux capabilities, cannot gain
  privileges, cannot fork-bomb or eat all memory, and is not reachable except through Nginx.
- **Later:** A read-only root filesystem needs testing with Next.js's cache folder first.

## 52. Keep only images in use on the server
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** After each deploy, `docker image prune -af` removes every image no container uses.
- **Why:** The 8 GB disk stays small. A rollback pulls its image from ECR again, which takes seconds
  inside the same region. ECR keeps the 10 most recent images (#10), so a rollback can go back
  up to 10 builds.

## 53. A "simulate failure" switch for demonstrating the safety net
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `--simulate-failure` starts the new container with `sleep` instead of the app, so the
  health gate fails on purpose.
- **Why:** Automatic rollback is the most important promise of the project, so it must be easy to
  show in a demo and to re-test after every change to the script. The option is on a fixed list in the
  SSM document and does nothing to the live version.
- **Result (2026-12-01):** A simulated broken release was refused after the 90-second health window
  and production kept serving `163cac2`; then `--rollback` switched production back to `5790f22`.
  599 requests during both, **0 failed**.

## 54. 1 GB swap on the app server
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** A 1 GB swap file is created at first boot.
- **Why:** A safety margin for the moments when two versions of the app run side by side, so the
  kernel slows down instead of killing a container.

## 55. Everything comes back after a stop/start
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Live containers use `--restart unless-stopped`, Nginx and Docker are enabled in
  systemd, and the live colour, history and upstream files are kept on disk.
- **Why:** The server is stopped whenever work ends (#33). After a start, the last good version is
  serving again without a new deploy; the old, stopped colour stays stopped.

## 56. Deploy files belong to the ZeroDown repo and are delivered through S3
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `deploy/deploy.sh`, the Nginx configs and the SSM document live in the ZeroDown
  (infrastructure) repo. `infra/08-app.sh` uploads them to `s3://…/deploy/`; the server downloads
  `deploy.sh` at every deploy and the Nginx configs are synced by `deploy.sh` itself.
- **Why:** The app repo describes how to build the app; the infrastructure repo describes how to run
  it. Fetching at deploy time means the server always runs the reviewed version, without rebuilding it.

## 57. The health check skips the login middleware
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** FinImperium's Clerk middleware no longer runs for `/api/health` (it is excluded from the
  middleware matcher).
- **Why:** Found by the first deploy test: without a Clerk secret key the middleware threw an error on
  every request, so `/api/health` answered 500 and the health gate (correctly) refused the release. A
  health check must say "this container can serve requests"; if it depended on Clerk, a Clerk outage
  would block every deploy and roll back healthy releases.

## 58. Smoke tests without real secrets use an obviously fake Clerk key
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** With `--allow-missing-secrets` (or `--simulate-failure`), `deploy.sh` adds
  `CLERK_SECRET_KEY=sk_test_smoke_test_placeholder_not_a_real_key` if the real one is missing. Jenkins
  has a `SMOKE_TEST_WITHOUT_SECRETS` parameter (default off) that passes this option.
- **Why:** It lets the whole pipeline be tested before Vatsal has entered the real secrets. Sign-in
  cannot work with the fake key, and the name says so; normal deploys still refuse to run without the
  real secrets (#49).

## 59. Pipeline layout: CI on the agent, approval without an agent
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The Jenkinsfile has no global agent. A `CI` stage group (Prepare, Lint, Build, Security
  scan, Push) runs on the agent with a 30-minute limit and cleans up after itself. Then, on `main` only:
  Find app server → Deploy to staging → Staging tests → Approve production → Deploy to production →
  Update live link. The approval stage has no agent and waits up to 60 minutes for user `admin`; the
  whole run is limited to 90 minutes.
- **Why:** With a global agent, a release waiting for approval would hold the only build executor and
  block every other build. Only a named user can approve, and an unanswered approval simply ends the run
  with staging updated and production unchanged.
- **Result (2026-12-01):** Run #3 of `010ed97` stopped at the staging deploy because staging's
  secrets were not entered yet (the check in #49 worked). Run #4, after the secrets were entered, passed
  every stage in 3 min 38 s: staging deploy and tests, approval, production blue-green switch (new
  version healthy in 5 s) and the Lambda alias switch to version 3.

## 60. Deploy only when the app server is running
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** "Find app server" looks for a running `zerodown-app`. If it is stopped, the deploy
  stages are skipped and the build stays green; the image is in ECR and can be released later with
  "Build Now" on the `main` branch.
- **Why:** The server is stopped most of the time to save money (#33). Failing every build while it is
  off would make the pipeline red for no real problem.

## 61. Staging tests before anyone is asked to approve
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** After the staging deploy, the agent checks through staging's port that `/api/health`
  reports the exact commit SHA, and that `/`, `/sign-in` and `/nginx-health` answer 2xx/3xx.
- **Why:** The person approving production should only be asked about a release that already works on
  staging. The page checks go through Nginx and the app's real routes, which the health check alone
  does not (#44).

## 62. The always-on link: the same image on AWS Lambda
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The FinImperium image includes the AWS Lambda Web Adapter 1.1.0 (copied from
  `public.ecr.aws/awsguru/aws-lambda-adapter`, pinned by digest `sha256:17cfd08e…`), with
  `AWS_LWA_PORT=3000` and `AWS_LWA_READINESS_CHECK_PATH=/api/health`. Lambda function `zerodown-web`
  runs that exact image from ECR.
- **Why:** One image for EC2 and Lambda means the link recruiters open runs exactly what passed the
  scan, staging and approval. Outside Lambda the adapter is never started, so it changes nothing on EC2.
  Lambda costs nothing while idle and the free tier covers about 400,000 one-second requests a month.
- **Trade-off:** The first visit after a quiet period waits a few seconds while Lambda starts the
  container (cold start).

## 63. Next.js cache in /tmp
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** In the image, `.next/cache` is a link to `/tmp/next-cache`, and the start command
  creates that folder before starting `node server.js`.
- **Why:** On Lambda only `/tmp` is writable. The same change is the first step towards a read-only
  root filesystem on EC2 (#51 "Later").

## 64. Lambda settings
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** 1024 MB memory, 30-second timeout, x86_64, no VPC; logs go to
  `/aws/lambda/zerodown-web` and are kept 7 days; the execution role can only write those logs.
- **Why:** Next.js needs about 1 GB to start quickly (Lambda gives CPU in proportion to memory).
  Outside a VPC the function reaches MongoDB Atlas and Clerk directly without a NAT gateway (#5).
  CloudWatch keeps logs forever by default, which slowly costs money.

## 65. Lambda releases switch an alias, and switch back on failure
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The public function URL serves the alias `live`. A release updates the code, publishes
  a numbered version, moves `live` to it, and checks `/api/health` for the new SHA; if that fails, `live`
  is moved back to the previous version. This happens in the pipeline's last stage, only after the
  production approval.
- **Why:** It is the Lambda version of blue-green: versions are immutable, and moving an alias is one
  atomic change, so visitors get either the old or the new version, never a broken mix.

## 66. Lambda secrets are copied by an admin script, not by Jenkins
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `infra/09-lambda.sh` (run in CloudShell) copies production's secrets from SSM into the
  function's environment, which Lambda encrypts at rest. The CI role can update the code and alias but
  cannot read secrets or change the configuration.
- **Why:** Same rule as on EC2 (#49): Jenkins never sees secrets. After changing secrets with
  `infra/secrets.sh prod`, re-run `09-lambda.sh` once.
- **Trade-off:** Secrets in Lambda's environment are visible to anyone with
  `lambda:GetFunctionConfiguration` in the account (only the admin user).

## 67. Public function URL, protected by budgets
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The function URL has auth type `NONE`, like any public website. Cost protection comes
  from the existing budgets (#12, #24) and the app's own rate limiting (Arcjet).
- **Why:** Visitors must not need AWS credentials. A flood of requests would cost about $0.20 per
  million requests plus compute; the daily $0.60 budget alert would report it within a day.
- **Also:** This (new) account allows 10 concurrent Lambda executions in total, which caps how fast
  a flood can spend money. Reserved concurrency cannot be set below that account limit.

## 68. The Lambda link is released only after production
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The Lambda update is the pipeline's last stage and runs only after the production
  approval and a successful production deploy.
- **Why:** The link is public too, so it must get the same checks (scan, staging, approval) as
  production. When the app server is off, nothing is released anywhere (#60).

## 69. Fixed names from DuckDNS, kept up to date by the servers themselves
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The app server and Jenkins each get a free `<name>.duckdns.org` name. The names and
  the DuckDNS token live in SSM (`/zerodown/duckdns/*`, the token encrypted; entered with
  `infra/duckdns.sh` at a hidden prompt). A systemd timer on each server reads its public IP from the
  instance metadata and updates DuckDNS 30 seconds after boot and every 5 minutes.
- **Why:** Public IPs change on every start (#38). With a fixed name, bookmarks, the Jenkins URL,
  GitHub webhooks and HTTPS certificates keep working. Each server can only read its own name and the
  token (IAM).
- **Names:** `finimperium.duckdns.org` (app) and `zerodown-ci.duckdns.org` (Jenkins).

## 70. HTTPS from Let's Encrypt, proved through DNS
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** `acme.sh` (pinned to release tag 3.1.6) gets an ECDSA P-256 certificate from Let's
  Encrypt using the DNS check: it puts a TXT record on the DuckDNS name through DuckDNS's API. Renewal
  runs 5 minutes after every boot and daily (certificates last 90 days; renewal starts after 60).
- **Why:** The DNS check needs no open port, so Jenkins does not have to be reachable from the whole
  internet just to prove it owns its name. Checking at boot matters because the servers are often off
  for days.
- **Trade-off:** acme.sh keeps the DuckDNS token in its config (`/etc/acme`, root only) for renewals.
- **Result (2026-12-01):** Both certificates were issued on the first run (issuer Let's Encrypt,
  valid until 1 March 2027); `http://finimperium.duckdns.org/` answers 301 to HTTPS.

## 71. The app over HTTPS, without breaking internal checks
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Nginx serves production on 443 for the DuckDNS name (TLS 1.2/1.3, HSTS for one year)
  and redirects plain-HTTP requests *for that name* to HTTPS. Requests to the server's IP address on
  port 80 are still served directly.
- **Why:** Visitors always end up on HTTPS, while the deploy script and the Jenkins tests (which use
  the IP) keep working without certificates.

## 72. One Nginx site definition for HTTP and HTTPS; a bad config is never left behind
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** The locations for production and staging live in `/etc/nginx/snippets/*-site.snippet`
  and are included by both the HTTP and the HTTPS server. `zerodown.conf` includes
  `/etc/nginx/zerodown/tls-*.conf`, which exists only after HTTPS is set up. When `deploy.sh` syncs a
  new config and `nginx -t` fails, it puts the previous files back and stops before deploying.
- **Why:** No duplicated rules that drift apart, and a typo in a config change can never take the
  site down. (Both configurations were checked with `nginx -t` before use.)

## 73. Jenkins behind Nginx on HTTPS only
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** After HTTPS setup, Nginx on the controller serves Jenkins at
  `https://<ci name>.duckdns.org`, Jenkins itself listens only on 127.0.0.1:8080, its URL setting is the
  HTTPS name, and the security group switches from port 8080 to 443 (admin IPs and GitHub's webhook
  ranges). The SSM parameter `/zerodown/duckdns/ci` tells `02-security-groups.sh` which port to open.
- **Why:** The Jenkins password and session no longer cross the internet unencrypted. Because the
  login cookie belongs to the name, not the IP, signing in survives server restarts.

## 74. GitHub webhooks, with a daily scan as a safety net
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** With a stable HTTPS name, GitHub sends a webhook to
  `https://<ci name>.duckdns.org/github-webhook/` on every push, and the multibranch job's periodic
  scan drops from every 2 minutes to once a day. (Supersedes #28 once the webhook is added.)
- **Why:** Builds start within seconds of a push instead of up to 2 minutes later, without hundreds
  of API calls an hour. The daily scan catches anything missed while Jenkins was stopped.
- **Why not the token:** the `github-token` credential lets Jenkins call GitHub (read code, set commit
  statuses, read PRs); a webhook is the opposite direction, GitHub calling Jenkins. Creating webhooks
  needs repository-admin rights, which the token deliberately does not have, so the webhook was added
  once in the GitHub settings (2026-12-01) instead of widening the token.
- **Result (2026-12-01):** GitHub's ping was delivered to Jenkins successfully (the first attempt
  failed only because Jenkins was stopped). The multibranch scan interval changed from 2 minutes to
  1 day (`config.xml` edited through Session Manager, previous file kept as `config.xml.bak-polling`).
  #28 is now superseded.

## 75. Testing the Lambda link before the code is pushed: a separate test repository
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** To test the Lambda setup before the FinImperium changes were pushed, the image was
  built in CloudShell from the uncommitted changes and pushed to a separate ECR repository,
  `zerodown-lambda-test`. The `finimperium` repository only ever receives images built by the pipeline.
  The test repository is deleted once the pipeline has released a real build to Lambda.
  (Done on 2026-12-01, together with Lambda version 1, which used the test image.)
- **Result (2026-12-01):** The function URL answered `/api/health` in 3.1 s on a cold start and
  0.05 s warm; `/` in 0.9 s and `/sign-in` in 0.2 s.

## 76. For now, staging uses the production database (temporary)
- **Date:** 2026-12-01 · **Phase:** 5
- **Decision:** Until the project is finished, staging's `DATABASE_URL` points at the same database as
  production. It will be switched to a separate database (for example `finimperium-staging` on the same
  Atlas cluster) afterwards, as planned in #50.
- **Why:** Vatsal's choice, to get the pipeline running end to end now with the database the app
  already uses.
- **Risk while this lasts:** anything done on staging (sign-ups, test transactions) lands in the real
  data. The automated staging tests only read pages (#61), so the pipeline itself does not write data.

## 77. Database backups run as a scheduled Lambda, not on a server
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** A small Node.js 22 Lambda function, `zerodown-db-backup` (arm64, 256 MB, 5-minute
  timeout), is started every day at 02:00 India time by EventBridge Scheduler. It reads
  `DATABASE_URL` from SSM Parameter Store and writes the backup to
  `s3://<backup bucket>/db-backups/<YYYY-MM-DD>/`.
- **Why:** The EC2 servers are stopped most of the time (#16) to keep the bill near $5, so a cron job
  on a server would simply not run on most days. A Lambda runs whether or not any server is up, takes a
  few seconds a day and stays inside the free tier. EventBridge Scheduler (not the older EventBridge
  rules) is used because it understands time zones, so "02:00 IST" is written as is instead of being
  converted to UTC by hand.
- **Why not mongodump:** the official `mongodump` tool is a separate binary that would have to be
  packed into a Lambda layer or a container image. The MongoDB Node.js driver is already what the app
  uses and does the job in about 100 lines.
- **Format:** one gzipped file per collection, one document per line in canonical Extended JSON
  (keeps types such as ObjectId and Date exact), plus `manifest.json` with each collection's document
  count and index definitions. The function only reads from the database.
- **Permissions:** its role may read only `/zerodown/prod/DATABASE_URL` (and decrypt it with the
  default SSM key) and write only under `db-backups/` in the bucket.
- **Fix during setup:** the first test run failed with "Named export 'EJSON' not found": the
  `mongodb` package is CommonJS, so it is now imported as a default import
  (`import mongodb from "mongodb"; const { MongoClient, EJSON } = mongodb;`), in the restore script too.
- **Result (2026-12-01): blocked, not by the code.** The function now starts, but the database host in
  `/zerodown/prod/DATABASE_URL` (`cluster0.8ezolrj.mongodb.net`) does not exist in DNS: public DNS
  answers NXDOMAIN, from CloudShell and from Lambda alike. The Atlas cluster has been deleted, or the
  connection string is wrong, which also means the deployed app cannot reach its database right now.
  The `db-backup-failed` alarm went off as designed. Next step: Vatsal checks Atlas, then re-enters
  the correct `DATABASE_URL` with `infra/secrets.sh` (prod and staging, #76) and the backup is tested
  again.

## 78. A backup only counts once a restore has been tested
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** `ops/db-restore.mjs` (run from CloudShell) restores a chosen day's backup into a
  database name you give it, recreates the indexes and compares document counts with the manifest
  (PASS/FAIL). It refuses to write into the database the app uses or into a database that already
  has data. With `--drop-after-check` it deletes the test database afterwards.
- **Why:** An untested backup is a hope, not a backup. Restoring into a temporary database on the
  same Atlas cluster (`finimperium-restore-test`, Vatsal's choice) proves the files are complete
  without touching real data, and dropping it afterwards keeps the free cluster's storage clean.
- **Result (2026-12-01):** not run yet. It needs a successful backup first (#77).

## 79. Database backups are kept for 30 days
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** The S3 lifecycle rule for `db-backups/` was changed from 7 to 30 days (Vatsal's
  choice). `jenkins-backups/` keeps its existing rule.
- **Why:** 30 daily copies give a month to notice a mistake (for example data deleted by accident),
  and the app's database is small, so 30 gzipped copies cost a fraction of a cent per month.

## 80. Uptime check every 15 minutes from a Lambda
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** `zerodown-uptime` (128 MB) runs every 15 minutes. It calls `/api/health` on the
  always-on Lambda link and expects `status: "ok"` within 25 seconds. If the app server is running,
  it checks `https://<app name>.duckdns.org/api/health` too. A failed check throws an error.
- **Why:** The always-on link is the URL recruiters open, so it should be watched all the time. The
  app server is checked only while it is running, so a server stopped on purpose does not raise false
  alarms. 15 minutes (about 2,900 runs a month) stays well inside the Lambda free tier; every minute
  would add noise without adding much for a portfolio project.
- **Why not CloudWatch Synthetics or Route 53 health checks:** both cost money per check (Synthetics
  about $0.0012 per run, about $3.50 a month at this rate), which would blow the $5 target.
- **Result (2026-12-01):** manual run returned both checks healthy: the always-on link (`010ed97`,
  1.6 s including a cold start) and the app server (`010ed97`, 0.6 s).

## 81. Servers left running are stopped automatically at 01:00
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** `zerodown-autostop` runs every night at 01:00 India time (Vatsal's choice). It stops
  every running EC2 instance tagged `Project=zerodown` and sends an email listing what it stopped.
  It never terminates anything, and its role may stop only instances carrying that tag.
- **Why:** The biggest risk to the $5 budget is forgetting a server overnight (the three servers cost
  roughly $1.20 a day together). This caps a mistake at one evening; the daily budget alert (#24) only reports
  the cost afterwards, this prevents it. The email also tells Vatsal it
  happened, so a stopped server is never a surprise. Jenkins backs itself up on shutdown (#85), so
  being stopped this way loses nothing.
- **Result (2026-12-01):** a manual run stopped all three servers and listed them; the Jenkins
  server wrote its shutdown backup on the way down (#85).

## 82. Every server reports a filling disk, and its logs are capped
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** `deploy/ops-setup.sh` (sent to each server through SSM Run Command by
  `infra/11-ops.sh`) caps the systemd journal at 200 MB and installs an hourly timer that emails
  (SNS) when the root disk is 80 % full or more, at most once a day per server.
- **Why:** The servers have small disks (8 GB app server). A full disk breaks Docker pulls, builds and
  even SSH/SSM, and it happens silently. 80 % leaves time to react. The script sends the alert itself,
  so no CloudWatch agent (and no custom-metric charges) is needed.
- **Why systemd timers, not cron:** Amazon Linux 2023 does not ship cron by default, and timers log to
  the journal and catch up after the server was stopped (`OnBootSec`).

## 83. The app server cleans up old containers and images daily
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** A daily timer on the app server removes stopped containers and unused images older
  than 7 days (`--filter until=168h`).
- **Why:** Deploys already remove images no container uses (#52), but the old colour is only stopped,
  not removed (#46), and manual tests or failed deploys leave containers and images behind. This
  catches what the deploy script does not, on the 8 GB disk. Rollbacks pull from ECR (#47), so
  nothing needed is lost.

## 84. The build agent keeps a warm build cache, but not an endless one
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** A daily timer on the agent runs `docker builder prune --keep-storage 5GB`, removes
  unused images, and deletes workspace folders not touched for 14 days (branches that were deleted).
- **Why:** The Docker build cache is what makes repeat builds fast, so it is trimmed to 5 GB instead
  of wiped.
  Workspaces of deleted branches are never cleaned by Jenkins itself.

## 85. Jenkins is backed up to S3 every 6 hours and whenever the server stops
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** On the Jenkins server, a timer packs `/var/lib/jenkins` into a `.tar.gz` and uploads
  it to `s3://<backup bucket>/jenkins-backups/` 15 minutes after boot and then every 6 hours. A
  second unit runs the same backup when the server shuts down, so a stop (manual or #81) always leaves
  a fresh copy. Workspaces, caches, logs, the Jenkins `.war`, unpacked plugin files and fingerprints
  are left out (they are rebuilt automatically), which keeps the archive small.
  `infra/jenkins-backup-check.sh` downloads the newest backup and checks that the important files are
  inside it (main config, credentials and the key that decrypts them, the FinImperium job, the agent
  node and its SSH key).
- **Why:** Everything that took time to set up (jobs, credentials, the agent connection, plugins list)
  lives in that folder. With a backup, losing the server costs minutes, not an afternoon. The archive
  contains encrypted credentials together with their key, so the bucket stays private and encrypted
  (#11) and only the Jenkins role may write there.
- **Result (2026-12-01):** a manual backup (72 MB, 337 files, 92 plugins) passed
  `jenkins-backup-check.sh`; stopping the server produced a second backup automatically. All timers
  (cleanup, disk check, and on Jenkins the backup and its shutdown unit) are active on the three servers.

## 86. Alerts go to one email through SNS, from six CloudWatch alarms
- **Date:** 2026-12-01 · **Phase:** 6
- **Decision:** One SNS topic, `zerodown-alerts`, emails `parmarvatsal75@gmail.com` (Vatsal's choice;
  the subscription must be confirmed once from the email). Six CloudWatch alarms send to it, both when
  they go off and when they recover:
  `db-backup-failed`, `db-backup-missing` (no run in 24 h; replaced by `db-backup-not-succeeded`, #87), `site-down` (two failed uptime checks in a
  row, so one slow cold start does not wake anyone), `uptime-not-running`, `live-link-errors` (5 or
  more errors in 5 minutes on the always-on link) and `autostop-failed`. The servers' disk alerts and
  the auto-stop note use the same topic. Lambda logs are kept for 14 days.
- **Why:** Email is free for SNS at this volume, and one topic means one place to change the address.
  The "missing" alarms catch the quiet failure where a schedule stops firing, which an error alarm
  alone never notices. Ten CloudWatch alarms are free, so six cost nothing.

## 87. Backup alarms look at a whole day, and one counts successful backups
- **Date:** 2026-12-02 · **Phase:** 6
- **What happened:** the first night, `db-backup-failed` (1-hour window) went to ALARM after each failed
  run and back to OK an hour later, sending "OK" emails at 01:55 and 05:04 while no backup had actually
  succeeded. `db-backup-missing` stayed OK because it only counted runs, and failed runs still count.
- **Decision:** `db-backup-failed` now looks at 24 hours, so one failure gives one ALARM email and the
  alarm stays in ALARM until a full day passes without errors. `db-backup-missing` is replaced by
  `db-backup-not-succeeded`, a metric-math alarm on runs minus failed runs over 24 hours (missing data
  counts as zero, so a schedule that stops firing also trips it). It returns to OK only after a backup
  really succeeds. Still six alarms, still free.
- **Why:** an "OK" email should mean the data is safe. For a daily job, an hourly window measures the
  wrong thing.
