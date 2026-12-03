# Commands: when to use make, docker and terraform

This repo uses three command-line tools. They work at different levels and each has its own job:

| Tool | Level | You use it for |
|---|---|---|
| `make` | Daily shortcuts | Starting, stopping and restoring the staging server; regenerating manifests |
| `docker` | Local and CI tooling | Running the whole shop on your laptop; running CI checks in pinned containers |
| `terraform` | AWS infrastructure | Changing what exists in AWS (EC2, ALB, IAM, alarms, backups) |

**Rule of thumb:** use a `make` target if one exists. Use `docker compose` to try the shop locally. Run `terraform plan` only when you change files in `staging/*.tf`, and let CD run `apply`.

## make: daily shortcuts

The root [Makefile](Makefile) wraps `aws` CLI calls and scripts. It finds the instance by its Name tag, so it keeps working after the instance is replaced. It uses the `sockshop` AWS profile (account 414772274298).

| Command | When to use it |
|---|---|
| `make up` | Before you use or demo staging. The app is ready at https://sockshop-staging.link in about 2 minutes. |
| `make down` | When you are done. The instance also stops by itself after 30 minutes idle. |
| `make status` | To check whether the instance is `running` or `stopped` |
| `make url` | To print the app URL |
| `make snapshots` | To list the daily disk snapshots, newest last |
| `make restore AZ=b` | To rebuild the server from a snapshot in another availability zone (about 15–20 minutes) |
| `make gen-complete-demo` | **After you edit any file in `deploy/kubernetes/manifests/`.** Regenerates `complete-demo.yaml`, the file that is actually deployed. Needs Docker. |
| `make check-generated-files` | To check that `complete-demo.yaml` is in sync, the same check CI runs |

## docker: local runs and CI tooling

You rarely call `docker` directly against staging. It is used in two ways.

**1. Behind other commands.** These run in containers so the result is the same on every machine:

- `make gen-complete-demo` builds a small image from [deploy/kubernetes/Dockerfile](deploy/kubernetes/Dockerfile) and generates the manifests inside it.
- CI ([ci.yml](.github/workflows/ci.yml)) runs the sync check, ShellCheck, actionlint and trivy in containers. You can run the same `docker run` lines locally before you push.

**2. Running the whole shop on your laptop**, with no AWS and no cost. This uses Docker Compose with the files in [deploy/docker-compose/](deploy/docker-compose/).

### Run Sock Shop locally

```bash
cd deploy/docker-compose

docker compose up -d                 # start all services in the background
docker compose ps                    # see what is running
docker compose logs -f front-end     # follow the logs of one service (carts, orders, ...)
docker compose restart carts         # restart one service
docker compose down                  # stop and remove the containers
```

Then open **http://localhost**. You can register a user, add socks to the cart and place an order.

| URL | What answers |
|---|---|
| http://localhost | Storefront, through the edge router on port 80 |
| http://localhost/catalogue | Product list as JSON |
| http://localhost:8079 | Front-end directly, without the edge router |

Checked on 30 Nov 2026: `/`, `/catalogue` and `/tags` all returned HTTP 200, and the catalogue returned real products ("Holy" 99.99, "Colourful" 18, "SuperSport XL" 15).

### Add monitoring locally

```bash
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up -d
```

| Tool | URL |
|---|---|
| Grafana | http://localhost:3300 (admin / admin) |
| Prometheus | http://localhost:9090 |
| Alertmanager | http://localhost:9093 |

Locally, Grafana uses port **3300**, not 3000. Port 3000 in the main README is for the SSM tunnel to staging.

### Warnings you can ignore

- `The "MYSQL_ROOT_PASSWORD" variable is not set`: the catalogue database still starts. Set it in the environment to silence the warning.
- `the attribute 'version' is obsolete`: newer Docker Compose ignores the `version:` line.

## terraform: changing AWS infrastructure

Terraform code in [staging/](staging/) describes every AWS resource for staging: VPC, EC2, ALB, ACM certificate, Route 53, IAM, CloudWatch alarms and snapshot policy. State is stored in S3 with a DynamoDB lock.

Use it **only when you change the infrastructure itself**, for example a new instance type, an extra port or a new alarm:

```bash
cd staging
terraform fmt         # format the code (CI fails if this changes anything)
terraform validate    # catch syntax and reference errors
terraform plan        # preview what would change; read-only and safe
```

**Do not run `terraform apply` by hand.** After CI passes on a push to `staging`, [cd.yml](.github/workflows/cd.yml) runs `terraform init` and `terraform apply`. A local `plan` is enough to check your change.

If you see a state lock error, you are probably logged into the wrong AWS account. Run `aws sso login --profile sockshop` and try again.

## Typical flows

| I want to... | Steps |
|---|---|
| Use or demo staging | `make up` → open https://sockshop-staging.link → `make down` |
| Try the shop without AWS | `cd deploy/docker-compose` → `docker compose up -d` → http://localhost → `docker compose down` |
| Change the app or Kubernetes manifests | Edit `deploy/kubernetes/manifests/` → `make gen-complete-demo` → commit → push to `staging` → CI, then CD deploys |
| Change AWS infrastructure | Edit `staging/*.tf` → `terraform fmt` + `terraform plan` → commit → push to `staging` → CD runs `apply` |
| Recover a lost or broken server | `make snapshots` → `make restore AZ=b` |
