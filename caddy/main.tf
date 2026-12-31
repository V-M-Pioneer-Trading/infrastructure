provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}

data "terraform_remote_state" "personal" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "personal/terraform.tfstate"
    region = var.aws_region
  }
}

# Backend service ports are read from each stack's state so the Caddyfile routes
# stay in sync with the ports the services actually listen on.
data "terraform_remote_state" "navigation_service" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "navigation-service/terraform.tfstate"
    region = var.aws_region
  }
}

data "terraform_remote_state" "agent_service" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "agent-service/terraform.tfstate"
    region = var.aws_region
  }
}

data "terraform_remote_state" "fleet_service" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "fleet-service/terraform.tfstate"
    region = var.aws_region
  }
}

data "terraform_remote_state" "automation_service" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "automation-service/terraform.tfstate"
    region = var.aws_region
  }
}

# st-gateway has its own stack since meta#58 step A1; its port comes from there.
data "terraform_remote_state" "st_gateway" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "st-gateway/terraform.tfstate"
    region = var.aws_region
  }
}

# meta#479: market-service's port. Apply market-service before this stack.
data "terraform_remote_state" "market_service" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "market-service/terraform.tfstate"
    region = var.aws_region
  }
}

# KMS resource-based matching needs the key ARN, not the alias ARN.
data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

# Lets the host read the shared X-Origin-Verify secret at container-start time,
# same pattern as the DB-password parameters. The Route53 permissions Caddy needs
# for the ACME DNS-01 challenge live on the shared instance role in the personal
# infra repo (shared/main.tf), not here.
data "terraform_remote_state" "auth_service" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "auth-service/terraform.tfstate"
    region = var.aws_region
  }
}

resource "aws_iam_role_policy" "shared_ec2_caddy_ssm_parameters" {
  name = "caddy-ssm-parameters"
  role = data.terraform_remote_state.personal.outputs.ec2_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.origin_verify_param_name}"
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = data.aws_kms_alias.ssm.target_key_arn
      }
    ]
  })
}

locals {
  # meta#58: stnet, the shared bridge every service moves onto. A
  # hand-coordinated literal repeated in every stack whose bootstrap creates
  # it; see auth-service/main.tf's locals comment.
  stnet_subnet  = "172.29.0.0/24"
  stnet_gateway = "172.29.0.1"

  # Built on the host at bootstrap (once, then cached): stock Caddy has no
  # route53 DNS module, so a custom build with xcaddy is required. Building
  # on-host keeps everything in this repo — no separate image repo or registry
  # credentials. A pre-built, digest-pinned GHCR image would be the production
  # -grade alternative if build time or reproducibility ever matters.
  caddy_dockerfile = <<-DOCKERFILE
    FROM caddy:2-builder AS builder
    RUN xcaddy build --with github.com/caddy-dns/route53
    FROM caddy:2
    COPY --from=builder /usr/bin/caddy /usr/bin/caddy
  DOCKERFILE

  caddyfile = templatefile("${path.module}/Caddyfile.tftpl", {
    acme_email      = var.acme_email
    navigation_port = data.terraform_remote_state.navigation_service.outputs.navigation_service_port
    agent_port      = data.terraform_remote_state.agent_service.outputs.agent_service_port
    fleet_port      = data.terraform_remote_state.fleet_service.outputs.fleet_service_port
    automation_port = data.terraform_remote_state.automation_service.outputs.automation_service_port
    gateway_port    = data.terraform_remote_state.st_gateway.outputs.gateway_port
    market_port     = data.terraform_remote_state.market_service.outputs.market_service_port
    auth_port       = data.terraform_remote_state.auth_service.outputs.auth_service_port
  })

  # base64 so the multi-line Caddyfile/Dockerfile survive being carried as
  # single JSON strings in the SSM document without quoting problems.
  caddyfile_b64  = base64encode(local.caddyfile)
  dockerfile_b64 = base64encode(local.caddy_dockerfile)

  caddy_bootstrap_commands = [
    "set -euo pipefail",
    "cloud-init status --wait >/dev/null 2>&1 || true",
    "if ! command -v docker >/dev/null 2>&1; then",
    "  if command -v dnf >/dev/null 2>&1; then",
    "    dnf install -y docker",
    "  elif command -v yum >/dev/null 2>&1; then",
    "    yum install -y docker",
    "  elif command -v apt-get >/dev/null 2>&1; then",
    "    apt-get update -y",
    "    apt-get install -y docker.io",
    "  else",
    "    echo 'Unsupported package manager. Install Docker manually.' >&2",
    "    exit 1",
    "  fi",
    "fi",
    "systemctl enable --now docker",
    # meta#58: stnet is the only network Caddy joins. Idempotent; the last
    # clause covers a race with another stack's bootstrap creating it at the
    # same time.
    "docker network inspect stnet >/dev/null 2>&1 || docker network create --subnet ${local.stnet_subnet} --gateway ${local.stnet_gateway} stnet || docker network inspect stnet >/dev/null",
    "mkdir -p /opt/caddy",
    # The new Caddyfile goes to a candidate file first and replaces the live
    # one only after `caddy validate` accepts it (below). The running caddy
    # bind-mounts /opt/caddy/Caddyfile; `mv` swaps the directory entry, so a
    # rejected file never reaches the running container or its next restart.
    "echo ${local.caddyfile_b64} | base64 -d > /opt/caddy/Caddyfile.new",
    "ORIGIN_VERIFY_SECRET=$(aws ssm get-parameter --region ${var.aws_region} --name ${var.origin_verify_param_name} --with-decryption --query Parameter.Value --output text)",
    # Exported so the validate run below can pass it by name (`-e NAME`),
    # keeping the value off that command line.
    "export ORIGIN_VERIFY_SECRET",
    "if ! docker image inspect caddy-route53:latest >/dev/null 2>&1; then echo ${local.dockerfile_b64} | base64 -d | docker build -t caddy-route53:latest -; fi",
    # Validate before anything is removed (meta#58): a config Caddy rejects
    # ends the run non-zero and leaves the running caddy and the live
    # Caddyfile alone. The Caddyfile's env placeholders need the same env as
    # the real container.
    "if ! docker run --rm --log-opt max-size=10m --log-opt max-file=3 -v /opt/caddy/Caddyfile.new:/etc/caddy/Caddyfile:ro -e AWS_REGION=${var.aws_region} -e CADDY_DOMAIN=${var.backend_domain} -e ORIGIN_VERIFY_SECRET caddy-route53:latest caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >&2; then",
    "  echo 'FATAL: caddy validate rejected the new Caddyfile. The running caddy and /opt/caddy/Caddyfile were left unchanged; the rejected file is /opt/caddy/Caddyfile.new.' >&2",
    "  exit 1",
    "fi",
    "mv -f /opt/caddy/Caddyfile.new /opt/caddy/Caddyfile",
    "docker rm -f caddy >/dev/null 2>&1 || true",
    # meta#58 step S7: on stnet only, not authnet. Caddy reaches every
    # backend by container name on stnet (see Caddyfile.tftpl), so it needs
    # neither a fixed IP nor --add-host any more. 443 is its only publish.
    # The Reset Agent flow carries the account token from the browser
    # through Caddy straight to auth-service by name; no host-network
    # process shares Caddy's network namespace. Named volumes persist
    # issued certs/account keys across container restarts and redeploys, so
    # Caddy loads the stored cert instead of re-issuing (and risking Let's
    # Encrypt rate limits). They do not survive host replacement — a
    # deliberate, rare event — after which Caddy re-issues automatically.
    # Limit 128 MiB (meta#534). Measured 2026-12-31 (one sample at rest, not a peak): 21 MiB.
    "docker run -d --name caddy --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --memory 128m --memory-swap 128m --network stnet -p 443:443 -v /opt/caddy/Caddyfile:/etc/caddy/Caddyfile:ro -v caddy_data:/data -v caddy_config:/config -e AWS_REGION=${var.aws_region} -e CADDY_DOMAIN=${var.backend_domain} -e ORIGIN_VERIFY_SECRET caddy-route53:latest",
    # Health gate (meta#58): `docker run -d` returning 0 only means the
    # container exists. Poll the public route end to end, 30 attempts of up
    # to 2 s plus a 3 s pause (~150 s worst case): TLS on 443, the
    # X-Origin-Verify guard, and Caddy -> st-gateway by name on stnet.
    # --resolve pins the domain to loopback so the probe never leaves the
    # host; -k because the check is about routing, not the certificate. The
    # secret reaches curl on stdin (-H @-), never on its command line, and is
    # never echoed. On a fresh host with no stored certificate the DNS-01
    # issue can outlast this window; the FATAL output then says so in Caddy's
    # logs.
    "CADDY_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 30 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  if printf 'X-Origin-Verify: %s\\n' \"$ORIGIN_VERIFY_SECRET\" | curl -fsk -o /dev/null --max-time 2 --resolve ${var.backend_domain}:443:127.0.0.1 -H @- https://${var.backend_domain}/api/st-gateway/health; then",
    "    CADDY_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$CADDY_HEALTHY\" != yes ]; then",
    "  echo 'FATAL: caddy did not answer GET https://${var.backend_domain}/api/st-gateway/health on 127.0.0.1:443 within ~150s of docker run. Container state, restart count and the last 50 log lines (origin secret redacted) follow.' >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} err={{.State.Error}}' caddy >&2 2>/dev/null || echo 'no such container' >&2",
    # Caddy's error log carries request headers, and its default redaction
    # skips custom ones, so a failed probe can log the X-Origin-Verify value.
    # Every occurrence of the secret is replaced before the lines reach the
    # SSM output: awk reads it from the environment (exported above) and
    # matches it as a literal string, not a pattern.
    "  docker logs --tail 50 caddy 2>&1 | awk 'BEGIN { s = ENVIRON[\"ORIGIN_VERIFY_SECRET\"] } { if (s != \"\") { while ((i = index($0, s)) > 0) { $0 = substr($0, 1, i - 1) \"REDACTED\" substr($0, i + length(s)) } } print }' >&2 || true",
    "  exit 1",
    "fi",
    # The guard must not fail open: the same request without the header has
    # to be refused with 403.
    "UNVERIFIED_STATUS=$(curl -sk -o /dev/null -w '%%{http_code}' --max-time 5 --resolve ${var.backend_domain}:443:127.0.0.1 https://${var.backend_domain}/api/st-gateway/health || true)",
    "if [ \"$UNVERIFIED_STATUS\" != 403 ]; then",
    "  echo \"FATAL: caddy answered GET /api/st-gateway/health without X-Origin-Verify with HTTP $UNVERIFIED_STATUS, not 403: the origin guard is not enforced.\" >&2",
    "  exit 1",
    "fi",
    "echo 'caddy is healthy: /api/st-gateway/health answers through 127.0.0.1:443, and without X-Origin-Verify gets 403.'",
  ]
}

resource "aws_ssm_document" "caddy_bootstrap" {
  name            = "caddy-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Build and run the Caddy edge proxy (TLS + origin auth) on the shared EC2 host."
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "bootstrapCaddy"
        inputs = {
          runCommand = local.caddy_bootstrap_commands
        }
      }
    ]
  })
}

resource "aws_ssm_association" "caddy_bootstrap" {
  name = aws_ssm_document.caddy_bootstrap.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }
}
