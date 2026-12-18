# hadron-host-aws (OpenTofu)

Stands up a single Hadron host on AWS EC2: one Debian 13 instance that
runs `hadron-server` and `hadron-portal` as Docker containers, with the
database on an RDS PostgreSQL instance you already have. The host runs
no database, cache or message bus of its own (unlike
[`tofu/hadron-host`](../hadron-host/README.md) on Hetzner).

## What it creates

- `aws_security_group.host` — SSH (22) from `ssh_cidrs` only (required,
  no open default); HTTP/HTTPS (80/443) from `web_cidrs` (default
  `0.0.0.0/0`); all egress
- `aws_instance.host` — `m7i.large`, latest official Debian 13 (trixie)
  amd64 AMI unless `ami` is set, public IP, 50 GiB encrypted gp3 root
  volume, IMDSv2 only, termination protection on, optional
  `iam_instance_profile`, cloud-init from `cloud-init.yaml`
- `aws_eip.host` + `aws_eip_association.host` — a fixed public address
- `aws_vpc_security_group_ingress_rule.rds` — only when
  `rds_security_group_id` is set: one rule on the RDS security group
  allowing 5432 from the host's security group (description = `name`).
  Nothing else of the RDS is read or changed.
- `cloudflare_record.host[*]` — only when `cloudflare_zone_id` is set: A
  records for `portal_hostname` and `api_hostname` pointing at the
  Elastic IP, proxied by default

It never creates a VPC, subnet, internet gateway, key pair, IAM role or
RDS instance.

Cloud-init (first boot only) sets the hostname, hardens sshd (no root
login, no passwords), adds a 4 GiB `/swapfile` with `vm.swappiness=10`,
upgrades packages and enables unattended upgrades, turns on ufw (deny
incoming except 22/80/443), installs Docker CE from download.docker.com
with json-file log rotation (20m x 5), adds `admin` to the `docker`
group, installs git, and reboots once if the upgrade asked for it.

## Prerequisites

- **An existing VPC and a PUBLIC subnet in it.** The subnet's route
  table must route `0.0.0.0/0` to an internet gateway. Gotcha: launched
  into a private subnet (no internet-gateway route, or only a NAT
  route), the instance still gets a public IP and an Elastic IP, but SSH
  and HTTP to that address time out, and without NAT the host cannot
  reach the internet either, so cloud-init's package installs fail.
  Check before applying:

  ```bash
  aws ec2 describe-route-tables \
    --filters Name=association.subnet-id,Values=subnet-0123456789abcdef0 \
    --query 'RouteTables[].Routes[?DestinationCidrBlock==`0.0.0.0/0`].GatewayId'
  # expect igw-...; an empty answer means the subnet uses the VPC's main
  # route table, so check that one.
  ```

- **An EC2 key pair** in the region (`key_name`). Debian's default user
  is `admin`; root login is disabled.
- **Optional: the RDS security group** (`rds_security_group_id`), in the
  same VPC. The RDS must be reachable from the subnet (same VPC).
- **Optional: Cloudflare** — a zone ID and an API token with
  Zone:DNS:Edit. Without `cloudflare_zone_id` no token is needed: the
  provider is still configured (OpenTofu configures every declared
  provider), but with a placeholder token that is never used, because no
  Cloudflare resource exists. Setting the zone without a token fails
  the plan with a precondition error.
- **Optional: an IAM instance profile** (`iam_instance_profile`) if the
  host pulls images from ECR. Attach a role with the managed policy
  `AmazonEC2ContainerRegistryReadOnly` (or an equivalent scoped to your
  repositories); the host then logs in with
  `aws ecr get-login-password | docker login --username AWS --password-stdin <registry>`
  and holds no long-lived AWS keys.

## Usage

```bash
cd tofu/hadron-host-aws
cp terraform.tfvars.example terraform.tfvars   # edit

# AWS credentials from your usual environment (AWS_PROFILE, SSO, ...).
# Only with cloudflare_zone_id:
export TF_VAR_cloudflare_api_token=...

tofu init
tofu plan
tofu apply
```

State is local and gitignored (`*.tfvars` and `*.tfstate` too). Move to
a remote backend if more people start applying.

`ami` and `user_data` are in `ignore_changes`: a newly published Debian
AMI or an edit to `cloud-init.yaml` does not replace or stop the running
host (cloud-init only runs on first boot anyway). To rebuild on purpose,
set `disable_api_termination = false`, apply, then
`tofu apply -replace=aws_instance.host`. The same applies before
`tofu destroy`.

To serve the web ports only to Cloudflare when proxied, set `web_cidrs`
to Cloudflare's IPv4 ranges (https://www.cloudflare.com/ips-v4).

## After apply

Cloud-init needs a few minutes (and possibly one reboot). Then
`ssh admin@<public_ip>` (the `ssh_command` output) and check
`cloud-init status --long`.

### 1. Database and roles on RDS

hadron-server uses two roles: an **owner** that owns every table and
runs migrations, and a **serve** role (`hadron_app`) the server runs as.
Connected as the RDS master user (for example from the host:
`docker run --rm -it postgres:17 psql "host=<rds-endpoint> user=<master> dbname=postgres sslmode=require"`):

```sql
CREATE ROLE hadron_owner LOGIN PASSWORD '...';
CREATE ROLE hadron_app   LOGIN PASSWORD '...';
GRANT hadron_owner TO CURRENT_USER;   -- RDS: the master must be a member to create a DB owned by it
CREATE DATABASE hadron OWNER hadron_owner;
\c hadron
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS citext;
```

Then run hadron-server's `prisma/runtime-role.sql` **as the owner role,
never as the master/superuser**: its default privileges attach to
whichever role runs it, and the owner must stay the only creator of
tables. It grants the serve role its rights; it does not create the
role (and refuses a serve role that is the runner, a superuser, or a
member of the owner). The serve role defaults to `hadron_app`
(`-v serve_role=...` to name another).

```bash
psql "host=<rds-endpoint> user=hadron_owner dbname=hadron sslmode=require" \
  -v ON_ERROR_STOP=1 -f prisma/runtime-role.sql
```

Run before the first `migrate deploy`, its default privileges also
grant the serve role DML on `_prisma_migrations` when migrate creates
that table; the server image's boot revokes it again after migrating,
and re-running the file after the first boot is harmless.

The server container gets the owner's URL as `MIGRATE_DATABASE_URL` (used
only for migrations at boot) and the serve role's URL as `DATABASE_URL`.
See hadron-server's CLAUDE.md for the boot sequence.

### 2. Images

Build the images on a machine with **at least 8 GB of free RAM**, not
on this host: the portal build reserves a 4 GiB Node heap. The portal
bakes in the server's public URL at build time:

```bash
# hadron-portal checkout
docker build -f Dockerfile.own-server \
  --build-arg PUBLIC_SERVER_URL=https://api.example.com \
  -t hadron-portal .

# hadron-server checkout
docker build -t hadron-server .
```

Push them to a registry the host can pull from (ECR with the instance
profile above, or any other), or `docker save | ssh admin@<ip> docker load`.

### 3. Run the containers

Run `hadron-server`, `hadron-portal` and a reverse proxy (TLS, routing
by `portal_hostname` / `api_hostname`) with Docker on the host. **Ports
Docker publishes bypass ufw** (Docker inserts its own iptables rules
ahead of ufw's), so the EC2 security group is the outer gate: publish
only the reverse proxy's 80 and 443, and keep the server and portal on
an internal Docker network (or publish them on `127.0.0.1` only).
