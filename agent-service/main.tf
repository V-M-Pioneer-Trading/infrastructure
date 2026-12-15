provider "aws" {
  region = var.aws_region
}

data "terraform_remote_state" "personal" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "personal/terraform.tfstate"
    region = var.aws_region
  }
}

data "aws_instance" "agent_service_host" {
  instance_id = var.ec2_instance_id
}

# st-gateway's container lives in this stack (see the note above the bootstrap
# script), but the credential it presents to auth-service is owned by
# auth-service's stack. Same cross-stack read caddy/main.tf already does for
# the same reason — increment 3 Stage 5 / auth-design.md decision 5.
data "terraform_remote_state" "auth_service" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "auth-service/terraform.tfstate"
    region = var.aws_region
  }
}

# KMS resource-based matching needs the key ARN, not the alias ARN.
data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

resource "random_password" "mysql_root" {
  length  = 24
  special = false
}

resource "random_password" "mysql_app" {
  length  = 24
  special = false
}

resource "aws_ssm_parameter" "mysql_root_password" {
  name  = "agent-service-mysql-root-password"
  type  = "SecureString"
  value = random_password.mysql_root.result
}

resource "aws_ssm_parameter" "mysql_app_password" {
  name  = "agent-service-mysql-password"
  type  = "SecureString"
  value = random_password.mysql_app.result
}

# Lets the shared host's bootstrap script read these SecureString parameters at
# container-start time, mirroring how navigation-service's GHCR PAT used to work.
resource "aws_iam_role_policy" "shared_ec2_agent_service_ssm_parameters" {
  name = "agent-service-ssm-parameters"
  role = data.terraform_remote_state.personal.outputs.ec2_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "ssm:GetParameter"
        Resource = [
          aws_ssm_parameter.mysql_root_password.arn,
          aws_ssm_parameter.mysql_app_password.arn,
        ]
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = data.aws_kms_alias.ssm.target_key_arn
      }
    ]
  })
}

// No dedicated ingress rule here — navigation-service's stack owns a single shared rule
// covering all three backend ports (80/agent, 3001/fleet, 8080/navigation) from CloudFront's
// prefix list, since a separate rule per service exceeded the account's rules-per-security-group
// quota (that quota counts a prefix-list rule by the list's entry count, not as a flat 1).

resource "aws_ebs_volume" "agent_service_mysql_data" {
  availability_zone = data.aws_instance.agent_service_host.availability_zone
  encrypted         = true
  size              = var.agent_service_mysql_data_volume_size_gb
  type              = "gp3"

  tags = {
    Backup = "agent-service-mysql-daily"
  }
}

resource "aws_volume_attachment" "agent_service_mysql_data" {
  device_name = "/dev/xvdg"
  volume_id   = aws_ebs_volume.agent_service_mysql_data.id
  instance_id = var.ec2_instance_id
}

# ============================================================
# Daily EBS snapshots for the MySQL data volume (7-day retention)
# ============================================================

resource "aws_iam_role" "dlm_lifecycle" {
  name = "agent-service-dlm-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Action    = "sts:AssumeRole"
      Effect    = "Allow"
      Principal = { Service = "dlm.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "dlm_lifecycle" {
  role       = aws_iam_role.dlm_lifecycle.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "agent_service_mysql_data" {
  description        = "Daily snapshots for agent-service MySQL EBS data volume"
  execution_role_arn = aws_iam_role.dlm_lifecycle.arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]

    target_tags = {
      Backup = "agent-service-mysql-daily"
    }

    schedule {
      name = "daily-snapshot"

      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["03:00"]
      }

      retain_rule {
        count = 7
      }

      copy_tags = true
    }
  }
}

locals {
  # increment 3 Stage 4 / auth-design.md decision 9 — same fixed-IP plan as
  # auth-service/main.tf and caddy/main.tf; see that comment for the full
  # explanation of why this is a hand-coordinated literal across three
  # independent Terraform stacks rather than a shared variable.
  authnet_subnet     = "172.28.0.0/24"
  authnet_gateway_ip = "172.28.0.10"

  # agent_service_image with its tag stripped, so the SSM document's imageTag parameter can
  # select another tag of the same repository (rollback by sha).
  agent_service_image_repo = try(regex("^([^@]*?)(?::[^:/@]+)?(?:@.+)?$", var.agent_service_image)[0], var.agent_service_image)

  agent_service_bootstrap_commands = [
    "set -euo pipefail",
    "cloud-init status --wait >/dev/null 2>&1 || true",
    "DATA_DEVICE_SYMLINK=\"/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${replace(aws_ebs_volume.agent_service_mysql_data.id, "-", "")}\"",
    "DATA_DEVICE=\"\"",
    "for _ in $(seq 1 30); do",
    "  if [ -e \"$DATA_DEVICE_SYMLINK\" ]; then",
    "    DATA_DEVICE=$(readlink -f \"$DATA_DEVICE_SYMLINK\")",
    "    break",
    "  fi",
    "  if [ -b /dev/xvdg ]; then",
    "    DATA_DEVICE=/dev/xvdg",
    "    break",
    "  fi",
    "  sleep 5",
    "done",
    "[ -n \"$DATA_DEVICE\" ] || { echo 'Data volume device not found.' >&2; exit 1; }",
    "if ! blkid \"$DATA_DEVICE\" >/dev/null 2>&1; then",
    "  mkfs.ext4 -F \"$DATA_DEVICE\"",
    "fi",
    "mkdir -p /data/agent-service-mysql",
    "DATA_UUID=$(blkid -s UUID -o value \"$DATA_DEVICE\")",
    "grep -q \"^UUID=$DATA_UUID /data/agent-service-mysql \" /etc/fstab || echo \"UUID=$DATA_UUID /data/agent-service-mysql ext4 defaults,nofail 0 2\" >> /etc/fstab",
    "mountpoint -q /data/agent-service-mysql || mount /data/agent-service-mysql",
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
    # Same guarded, retrying reader as fleet-service's and auth-service's
    # bootstraps (meta#80 step 5). From meta#80 step 6 the agent-service image
    # refuses to start without AUTH_INTROSPECTION_SECRET, so an unguarded
    # `$(...)` that read back empty (the AWS CLI prints nothing on
    # AccessDenied, and `None` for a parameter that resolves to nothing) would
    # replace a healthy container with a crash-looping one. From meta#80 step 9
    # the same holds for st-gateway, and a crash-looping st-gateway is worse:
    # it is the single egress to SpaceTraders, so every game call from every
    # service answers 502 until it is fixed. The retry covers IAM propagation.
    "read_secure_parameter() {",
    "  _param_name=\"$1\"",
    "  _param_value=\"\"",
    "  _attempt=0",
    "  while [ \"$_attempt\" -lt 12 ]; do",
    "    _attempt=$((_attempt + 1))",
    "    _param_value=$(aws ssm get-parameter --region ${var.aws_region} --name \"$_param_name\" --with-decryption --query Parameter.Value --output text 2>/dev/null || true)",
    "    if [ -n \"$_param_value\" ] && [ \"$_param_value\" != None ]; then",
    "      printf '%s' \"$_param_value\"",
    "      return 0",
    "    fi",
    "    echo \"waiting for SSM parameter $_param_name to read back non-empty (attempt $_attempt/12)\" >&2",
    "    sleep 5",
    "  done",
    "  echo \"FATAL: SSM parameter $_param_name read back empty after ~60s. Refusing to restart agent-service and st-gateway with an empty secret; the running containers are untouched.\" >&2",
    "  return 1",
    "}",
    "MYSQL_ROOT_PASSWORD=$(aws ssm get-parameter --region ${var.aws_region} --name ${aws_ssm_parameter.mysql_root_password.name} --with-decryption --query Parameter.Value --output text)",
    "MYSQL_APP_PASSWORD=$(aws ssm get-parameter --region ${var.aws_region} --name ${aws_ssm_parameter.mysql_app_password.name} --with-decryption --query Parameter.Value --output text)",
    # st-gateway's half of the auth-service shared secret (decision 5). The
    # parameter belongs to auth-service's stack; the shared EC2 role is already
    # granted GetParameter on it there, so no extra IAM is needed here — only
    # the name, read from that stack's output.
    "AUTH_SERVICE_SHARED_SECRET=$(aws ssm get-parameter --region ${var.aws_region} --name ${data.terraform_remote_state.auth_service.outputs.auth_service_shared_secret_parameter_name} --with-decryption --query Parameter.Value --output text)",
    # The caller secret for auth-service's introspection route, given to BOTH
    # containers this stack runs: agent-service (meta#80 step 6) and
    # st-gateway (step 9). One value, one read. The parameter and its
    # GetParameter grant belong to auth-service's stack (step 3); only the
    # name is read here. Read BEFORE the first `docker rm -f` below (MySQL's,
    # which precedes st-gateway's and agent-service's), so a failed read
    # aborts with MySQL, st-gateway and agent-service all still running.
    "AUTH_INTROSPECTION_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_introspection_secret_parameter_name}) || exit 1",
    "[ -n \"$AUTH_INTROSPECTION_SECRET\" ] || { echo 'FATAL: AUTH_INTROSPECTION_SECRET is empty.' >&2; exit 1; }",
    "docker rm -f agent-service-mysql >/dev/null 2>&1 || true",
    # Pinned to the current major (9) rather than :latest — an unpinned tag would
    # silently pull the next MySQL major on the next host rebuild, risking an
    # incompatible on-disk data format against the retained EBS volume. Pinned to
    # the running major, not below it: MySQL refuses to start on a data dir from a
    # newer major, so a downgrade (e.g. to 8.4) would break the DB on redeploy.
    # The `mysql:9` tag tracks the latest 9.x; in-place minor upgrades are safe.
    "docker run -d --name agent-service-mysql --restart unless-stopped --network host -v /data/agent-service-mysql:/var/lib/mysql -e MYSQL_ROOT_PASSWORD=\"$MYSQL_ROOT_PASSWORD\" -e MYSQL_DATABASE=vnm-agent-db -e MYSQL_USER=user -e MYSQL_PASSWORD=\"$MYSQL_APP_PASSWORD\" mysql:9",
    "for _ in $(seq 1 30); do docker exec agent-service-mysql mysqladmin ping -h localhost -u root -p\"$MYSQL_ROOT_PASSWORD\" >/dev/null 2>&1 && break; sleep 5; done",
    # Idempotent: see auth-service/main.tf's identical line — whichever of
    # the three authnet stacks' bootstraps runs first actually creates it.
    "docker network inspect authnet >/dev/null 2>&1 || docker network create --subnet ${local.authnet_subnet} authnet",
    "docker pull ${var.gateway_image}",
    # Stop st-gateway before replacing it, so SIGTERM runs its graceful shutdown
    # (answer Connection: close, stop accepting, finish in-flight calls for up to
    # 8 s, exit 0; exit 1 if the 8 s bound dropped some) instead of `docker rm -f`
    # SIGKILLing it mid-request. -t 9 is the SIGKILL backstop and sits above the
    # gateway's 8 s bound, so a forced close can finish and log first. Costs up to
    # 8 s of extra downtime per deploy while in-flight game calls drain; a quiet
    # gateway stops in well under a second. `|| true`: no container yet (first
    # deploy), or already stopped.
    "docker stop -t 9 st-gateway >/dev/null 2>&1 || true",
    # The stopped container's exit code (0 clean drain, 1 bound hit, 137 SIGKILLed)
    # and last log lines, which `docker rm -f` would otherwise discard.
    "echo \"st-gateway stopped: exit=$(docker inspect -f '{{.State.ExitCode}}' st-gateway 2>/dev/null)\"",
    "docker logs --tail 3 st-gateway 2>&1 || true",
    "docker rm -f st-gateway >/dev/null 2>&1 || true",
    # authnet, not host — decision 9. Still publishes on 127.0.0.1 so
    # agent-service, navigation-service, fleet-service and automation-service
    # (all staying on --network host) keep reaching it at the exact same
    # http://localhost:${var.gateway_port} they already use — no changes
    # needed in any of those four services. auth-service and Caddy, both also
    # on authnet, reach it via bridge DNS (http://st-gateway:${var.gateway_port})
    # instead.
    # AUTH_SERVICE_SHARED_SECRET is required at startup by st-gateway's
    # config.ts — it refuses to boot without it rather than running with
    # authentication silently off. Token verification is auth-service's (decision
    # 21, meta#80): st-gateway verifies tokens through auth-service's
    # introspection route and refuses to start without AUTH_INTROSPECTION_URL and
    # AUTH_INTROSPECTION_SECRET; it holds no Clerk verification key.
    # AUTH_INTROSPECTION_URL is the FULL endpoint URL, used verbatim, and is
    # deliberately NOT the remote-state output auth_introspection_url: that
    # value (http://localhost:<port>/auth/v1/introspect) is the host loopback
    # the four --network host services use, and localhost inside this
    # authnet container is the container itself. st-gateway builds it from
    # the same auth_service_port output with bridge DNS instead; auth-service
    # listens on that port inside its container and serves the introspection
    # route on the same listener as the vault route. auth-service is reached
    # by bridge DNS: both containers are on authnet, so st-gateway addresses
    # it by container name — the same idiom st-gateway's own AUTH_SERVICE_URL
    # already uses, and unaffected by meta#80 step 3, which additionally
    # publishes auth-service on 127.0.0.1 for the four --network host
    # services. Bridge members use bridge DNS; host-network services use
    # loopback. Neither needs the other's address.
    "docker run -d --name st-gateway --restart unless-stopped --network authnet --ip ${local.authnet_gateway_ip} -p 127.0.0.1:${var.gateway_port}:${var.gateway_port} -e PORT=${var.gateway_port} -e SPACETRADERS_BASE_URL=https://api.spacetraders.io/v2 -e AUTH_SERVICE_URL=http://auth-service:${data.terraform_remote_state.auth_service.outputs.auth_service_port} -e AUTH_SERVICE_SHARED_SECRET=\"$AUTH_SERVICE_SHARED_SECRET\" -e AUTH_INTROSPECTION_URL=http://auth-service:${data.terraform_remote_state.auth_service.outputs.auth_service_port}/auth/v1/introspect -e AUTH_INTROSPECTION_SECRET=\"$AUTH_INTROSPECTION_SECRET\" ${var.gateway_image}",
    # Same /health poll as agent-service's below, for the same reason:
    # `docker run -d` returning 0 only means the container was created, and a
    # crash-looping container reports State.Running=true for most of its
    # restart loop. From meta#80 step 9 a missing or bad AUTH_INTROSPECTION_*
    # value makes st-gateway exit at startup, and with st-gateway down every
    # game call answers 502. Fail the SSM command here, before agent-service
    # is replaced (MySQL, which it depends on, was already restarted above),
    # rather than report Success.
    "GATEWAY_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 30 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  if curl -fs -o /dev/null --max-time 2 http://127.0.0.1:${var.gateway_port}/health; then",
    "    GATEWAY_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$GATEWAY_HEALTHY\" != yes ]; then",
    "  echo 'FATAL: st-gateway did not answer GET /health on 127.0.0.1:${var.gateway_port} within ~90s of docker run. Every game call is failing with 502. Container state, restart count and the last 50 log lines follow.' >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} err={{.State.Error}}' st-gateway >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 st-gateway >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"st-gateway is running on port ${var.gateway_port}.\"",
    # Image digest before and after the pull, as in fleet-service's and
    # auth-service's bootstraps: the tag is `:latest`, so the SSM command
    # output is what says whether this run changed the image.
    # Rollback by sha: the document's optional imageTag parameter (default
    # `latest`, which is what CI and the association send) picks the tag of
    # THIS service's own image only. The SSM allowedPattern already limits it
    # to `latest` or sha-<40 hex>; the case below re-checks after substitution
    # so a malformed value can never reach docker. With `latest` the image
    # reference is exactly var.agent_service_image, as before.
    "IMAGE_TAG='{{ imageTag }}'",
    "case \"$IMAGE_TAG\" in latest|sha-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) echo 'FATAL: imageTag must be latest or sha-<40 hex>.' >&2; exit 1 ;; esac",
    "if [ \"$IMAGE_TAG\" = latest ]; then IMAGE_REF='${var.agent_service_image}'; else IMAGE_REF='${local.agent_service_image_repo}':\"$IMAGE_TAG\"; fi",
    "echo \"agent-service image: $IMAGE_REF\"",
    "if [ \"$IMAGE_TAG\" != latest ]; then",
    "  echo 'NOTE: pinned to '\"$IMAGE_TAG\"'; the container is replaced regardless of the digest comparison below.'",
    "fi",
    "IMAGE_DIGEST_BEFORE=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"agent-service image digest before pull: $IMAGE_DIGEST_BEFORE\"",
    "docker pull \"$IMAGE_REF\"",
    "IMAGE_DIGEST_AFTER=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"agent-service image digest after pull:  $IMAGE_DIGEST_AFTER\"",
    "docker rm -f agent-service >/dev/null 2>&1 || true",
    # Token verification is auth-service's (decision 21, meta#80); this service
    # holds no Clerk verification key.
    # AUTH_INTROSPECTION_URL is the FULL endpoint URL, used verbatim.
    #
    # Memory guard (agent-service#38, meta#103). The shared host is a t4g.small
    # (2 GiB) that also runs MySQL, st-gateway and the other services, and a
    # Node server whose client pipelines requests without reading the answers
    # grows its heap to 1-2 GiB. --memory 512m caps the container (the kernel
    # OOM-kills it and --restart unless-stopped restarts it, instead of starving
    # the neighbours); --memory-swap equal to it forbids swap. Node 24 already
    # reads the cgroup limit, so under 512m its heap defaults to about 259 MiB;
    # NODE_OPTIONS raises that to 384 MiB explicitly. The remaining ~128 MiB is
    # for code, native memory, Buffers and the mysql2 pool (the young generation
    # is only about 3 MiB). The Go image ignores NODE_OPTIONS.
    "docker run -d --name agent-service --restart unless-stopped --network host --memory 512m --memory-swap 512m -e NODE_OPTIONS=--max-old-space-size=384 -e MYSQL_HOST=localhost -e MYSQL_PORT=3306 -e MYSQL_USER=user -e MYSQL_PASSWORD=\"$MYSQL_APP_PASSWORD\" -e MYSQL_DATABASE=vnm-agent-db -e CORS_ALLOWED_ORIGIN=${var.cors_allowed_origin} -e ST_GATEWAY_URL=http://localhost:${var.gateway_port} -e AUTH_INTROSPECTION_URL=${data.terraform_remote_state.auth_service.outputs.auth_introspection_url} -e AUTH_INTROSPECTION_SECRET=\"$AUTH_INTROSPECTION_SECRET\" \"$IMAGE_REF\"",
    # `docker run -d` returning 0 only means the container was created. From
    # meta#80 step 6 the image refuses to start on a missing or bad
    # AUTH_INTROSPECTION_* value, and it reads them before waiting for MySQL.
    # With --restart unless-stopped such a container is restarted over and
    # over, and Docker reports State.Running=true for most of that loop, so
    # a running check passes a crash-looping container. Poll /health
    # instead: it answers only once the server is listening, which is after
    # the MySQL wait (up to 30 s), hence ~90 s here. Then a non-zero exit so
    # the SSM command is reported as Failed rather than Success. Same check
    # as fleet-service's and auth-service's bootstraps.
    "AGENT_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 30 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  if curl -fs -o /dev/null --max-time 2 http://127.0.0.1:${var.agent_service_port}/health; then",
    "    AGENT_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$AGENT_HEALTHY\" != yes ]; then",
    "  echo 'FATAL: agent-service did not answer GET /health on 127.0.0.1:${var.agent_service_port} within ~90s of docker run. Container state, restart count and the last 50 log lines follow.' >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} err={{.State.Error}}' agent-service >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 agent-service >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"agent-service is running on port ${var.agent_service_port}.\"",
  ]
}

resource "aws_ssm_document" "agent_service_bootstrap" {
  name            = "agent-service-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install Docker and run agent-service, its MySQL container and st-gateway on the shared EC2 host."
    # SSM rejects any bare `{{ word }}` that is not a declared parameter (e.g.
    # `{{end}}`, `{{else}}`); docker --format templates in the script must contain
    # a dot or a space. `terraform plan` cannot catch this, only apply fails.
    parameters = {
      imageTag = {
        type           = "String"
        description    = "Tag of the agent-service image to run: latest (default) or sha-<40 hex git sha> to roll back. Only this service's own image; sidecars are unchanged."
        default        = "latest"
        allowedPattern = "^(latest|sha-[0-9a-f]{40})$"
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "bootstrapAgentService"
        inputs = {
          # SSM's default execution timeout is 3600 s, so a hung bootstrap would
          # outlive CI, which stops waiting after 90 polls x 10 s (about 15 min),
          # and could overlap the next deploy. A string, here in `inputs`;
          # another place or type is ignored and the default stays.
          timeoutSeconds = "900"
          runCommand     = local.agent_service_bootstrap_commands
        }
      }
    ]
  })
}

resource "aws_ssm_association" "agent_service_bootstrap" {
  name = aws_ssm_document.agent_service_bootstrap.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }

  depends_on = [aws_volume_attachment.agent_service_mysql_data]
}
