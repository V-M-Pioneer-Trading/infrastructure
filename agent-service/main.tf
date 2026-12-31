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

# auth-service owns the introspection endpoint URL and the name of the SSM
# parameter holding the caller secret agent-service presents (meta#80 step 3).
# Read, not redeclared; the shared EC2 role's GetParameter grant lives there.
data "terraform_remote_state" "auth_service" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "auth-service/terraform.tfstate"
    region = var.aws_region
  }
}

# meta#58 step S4: st-gateway's port, from the stack that owns st-gateway.
# Apply st-gateway before agent-service.
data "terraform_remote_state" "st_gateway" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "st-gateway/terraform.tfstate"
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
  # meta#58: stnet, the shared bridge every service moves onto. A
  # hand-coordinated literal repeated in every stack whose bootstrap creates
  # it; see auth-service/main.tf's locals comment.
  stnet_subnet  = "172.29.0.0/24"
  stnet_gateway = "172.29.0.1"
  # automation-service's port: a literal, because automation-service reads
  # this stack's state (see automation-service/main.tf), so reading its
  # state back here would make the two stacks depend on each other.
  automation_service_port = 3003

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
    # replace a healthy container with a crash-looping one. The retry covers
    # IAM propagation.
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
    "  echo \"FATAL: SSM parameter $_param_name read back empty after ~60s. Refusing to restart agent-service with an empty secret; the running containers are untouched.\" >&2",
    "  return 1",
    "}",
    "MYSQL_ROOT_PASSWORD=$(aws ssm get-parameter --region ${var.aws_region} --name ${aws_ssm_parameter.mysql_root_password.name} --with-decryption --query Parameter.Value --output text)",
    "MYSQL_APP_PASSWORD=$(aws ssm get-parameter --region ${var.aws_region} --name ${aws_ssm_parameter.mysql_app_password.name} --with-decryption --query Parameter.Value --output text)",
    # The caller secret for auth-service's introspection route (meta#80 step
    # 6). The parameter and its GetParameter grant belong to auth-service's
    # stack (step 3); only the name is read here. Read BEFORE the first
    # `docker rm -f` below (MySQL's, which precedes agent-service's), so a
    # failed read aborts with MySQL and agent-service still running.
    # st-gateway left this document in meta#58 step A2: it has its own stack
    # (st-gateway/), which also reads the vault secret this one used to.
    "AUTH_INTROSPECTION_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_introspection_secret_parameter_name}) || exit 1",
    "[ -n \"$AUTH_INTROSPECTION_SECRET\" ] || { echo 'FATAL: AUTH_INTROSPECTION_SECRET is empty.' >&2; exit 1; }",
    # Exported so docker takes each secret by name (`-e NAME`), keeping the
    # value off its command line and out of the host's process list (meta#499).
    "export MYSQL_ROOT_PASSWORD MYSQL_PASSWORD=\"$MYSQL_APP_PASSWORD\" AUTH_INTROSPECTION_SECRET",
    # Data safety (meta#58 crit 10): a graceful stop first, so MySQL flushes
    # and shuts InnoDB down cleanly instead of `rm -f` SIGKILLing it. 60 s is
    # above MySQL's own shutdown time on this small database; `|| true`: no
    # container yet, or already stopped.
    # meta#58: stnet must exist before MySQL is removed, so a failed create
    # leaves MySQL running. Idempotent; the last clause covers a race with
    # another stack's bootstrap creating it at the same time.
    "docker network inspect stnet >/dev/null 2>&1 || docker network create --subnet ${local.stnet_subnet} --gateway ${local.stnet_gateway} stnet || docker network inspect stnet >/dev/null",
    "docker stop -t 60 agent-service-mysql >/dev/null 2>&1 || true",
    "docker rm -f agent-service-mysql >/dev/null 2>&1 || true",
    # Pinned to the current major (9) rather than :latest — an unpinned tag would
    # silently pull the next MySQL major on the next host rebuild, risking an
    # incompatible on-disk data format against the retained EBS volume. Pinned to
    # the running major, not below it: MySQL refuses to start on a data dir from a
    # newer major, so a downgrade (e.g. to 8.4) would break the DB on redeploy.
    # The `mysql:9` tag tracks the latest 9.x; in-place minor upgrades are safe.
    #
    # meta#58 step S4: on stnet, not --network host, and nothing published:
    # agent-service is its only client and reaches it as
    # agent-service-mysql:3306. The volume and image are unchanged. The wait
    # below runs inside the container (docker exec), so it needs no network.
    #
    # Memory (meta#479): mysqld held ~480 MiB of the 2 GiB host for about 2 MB
    # of data. The two server options after the image name cut that; measured
    # on an idle mysql:9 with a small table: 514 MiB by default, 203 MiB with
    # performance_schema off, 145 MiB with the log buffer at 4M as well.
    # performance_schema is MySQL's built-in instrumentation, which
    # agent-service never queries. innodb_log_buffer_size (default 64M) only
    # holds redo not yet flushed, and agent-service's writes are small (a few
    # ships and contracts); a larger transaction only flushes earlier.
    # Limit 512 MiB (meta#534). Measured 2026-12-31 (one sample at rest, not a peak): 175 MiB.
    # InnoDB buffer pool is at its 128 MiB default, so only a runaway reaches it;
    # an OOM kill restarts the container and InnoDB recovers from its redo log.
    # --oom-score-adj -500: when the whole host runs out, the kernel takes a
    # database last.
    "docker run -d --name agent-service-mysql --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --memory 512m --memory-swap 512m --oom-score-adj -500 --network stnet -v /data/agent-service-mysql:/var/lib/mysql -e MYSQL_ROOT_PASSWORD -e MYSQL_DATABASE=vnm-agent-db -e MYSQL_USER=user -e MYSQL_PASSWORD mysql:9 --performance-schema=OFF --innodb-log-buffer-size=4M",
    # The wait fails the run (meta#58 crit 10) instead of falling through to an
    # agent-service that cannot reach its database: ~150 s, then a FATAL line,
    # container state and the last log lines, and a non-zero exit.
    # No password: `mysqladmin ping` exits 0 as soon as the server answers,
    # even with "Access denied", and -p would put it on a command line.
    "MYSQL_READY=no",
    "for _ in $(seq 1 30); do",
    "  if docker exec agent-service-mysql mysqladmin ping -h localhost -u root >/dev/null 2>&1; then",
    "    MYSQL_READY=yes",
    "    break",
    "  fi",
    "  sleep 5",
    "done",
    "if [ \"$MYSQL_READY\" != yes ]; then",
    "  echo 'FATAL: agent-service-mysql did not answer mysqladmin ping within ~150s of docker run. agent-service was not replaced. Container state, restart count and the last 50 log lines follow.' >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} err={{.State.Error}}' agent-service-mysql >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 agent-service-mysql >&2 2>&1 || true",
    "  exit 1",
    "fi",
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
    #
    # meta#58: on stnet, not --network host. MySQL, st-gateway, auth-service
    # and automation-service are reached by container name on stnet.
    # AUTOMATION_SERVICE_URL is set explicitly: its code default
    # (http://localhost:3003, agent-service src/config.ts) would be this
    # container's own loopback on a bridge, and the hand-trade check would
    # then fail on every call.
    # No host publish (step E4): every caller (Caddy, fleet-service,
    # automation-service) is a container on stnet and uses
    # http://agent-service:${var.agent_service_port}.
    # meta#570: MONGODB_SRV_HOST is the Atlas host; the service signs in there as
    # the host's AWS role. No AWS_* variable may ever be set here, or the MongoDB
    # driver prefers it over that role.
    # meta#534: limit 512 MiB as above. Measured 2026-12-31 (one sample at rest, not a peak): 70 MiB.
    "docker run -d --name agent-service --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network stnet --memory 512m --memory-swap 512m -e NODE_OPTIONS=--max-old-space-size=384 -e MYSQL_HOST=agent-service-mysql -e MYSQL_PORT=3306 -e MYSQL_USER=user -e MYSQL_PASSWORD -e MYSQL_DATABASE=vnm-agent-db -e MONGODB_SRV_HOST='${var.mongodb_srv_host}' -e CORS_ALLOWED_ORIGIN=${var.cors_allowed_origin} -e ST_GATEWAY_URL=http://st-gateway:${data.terraform_remote_state.st_gateway.outputs.gateway_port} -e AUTOMATION_SERVICE_URL=http://automation-service:${local.automation_service_port}/api/automation/v1 -e AUTH_INTROSPECTION_URL=${data.terraform_remote_state.auth_service.outputs.auth_stnet_introspection_url} -e AUTH_INTROSPECTION_SECRET \"$IMAGE_REF\"",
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
    #
    # meta#58: the poll goes to the container's stnet IP from the host, the
    # path its bridge callers use. The IP is re-read on every attempt, because
    # it is empty while the container restarts. The template uses `index`
    # without `with`/`end`: SSM rejects a bare `{{end}}` (see the document
    # below), and `|| true` keeps a missing network from tripping `set -e`
    # inside the assignment.
    "AGENT_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 30 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  STNET_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks \"stnet\").IPAddress}}' agent-service 2>/dev/null || true)",
    "  if [ -n \"$STNET_IP\" ] && curl -fs -o /dev/null --max-time 2 \"http://$STNET_IP:${var.agent_service_port}/health\"; then",
    "    AGENT_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$AGENT_HEALTHY\" != yes ]; then",
    "  echo \"FATAL: agent-service did not answer GET /health on its stnet IP ($${STNET_IP:-none}):${var.agent_service_port} within ~90s of docker run. Container state, restart count and the last 50 log lines follow.\" >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} err={{.State.Error}}' agent-service >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 agent-service >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"agent-service is healthy on stnet ($STNET_IP); no host publish.\"",
  ]
}

resource "aws_ssm_document" "agent_service_bootstrap" {
  name            = "agent-service-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install Docker and run agent-service and its MySQL container on the shared EC2 host."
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
