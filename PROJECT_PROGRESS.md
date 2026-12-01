# Sock Shop DevOps: Project Progress Update

_As of 30 Nov 2026 · @Hiu_

## Summary

**Staging is finished and live; production has not started.** Sock Shop, a 14-service demo shop, now goes from `git push` to https://sockshop-staging.link with no manual steps. CI checks every push, and only a fully green run hands over to CD, which builds AWS with Terraform and deploys over SSM.

**What changed since Nov 26 (Nov 30): real tests and stricter CI.**

- **User-journey test** ([tests/smoke/user-journey.sh](tests/smoke/user-journey.sh)). It walks catalogue → login → empty cart → add the cheapest item → check the cart → place an order, retries while services start, and names the failing step with its HTTP status and response. Against staging all 6 steps passed and created a real order; a wrong password and an unreachable host both fail with exit 1. It now runs in the kind job, on the server after each deploy, and against the public URL at the end of CD.
- **Terraform checks job:** `fmt`, `validate` and `tflint` pass on `staging/` and `staging/github-oidc/`. `trivy` found 6 HIGH/CRITICAL issues; each is listed in [.trivyignore](.trivyignore) with a reason (2 accepted by design, 3 to fix by 2027-01-31, after which CI fails).
- **Lint job:** ShellCheck on every tracked script and actionlint on the workflows, both passing. Two real warnings were fixed.
- **Deploys now wait for all of it:** CD runs only after sync check, kubeconform, lint, Terraform checks and the kind job are green.
- **First fully green run of the whole pipeline (Nov 30).** All 6 jobs passed on `staging`: sync check (8s), kubeconform (10s), lint (18s), Terraform checks (33s), kind deploy + user journey (5m59s) and deploy to staging (4m42s), about 11 minutes from push to live. The user-journey test passed in all three places: kind, on the server and through the public URL. Section 4 lists each job, its files and why it exists.
- **Command guide ([COMMANDS.md](COMMANDS.md)).** One page on when to use `make` (staging start/stop/restore, manifest regeneration), `docker` (local runs and CI tooling) and `terraform` (infrastructure changes only; CD runs `apply`). It also documents running the whole shop locally with Docker Compose at no AWS cost. Checked on Nov 30: the storefront and catalogue API returned HTTP 200 at http://localhost.

**Earlier (Nov 25–26):**

- **GitHub OIDC is live.** CD now assumes a short-lived IAM role; no AWS access keys are stored in GitHub. This closes the top security item from the last report.
- **Daily disk backups and one-command restore.** An EBS snapshot runs at 03:00 UTC and 7 are kept (~$2/month). `make restore AZ=b` rebuilds the server from a snapshot in any availability zone in about 15–20 minutes.
- **Idle auto-stop actually works now.** The node idles at 12–13% CPU, so the old 5% threshold never fired and staging ran 24/7. The threshold is now 15%.
- **Login fixed.** Redis (session-db) could not write its snapshots, then refused all writes. It now has a writable `/data` volume.
- **Add to cart fixed (Nov 26).** The cart and orders databases used the untagged `mongo` image, which now pulls MongoDB 8.x. The 2017 carts service's driver can't talk to it (`Unsupported OP_QUERY command`), so every add to cart returned HTTP 500. Both databases are now pinned to `mongo:4.4.0`, matching the Helm chart.
- **Grafana dashboards are provisioned from code**, and stale docs and scripts were cleaned up (Nov 23).

**Still open:** production environment and promotion, `terraform plan` review before apply, alerting (Alertmanager), persistent database storage, secrets (Grafana is still admin/admin), the 3 open trivy findings (due 2027-01-31) and the K3s 1.27 upgrade. All work is on the `staging` branch; nothing is merged to `master` yet.

## Status at a glance

8 of 15 workstreams are done, 4 are partly done and 3 have not started. Everything in the "Not started" rows belongs to production.

| Workstream | Status | Where it stands (Nov 30) |
| --- | --- | --- |
| CI checks | ✅ Done | Sync check, kubeconform + Helm lint, ShellCheck + actionlint, kind deploy on every push and PR |
| End-to-end tests | ✅ Done | User-journey test (browse → login → cart → order) wired into kind, the server and the live URL; passed in all three in the Nov 30 pipeline run |
| IaC checks | 🟡 Partly done | fmt, validate, tflint pass; trivy has 3 open findings (IMDSv2, ALB headers, unencrypted disk) due 2027-01-31 |
| Infrastructure as Code | ✅ Done | Terraform builds VPC, EC2, ALB, ACM, Route 53, IAM, CloudWatch and DLM; state in S3 + DynamoDB lock |
| CD to staging | ✅ Done | Runs only after green CI; apply, start server, deploy over SSM, end-to-end curl |
| Network lockdown | ✅ Done | Ports 22 and 6443 closed; only NodePort 30080 from the ALB |
| CI credentials (OIDC) | ✅ Done | Short-lived IAM role since Nov 25; no stored AWS keys |
| Backup and restore | ✅ Done | Daily EBS snapshot, 7 kept; `make restore AZ=b` in ~15–20 min |
| Cost control | ✅ Done | t3.medium default; idle stop at <15% CPU for 30 min; `make up / down` |
| Monitoring | 🟡 Partly done | Prometheus + Grafana with dashboards; no Alertmanager, so alerts notify nobody |
| Data persistence | 🟡 Partly done | Disk snapshots exist, but databases use emptyDir and lose data on pod restart |
| Secrets | 🟡 Partly done | Keys gone from GitHub; Grafana still admin/admin, DB credentials in manifests |
| Plan review before apply | ⬜ Not started | CD runs `terraform apply -auto-approve` |
| Production environment | ⬜ Not started | No prod account, Terraform or CD job |
| Merge to master | ⬜ Not started | All work still on `staging` |

## 1. Overview

The goal was to run an open-source microservice shop on AWS so that every push is checked and then deployed to a live HTTPS site with no manual steps. Sock Shop has about 14 services: front-end, catalogue, carts, orders, payment, user, shipping, queue-master, RabbitMQ and their databases.

Work ran from February to November 2026, all on the `staging` branch, in three parts:

- **CI:** GitHub Actions checks every push (manifest validation, Helm lint, and a test deploy in a throwaway kind cluster).
- **Infrastructure as Code:** Terraform builds the whole AWS staging environment (VPC, EC2, K3s, load balancer, HTTPS, DNS, idle auto-stop, daily snapshots) plus a separate admin-applied stack for the GitHub OIDC role.
- **CD:** after a green CI run on `staging`, CD provisions AWS, deploys the shop and monitoring on the server over SSM, and checks the live site end to end.

## 2. How it works

```mermaid
flowchart LR
    push["Push to staging<br/>git push"] --> ci["CI checks<br/>lint + kind smoke test"]
    ci -- if green --> cd["CD deploy<br/>OIDC, Terraform, SSM"]
    cd --> state["Terraform state<br/>S3 + DynamoDB lock"]
    shopper["Shopper<br/>web browser"] --> r53

    subgraph aws["AWS eu-central-1 · one staging VPC"]
        r53["Route 53 + ACM<br/>domain name, free TLS certificate"] --> alb["Load balancer<br/>HTTPS, HTTP redirect, health checks"]
        alb -- "NodePort 30080 only" --> ec2["EC2 t3.medium<br/>K3s: shop + monitoring<br/>idle stop below 15% CPU"]
        ec2 --> snap["Daily EBS snapshot<br/>7 kept, restore to any AZ"]
    end

    cd -- "apply + deploy via SSM" --> ec2
```

The top row is the pipeline: a push runs CI, and only a green build calls CD, which signs in to AWS through GitHub OIDC and keeps Terraform state in S3. CD builds AWS with Terraform, then runs the deploy on the server over SSM, so kubectl never leaves the server. Shoppers reach the shop through Route 53, the HTTPS load balancer and NodePort 30080; a daily snapshot of the server's disk can rebuild it in any availability zone. Publicly, only ports 80/443 on the ALB are open.

## 3. Why these methods

Each choice traded scale for low cost and simplicity, which suits a single staging environment.

| Choice | What it does here | Why it was chosen | Alternative not used |
| --- | --- | --- | --- |
| Terraform | Builds every AWS resource from code in `staging/` | Repeatable, reviewable, can be destroyed and rebuilt in one command | Clicking in the AWS console |
| S3 backend + DynamoDB lock | Stores Terraform state centrally, one run at a time | CI runners are throwaway; the lock stops two runs clashing | Local state file |
| K3s on one EC2 | Lightweight Kubernetes on a single t3.medium | Real Kubernetes for ~$30/month; EKS charges ~$73/month for the control plane alone | Amazon EKS |
| AWS SSM | CD runs the whole deploy (kubectl) on the server itself | No SSH keys; neither port 22 nor 6443 is reachable from the internet | SSH, or kubectl over 6443 |
| GitHub OIDC | CD gets a short-lived IAM role per run | No long-lived AWS keys to leak or rotate | Access keys in GitHub secrets (used until Nov 25) |
| S3 manifest bundle | CD uploads the manifests for the tested commit; the server fetches them with a 30-minute presigned URL | The server deploys exactly what CI tested, with no Git access or stored credentials | Cloning the repo on the server |
| Elastic IP | Fixed public IP for the server | Address survives stop/start; K3s itself now uses the private IP | Changing public IP |
| ALB + ACM + Route 53 | HTTPS entry point, free certificate, domain name | Managed TLS, HTTP to HTTPS redirect, health checks | Ingress controller with Let's Encrypt |
| NodePort 30080 | Exposes the front-end to the ALB only | No ingress controller to run on a small node | nginx-ingress (removed) |
| DLM snapshots | Daily EBS snapshot, 7 kept | ~$2/month for a full-disk restore point in any AZ | No backup, or Velero |
| Reusable CD workflow | CI calls `cd.yml` only after every check passes | One deploy path; a red build can never reach AWS | Separate CI and CD triggers |
| kind in CI | Spins up Kubernetes inside the GitHub runner | Catches broken manifests for free before AWS is touched | Testing only on AWS |
| User-journey test in bash + curl | One script walks browse → login → cart → order; runs in kind, on the server and on the live URL | No extra tools on the server beyond `jq`; the same test everywhere | Browser tests (Playwright), or only checking the home page |
| trivy with an expiring `.trivyignore` | Scans Terraform for misconfigurations; each exception has a reason, open ones an end date | Known gaps stay visible and come back as CI failures instead of being forgotten | Fixing everything at once, or not scanning |

## 4. CI/CD pipeline

CI blocks broken manifests before anything reaches AWS; only a fully green CI run on `staging` calls CD, which rebuilds staging from code and checks that the live site answers.

```
push / PR (any branch)
 ├─ Sync check ────────┐
 ├─ kubeconform ───────┼─► kind deploy + user journey ─┐
 ├─ Lint ──────────────┼───────────────────────────────┤
 └─ Terraform checks ──┴───────────────────────────────┴─► Deploy staging (push to staging only)
```

The four fast checks run in parallel; the kind test waits for the two manifest checks, because there is no point deploying YAML that is invalid or out of sync. Each layer catches cheaper mistakes before a slower or costlier step runs.

**Jobs and the files behind them** (times from the Nov 30 run):

| Job | Time | Files it uses | What it catches |
| --- | --- | --- | --- |
| Sync check | 8s | [deploy/kubernetes/Makefile](deploy/kubernetes/Makefile) (`check-complete-demo`), [Dockerfile](deploy/kubernetes/Dockerfile), `manifests/`, `complete-demo.yaml` | A manifest edited without regenerating `complete-demo.yaml`, the file that is actually deployed |
| kubeconform + Helm lint | 10s | Every YAML under `deploy/kubernetes/`, [helm-chart/](deploy/kubernetes/helm-chart/) | Wrong `apiVersion`, unknown or misspelled fields, a chart that does not render; no cluster needed |
| Lint | 18s | Every tracked `*.sh`, [.github/workflows/](.github/workflows/) | Shell bugs in the deploy scripts and broken workflow syntax before they fail mid-deploy |
| Terraform checks | 33s | [staging/](staging/), [staging/github-oidc/](staging/github-oidc/), [.tflint.hcl](.tflint.hcl), [.trivyignore](.trivyignore) | Unformatted or invalid Terraform, AWS provider mistakes, new HIGH/CRITICAL security misconfigurations; matters because CD applies with `-auto-approve` |
| kind deploy + user journey | 5m59s | `complete-demo.yaml`, [tests/smoke/user-journey.sh](tests/smoke/user-journey.sh) | A shop that deploys but does not work, such as the Nov 26 add-to-cart bug; costs nothing in AWS |
| Deploy staging | 4m42s | [cd.yml](.github/workflows/cd.yml), `staging/*.tf`, [ssm-run.sh](staging/ssm-run.sh), [remote-deploy.sh](staging/remote-deploy.sh), `manifests-monitoring/`, `user-journey.sh` | Infrastructure drift, a failed rollout on the real server, or a broken network path (DNS, TLS, ALB) |

**CI** ([.github/workflows/ci.yml](.github/workflows/ci.yml), every push and pull request):

1. **Sync check:** `complete-demo.yaml` must match the individual manifests, so the two never drift.
2. **kubeconform + Helm lint:** validates every Kubernetes YAML and the rendered Helm chart against Kubernetes 1.27.
3. **Lint:** ShellCheck on every tracked script and actionlint on the workflow files (including the bash inside `run:` steps). `staging/user-data.sh` is left as is, because editing it makes Terraform modify the server; `install/` is an unused upstream installer and is skipped. The two false positives are switched off inline with a comment.
4. **Terraform checks:** `terraform fmt`, `validate` and `tflint` ([.tflint.hcl](.tflint.hcl)) on `staging/` and `staging/github-oidc/`, then `trivy config` for HIGH/CRITICAL misconfigurations. Exceptions live in [.trivyignore](.trivyignore), each with a reason; open ones carry an expiry date.
5. **kind deploy test:** creates a temporary cluster in the runner, deploys the full shop, waits for every deployment, curls the front-end, then runs the **user-journey test**.
6. **Deploy staging:** only on a push to `staging`, and only after steps 1–5 pass, CI calls `cd.yml` as a reusable workflow.

**The user-journey test** ([tests/smoke/user-journey.sh](tests/smoke/user-journey.sh)) checks what a shopper does, not just that the page loads:

1. List the catalogue.
2. Log in as `user` / `password`.
3. Empty the cart.
4. Add the cheapest item.
5. Check that the cart holds it.
6. Place an order.

It retries while services are still starting. On failure it prints the step, the HTTP status and the response, and exits 1. It runs in three places: the kind job, on the server inside `remote-deploy.sh` (which installs `jq` if missing), and in CD against the public URL. The script travels in the deploy bundle, so the server always has the copy CI tested.

**CD** ([.github/workflows/cd.yml](.github/workflows/cd.yml), called by CI or started by hand):

1. Check out the exact commit CI tested and get AWS credentials through **GitHub OIDC** (short-lived role, no stored keys).
2. `terraform apply` builds or updates the infrastructure.
3. Start the EC2 instance if the idle alarm stopped it (or wait if it is still stopping), then wait until it is Online in SSM.
4. Upload the shop and monitoring manifests to S3 and create a presigned URL valid for 30 minutes.
5. Over SSM, run `remote-deploy.sh` on the server: pin K3s to the private IP, download the bundle, apply the shop and Prometheus/Grafana, wait for every rollout, smoke-test front-end, Prometheus and Grafana locally, and run the user-journey test. It fails loudly at any step.
6. End-to-end check: curl https://sockshop-staging.link through Route 53 and the ALB until it answers, then run the user-journey test against the public URL.
7. Delete the bundle from S3.

CD uses the `staging` GitHub Environment, and a concurrency group stops two deploys running at once. There is no production job yet. When there is one, it will be manual: after the `staging` → `master` pull request is approved, an approved engineer starts the production deploy by hand. A merge never deploys on its own (see section 8).

## 5. AWS and cost

Staging costs about $60–70/month if it runs 24/7, and roughly $30/month when the server is stopped most of the time. Everything runs in eu-central-1 (Frankfurt). Figures are approximate on-demand list prices, not taken from the AWS bill.

| Resource | Size | Approx. USD/month (24/7) | Billed while stopped? |
| --- | --- | --- | --- |
| EC2 K3s server | t3.medium, 4 GB RAM | ~30–35 | No |
| Application Load Balancer | 1 ALB | ~20 | Yes |
| EBS disk | 50 GB gp3 | ~5 | Yes |
| Elastic IP / public IPv4 | 1 address | ~4 | Yes |
| EBS snapshots (new) | 7 daily, incremental | ~2 | Yes |
| Route 53 zone + domain | sockshop-staging.link | ~1 | Yes |
| S3 state + DynamoDB lock | Tiny | <1 | Yes |

**How the downsizing works:**

- A CloudWatch alarm stops the EC2 instance after 30 minutes below **15% CPU**. It was 5% until Nov 25, but the node never drops below ~12% (K3s, Prometheus, JVM services, bot traffic), so the alarm never fired and staging ran 24/7. Over 48 hours of 5-minute samples the minimum was 12.1%.
- `make up`, `make down`, `make status` and `make url` start, stop and check the server by hand. It boots in about 2 minutes.
- CD starts the server itself if the alarm stopped it, so a deploy never fails just because staging was idle.

**Instance sizing history:** t3.micro (1 GB) overloaded and SSM timed out; t3.small (2 GB) still could not start all services; t3.medium (4 GB) works, also with Prometheus and Grafana. On Nov 20 the `variables.tf` default was corrected from t3.large to t3.medium, because the uncommitted `terraform.tfvars` meant CD would have paid for the larger size.

## 6. Risk, cost and security considerations

For a staging demo I put low cost and simplicity first, accepting risks only where losing the environment would cost time, not customer data or money. Since Nov 25 stored AWS keys and "no backup" are off the list; the remaining open items are plan review, alerting, secrets and database persistence.

### Security

| Risk | What I did | Still open |
| --- | --- | --- |
| Server login stolen or brute-forced | No SSH key pair; port 22 closed. All admin access through AWS SSM, logged in AWS | None |
| Kubernetes API (6443) exposed | Port 6443 closed; kubectl runs only on the server, through SSM | None |
| Users bypass HTTPS | ACM certificate on the ALB; HTTP redirects to HTTPS; NodePort 30080 accepts only the ALB security group | None |
| Dashboards exposed | Prometheus and Grafana reachable only through an SSM tunnel | Grafana password is still admin/admin |
| AWS keys leaked | **GitHub OIDC since Nov 25:** CD assumes a short-lived IAM role; no keys stored in GitHub | None |
| App secrets in plain text | Not yet addressed | DB credentials live in the manifests; move to Kubernetes Secrets or Secrets Manager |
| Deploy bundle leaked | Private state bucket; 30-minute presigned URL, masked in logs, file deleted after the run | None major |
| Terraform state leaked or corrupted | S3 encrypted, versioned, public access blocked; DynamoDB lock; state out of Git | None major |
| Server role too powerful | EC2 role has only the AWS-managed SSM policy | None |
| Server and ALB misconfiguration | `trivy` scans the Terraform on every push; 2 findings accepted by design (public ALB, open outbound traffic for the node) | IMDSv2 not enforced, ALB keeps invalid headers, root disk not encrypted; ignored until 2027-01-31, then CI fails. Encrypting the disk replaces the server, so it is planned like a restore |
| Old, unpinned images | Not yet addressed | Public `weaveworksdemos/*` images from 2016–17; `redis:alpine` untagged (`mongo` pinned to 4.4.0 on Nov 26); K3s 1.27 is end of life |

### Cost

| Decision | Saving | Risk I accepted |
| --- | --- | --- |
| K3s on EC2 instead of EKS | ~$73/month EKS control-plane fee | I manage Kubernetes myself; no managed upgrades |
| One server, no high availability | Pay for one instance, not three | A server failure takes the shop down (now ~15–20 min to restore) |
| Public subnets, no NAT gateway | ~$35/month per NAT gateway | The server has a public IP, so security groups must be strict (they are) |
| Auto-stop after 30 min below 15% CPU | Most of the EC2 cost | The first visitor waits ~2 minutes while it boots |
| ALB instead of a free ingress certificate | None; it costs ~$20/month | Managed TLS and health checks; biggest cost while idle |

### Reliability and operations

| Risk | What I did | Still open |
| --- | --- | --- |
| Broken change reaches AWS | CD runs only after a fully green CI run: lint, Terraform checks, and a full kind deploy with the user-journey test | CD runs `terraform apply -auto-approve` with no plan review |
| Shop loads but login, cart or checkout is broken | User-journey test places a real order in kind, on the server and through the public URL after every deploy | Covers one happy path only; payment and shipping failures are not tested |
| Two deploys clash | One deploy path, a concurrency group and the DynamoDB lock | None |
| Server or AZ lost | **Daily EBS snapshot, 7 kept; `make restore AZ=a\|b\|c`** rebuilds the server in any AZ | Up to 24 hours of data since the last snapshot |
| Database data lost | Accepted for a demo: databases use emptyDir storage | A pod restart wipes orders and users; use persistent volumes |
| Sessions break | session-db now has a writable `/data` volume (Nov 25) | None |
| Silent failures | Smoke tests on the server, end-to-end check of the live URL, Prometheus alert rules | No Alertmanager, so alerts notify nobody; logs only on the node |

## 7. Challenges and what failed

The hardest problem was how K3s used the Elastic IP: about four certificate fixes in May, then the root cause of a broken cluster in November. Most other failures were small mismatches between files (ports, paths, variables, thresholds) that only showed up at deploy time or in production-like use.

| Date (2026) | Problem | Cause | Fix |
| --- | --- | --- | --- |
| Nov 30 | trivy flagged 6 HIGH/CRITICAL issues in the Terraform | Public ALB, open egress, no IMDSv2, ALB keeps invalid headers, unencrypted root disk | No infra change yet: each listed in `.trivyignore` with a reason; 3 open ones expire 2027-01-31 |
| Nov 30 | ShellCheck found 2 real warnings | Bugs in `check-deployment-status.sh` and `staging/terraform-import.sh` | Fixed; 2 false positives disabled inline with a comment |
| Nov 26 | Add to cart returned HTTP 500 | Untagged `mongo` pulled MongoDB 8.x, which removed the legacy wire opcodes the old carts driver uses | Pinned carts-db and orders-db to `mongo:4.4.0` |
| Nov 25 | Login broke; Redis returned MISCONF | session-db had a read-only root filesystem and no `/data` volume, so snapshots failed and Redis refused all writes | Mounted an emptyDir at `/data` |
| Nov 25 | Staging never auto-stopped | Idle threshold 5% CPU, but the node never drops below ~12% | Threshold raised to 15% |
| Nov 25 | Deploy failed while the server was shutting down | CD tried to start an instance that was still `stopping` | CD now waits for a stopping instance first |
| Nov 20 | CoreDNS never ready; user and catalogue restarted thousands of times; metrics pods crash-looped | K3s was started with an old Elastic IP as its external IP, so pods called an API address that no longer existed | K3s uses the private IP; the deploy script fixes old configs and fails if the API endpoint is wrong |
| Nov 20 | Public ports, duplicate deploys, oversized default | Security group open to 0.0.0.0/0; `ci.yml`, `cd.yml` and `main.yaml` all deployed; t3.large default | Only 30080 from the ALB; CI calls CD only when green; deleted `main.yaml`; default t3.medium |
| Jul 29 | Cost too high for an idle demo | Server ran 24/7 | Auto-stop alarm plus `make up/down` |
| May 20 | ALB health checks failed (502) | Front-end NodePort was 30001, ALB expected 30080 | NodePort 30080 in both manifests |
| May 20 | CI kind setup broke | Third-party `engineerd/setup-kind` action stopped working | Install kind directly with curl |
| May 9–20 | kubectl rejected the server certificate | Cert made for the old IP; IP changed on restart | Elastic IP, `--tls-san`, CD cert patch; replaced on Nov 20 by kubectl on the server |
| May 10 | Cert-fix script broke when sent through SSM | Quotes and newlines mangled in the JSON command | Script written to a temp file, passed with `jq --rawfile` |
| May 9 | Terraform state locked; CI lost state | State was local; a cancelled run left a lock | State moved to S3 with a DynamoDB lock |
| May 1 | CD stopped at a prompt | `bastion_cidr_block` had no default | Added a default |
| Apr 22 | Pods would not start; SSM timed out | t3.micro and t3.small had too little memory | Moved to t3.medium |
| Apr 22 | Deploy failed on a missing dependency | Old nginx-ingress chart no longer downloadable | Removed nginx-ingress; ALB + NodePort |
| Apr | AWS CLI "Signature expired" | Laptop clock was wrong | Re-synced the clock |
| Mar | kubeconform failed on non-Kubernetes files | It scanned Helm templates and Terraform folders | Excluded those paths |

## 8. Next steps and production plan

The top priority is now production; GitHub OIDC and backups from the Nov 23 list are done. Cheap staging hardening comes first because it de-risks production.
### Staging hardening (≈ $0–5/month extra)

| Priority | Area | Improvement | Why |
| --- | --- | --- | --- |
| High | Monitoring | Deploy Alertmanager to Slack or e-mail (`manifests-alerting/` exists) | Alert rules exist but notify nobody |
| High | Security | Change the Grafana password; move DB credentials to Secrets | admin/admin and plain-text credentials |
| Medium | CI/CD | `terraform plan` on pull requests; apply only after approval | See changes before they hit AWS |
| Medium | Reliability | PersistentVolumes (K3s local-path) for the databases | A pod restart loses all orders and users |
| Medium | Supply chain | Pin every image tag; mirror to ECR with scan-on-push | Images are from 2016–17; `redis:alpine` is untagged; an untagged `mongo` already broke the cart once |
| Medium | Platform | Upgrade K3s from 1.27 to a supported version | 1.27 is end of life |
| Medium | Security | Fix the 3 open trivy findings before 2027-01-31: enforce IMDSv2 and drop invalid ALB headers (in place), encrypt the root disk (replaces the server, plan like a restore) | CI fails after the expiry date |
| Medium | Testing | Confirm the user-journey test passes in the kind job and in a real CD deploy | Only the run against staging has been seen so far |
| Low | Cost | AWS Budget + Cost Anomaly Detection (free) | Catch surprises early |
| Low | Sizing | Run the load test in `manifests-loadtest/` | Size production on data, not guesses |

### Production plan (recommended: EKS, multi-AZ, ~4–5 engineer-weeks)

Decisions needed first: target availability (e.g. 99.9%), expected traffic, whether shop data must persist, monthly budget, and the production domain.

1. **Foundation (2–3 days):** separate prod AWS account, own state bucket and OIDC role, `production` GitHub Environment that only approved people can deploy to, by hand; CloudTrail, GuardDuty, Budgets.
2. **Terraform refactor (2–3 days):** move `staging/` into reusable modules with `envs/staging` and `envs/prod`.
3. **Network (1–2 days):** VPC across 3 AZs; ALB and NAT public, nodes private; S3 gateway endpoint.
4. **Cluster (3–4 days):** EKS with 3 × t3.large (one per AZ), EBS CSI, AWS Load Balancer Controller, autoscaling.
5. **Data (2–3 days):** databases as StatefulSets on gp3 volumes; AWS Backup daily, weekly cross-region copy.
6. **App hardening (3–4 days):** Helm chart with prod values, ≥2 replicas, PDBs, limits, HPA, NetworkPolicies, pinned images from ECR.
7. **Security (2 days):** WAF on the ALB, Secrets Manager via External Secrets, Pod Identity, no public node IPs.
8. **Observability (2–3 days):** kube-prometheus-stack with Alertmanager, ALB 5xx alarms, Fluent Bit to CloudWatch Logs.
9. **CI/CD promotion (2 days):** `staging` → PR to `master` → reviewer approves → an approved engineer starts the prod deploy **by hand** (Run workflow). A merge never deploys on its own. `helm upgrade --atomic`, smoke test and automatic rollback; the same image digest is promoted.
10. **Go-live (2–3 days):** load test at 2× peak, restore drill, runbooks, DNS cut-over.

| Option | Setup | USD/month on-demand | With 1-yr Savings Plan | Availability |
| --- | --- | --- | --- | --- |
| A. Lean | Hardened single K3s node, t3.xlarge | ≈ 215 | ≈ 175 | One AZ; ~20 min downtime during a restore |
| **B. Recommended** | **EKS, 3 × t3.large across 3 AZs** | **≈ 440** | **≈ 375** | **Survives losing a node or an AZ** |
| C. Fully managed data | B + DocumentDB, RDS, ElastiCache, Amazon MQ | ≈ 750–850 | ≈ 690–790 | B + managed DB failover and point-in-time recovery |

Option B is the smallest setup that survives losing an AZ and runs the same way as staging. Move individual databases to managed services only when durability becomes a business requirement. Internet data transfer ($0.09/GB after 100 GB) is not included.

## 9. What I learned

The biggest lesson: most failures came from small mismatches between files and assumptions, not from the tools themselves.

- **Infrastructure as Code:** with Terraform I can destroy and rebuild the whole environment. Remote state, a fixed IP and backups belong in place on day one, not after things break.
- **Kubernetes in practice:** I learned to size memory for 14 services, to expose apps with a NodePort behind a load balancer, and how TLS certificate SANs work. Running kubectl on the server over SSM was simpler and safer than keeping the API reachable and patching its certificate.
- **Networking:** a workaround can become the next bug. Pinning K3s to the Elastic IP fixed kubectl in May, then broke the cluster's internal API calls (CoreDNS never became ready, pods restarted thousands of times) once that IP was stale.
- **CI/CD design:** a free kind cluster catches most errors before AWS costs money. There should be one deploy path, gated on green CI, and steps should fail loudly. A page that loads is not a working shop: login and the cart broke twice in November (Redis, then MongoDB) while the home page check stayed green, which is why the user-journey test now places a real order.
- **Security scanning:** a scanner's findings don't all need fixing on day one. Writing down why each is accepted, and putting an expiry date on the ones still open, keeps them from being forgotten.
- **Credentials:** OIDC was less work than expected and removes long-lived AWS keys from GitHub; it should have been the starting point.
- **Cloud cost:** a cost control is only real once you see it fire. The 5% idle alarm looked right but never triggered; measuring the real idle CPU (12%) fixed it. Fixed costs such as the ALB keep billing while the server is off.
- **Defaults matter:** the `variables.tf` default was t3.large while the right size lived in an uncommitted tfvars, so CD would have paid for the bigger server. The session-db container had a read-only filesystem by default, so Redis refused all writes and login broke.
- **Debugging:** reading logs over SSM and keeping one source of truth for ports and names solved most problems.
