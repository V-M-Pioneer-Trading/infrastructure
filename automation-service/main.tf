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

# auth-service publishes the introspection endpoint URL and the name of the
# SSM parameter holding the caller secret (meta#80 step 3); from meta#59
# (decision 22) also the M2M token URL and the name of this caller's own
# secret parameter. Read, not
# redeclared: the shared EC2 role is already allowed GetParameter on that
# parameter by auth-service's own policy, so this stack needs no IAM for it.
data "terraform_remote_state" "auth_service" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "auth-service/terraform.tfstate"
    region = var.aws_region
  }
}

data "aws_caller_identity" "current" {}

# automation-service#47: where anomalies are paged (a Telegram Bot API
# sendMessage URL, the bot token in its path). OPTIONAL, and created by hand,
# never by Terraform: anyone holding the URL controls the bot, and a
# Terraform-managed value would sit in state. The bootstrap reads it on the host when it exists; without it,
# anomalies are still recorded and served from /anomalies/digest.
locals {
  anomaly_webhook_url_parameter_name = "automation-service-anomaly-webhook-url"
}

# KMS resource-based matching needs the key ARN, not the alias ARN.
data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

resource "random_password" "postgres" {
  length  = 24
  special = false
}

resource "aws_ssm_parameter" "postgres_password" {
  name  = "automation-service-postgres-password"
  type  = "SecureString"
  value = random_password.postgres.result
}

# Lets the shared host's bootstrap script read this SecureString parameter at
# container-start time, mirroring agent-service's MySQL password pattern.
resource "aws_iam_role_policy" "shared_ec2_automation_service_ssm_parameters" {
  name = "automation-service-ssm-parameters"
  role = data.terraform_remote_state.personal.outputs.ec2_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "ssm:GetParameter"
        Resource = [
          aws_ssm_parameter.postgres_password.arn,
          # Not a resource in this stack (see the local), so the ARN is built.
          # Granting a read on a parameter that does not exist yet is harmless.
          "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${local.anomaly_webhook_url_parameter_name}",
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

# No dedicated ingress rule here — navigation-service's stack owns a single shared rule
# spanning ports 80-8080 (agent/fleet/navigation), and automation-service's port 3003
# already falls inside that range, so no new rule (and no further rules-per-security-group
# quota spend) is needed.

resource "aws_ebs_volume" "automation_service_postgres_data" {
  availability_zone = data.aws_instance.automation_service_host.availability_zone
  encrypted         = true
  size              = var.automation_service_postgres_data_volume_size_gb
  type              = "gp3"

  tags = {
    Backup = "automation-service-postgres-daily"
  }
}

data "aws_instance" "automation_service_host" {
  instance_id = var.ec2_instance_id
}

resource "aws_volume_attachment" "automation_service_postgres_data" {
  device_name = "/dev/xvdh"
  volume_id   = aws_ebs_volume.automation_service_postgres_data.id
  instance_id = var.ec2_instance_id
}

# ============================================================
# Daily EBS snapshots for the Postgres data volume (7-day retention)
# ============================================================

resource "aws_iam_role" "dlm_lifecycle" {
  name = "automation-service-dlm-role"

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

resource "aws_dlm_lifecycle_policy" "automation_service_postgres_data" {
  description        = "Daily snapshots for automation-service Postgres EBS data volume"
  execution_role_arn = aws_iam_role.dlm_lifecycle.arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]

    target_tags = {
      Backup = "automation-service-postgres-daily"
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

  # automation_service_image with its tag stripped, so the SSM document's imageTag parameter
  # can select another tag of the same repository (deploy or roll back by sha).
  automation_service_image_repo = try(regex("^([^@]*?)(?::[^:/@]+)?(?:@.+)?$", var.automation_service_image)[0], var.automation_service_image)

  automation_service_bootstrap_commands = [
    "set -euo pipefail",
    # Pin by sha (meta#89): the document's optional imageTag parameter
    # (default `latest`, which is what the association sends) picks the tag
    # of the automation-service image. CI sends the sha its run built; a
    # manual send-command with an older sha rolls back (the script also
    # stops and recreates the Postgres container). Same parameter, pattern
    # and script as fleet-service's bootstrap. The SSM allowedPattern already
    # limits it to `latest` or sha-<40 hex>; the case below re-checks after
    # substitution, first thing, so a malformed value is rejected before any
    # docker, device or mkfs work. With `latest` the image reference is
    # exactly var.automation_service_image, as before.
    "IMAGE_TAG='{{ imageTag }}'",
    "case \"$IMAGE_TAG\" in latest|sha-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) echo 'FATAL: imageTag must be latest or sha-<40 hex>.' >&2; exit 1 ;; esac",
    "if [ \"$IMAGE_TAG\" = latest ]; then IMAGE_REF='${var.automation_service_image}'; else IMAGE_REF='${local.automation_service_image_repo}':\"$IMAGE_TAG\"; fi",
    "echo \"automation-service image: $IMAGE_REF\"",
    "if [ \"$IMAGE_TAG\" != latest ]; then",
    "  echo 'NOTE: pinned to '\"$IMAGE_TAG\"'; the container is replaced.'",
    "fi",
    "cloud-init status --wait >/dev/null 2>&1 || true",
    "DATA_DEVICE_SYMLINK=\"/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${replace(aws_ebs_volume.automation_service_postgres_data.id, "-", "")}\"",
    "DATA_DEVICE=\"\"",
    "for _ in $(seq 1 30); do",
    "  if [ -e \"$DATA_DEVICE_SYMLINK\" ]; then",
    "    DATA_DEVICE=$(readlink -f \"$DATA_DEVICE_SYMLINK\")",
    "    break",
    "  fi",
    "  if [ -b /dev/xvdh ]; then",
    "    DATA_DEVICE=/dev/xvdh",
    "    break",
    "  fi",
    "  sleep 5",
    "done",
    "[ -n \"$DATA_DEVICE\" ] || { echo 'Data volume device not found.' >&2; exit 1; }",
    "if ! blkid \"$DATA_DEVICE\" >/dev/null 2>&1; then",
    "  mkfs.ext4 -F \"$DATA_DEVICE\"",
    "fi",
    "mkdir -p /data/automation-service-postgres",
    "DATA_UUID=$(blkid -s UUID -o value \"$DATA_DEVICE\")",
    "grep -q \"^UUID=$DATA_UUID /data/automation-service-postgres \" /etc/fstab || echo \"UUID=$DATA_UUID /data/automation-service-postgres ext4 defaults,nofail 0 2\" >> /etc/fstab",
    "mountpoint -q /data/automation-service-postgres || mount /data/automation-service-postgres",
    // Postgres's initdb refuses to run against a non-empty directory, and a freshly
    // mkfs.ext4'd volume always has a lost+found dir at its root — so Postgres's data
    // dir has to be a subdirectory of the mount point, not the mount point itself.
    "mkdir -p /data/automation-service-postgres/pgdata",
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
    # Secret reads, all BEFORE any `docker rm -f`, and a failed or empty read
    # aborts the script with the running containers untouched. From meta#80
    # step 8 the image refuses to start without AUTH_INTROSPECTION_SECRET, so
    # an unguarded `$(...)` that read back empty (the AWS CLI prints nothing
    # on AccessDenied, and `None` for a parameter that resolves to nothing)
    # would replace a healthy container with a crash-looping one. Same guard
    # and retry as auth-service's bootstrap; the retry covers IAM propagation.
    # No IAM change for the introspection secret: auth-service's own policy
    # already grants the shared EC2 role GetParameter on it.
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
    "  echo \"FATAL: SSM parameter $_param_name read back empty after ~60s. Refusing to restart automation-service with an empty secret; the running containers are untouched.\" >&2",
    "  return 1",
    "}",
    "POSTGRES_PASSWORD=$(read_secure_parameter ${aws_ssm_parameter.postgres_password.name}) || exit 1",
    "AUTH_INTROSPECTION_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_introspection_secret_parameter_name}) || exit 1",
    # meta#59 / decision 22 (2026-09-30): automation-service holds no Clerk key;
    # it presents this caller secret to auth-service, which mints its M2M
    # token. Read by name from auth-service's remote state; that stack's policy
    # already grants the read. Requires auth-service applied first.
    "AUTH_M2M_CALLER_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_m2m_caller_secret_automation_service_parameter_name}) || exit 1",
    "[ -n \"$POSTGRES_PASSWORD\" ] || { echo 'FATAL: POSTGRES_PASSWORD is empty.' >&2; exit 1; }",
    "[ -n \"$AUTH_INTROSPECTION_SECRET\" ] || { echo 'FATAL: AUTH_INTROSPECTION_SECRET is empty.' >&2; exit 1; }",
    "[ -n \"$AUTH_M2M_CALLER_SECRET\" ] || { echo 'FATAL: AUTH_M2M_CALLER_SECRET is empty.' >&2; exit 1; }",
    # Exported so docker takes each secret by name (`-e NAME`), keeping the
    # value off its command line and out of the host's process list (meta#499).
    "export POSTGRES_PASSWORD AUTH_INTROSPECTION_SECRET AUTH_M2M_CALLER_SECRET",
    "export DATABASE_URL=\"postgres://postgres:$POSTGRES_PASSWORD@automation-service-postgres:5432/automation\"",
    # automation-service#47: the anomaly webhook URL is optional. ParameterNotFound
    # means "not configured" and the container gets neither variable (the
    # service then records anomalies without paging). Any other failure
    # (AccessDenied during IAM propagation, throttling) is retried like the
    # required reads and then aborts with the running containers untouched,
    # rather than silently dropping paging. The value is never echoed; the
    # error file holds only the AWS CLI's stderr.
    "read_optional_secure_parameter() {",
    "  _param_name=\"$1\"",
    "  _err_file=$(mktemp)",
    "  _attempt=0",
    "  while [ \"$_attempt\" -lt 12 ]; do",
    "    _attempt=$((_attempt + 1))",
    "    if _param_value=$(aws ssm get-parameter --region ${var.aws_region} --name \"$_param_name\" --with-decryption --query Parameter.Value --output text 2>\"$_err_file\"); then",
    "      if [ -n \"$_param_value\" ] && [ \"$_param_value\" != None ]; then",
    "        rm -f \"$_err_file\"",
    "        printf '%s' \"$_param_value\"",
    "        return 0",
    "      fi",
    "    elif grep -q ParameterNotFound \"$_err_file\"; then",
    "      rm -f \"$_err_file\"",
    "      return 0",
    "    fi",
    "    echo \"waiting for optional SSM parameter $_param_name to read back (attempt $_attempt/12)\" >&2",
    "    sleep 5",
    "  done",
    "  echo \"FATAL: optional SSM parameter $_param_name exists but could not be read after ~60s; the running containers are untouched. Last AWS CLI error:\" >&2",
    "  cat \"$_err_file\" >&2",
    "  rm -f \"$_err_file\"",
    "  return 1",
    "}",
    "ANOMALY_WEBHOOK_URL=$(read_optional_secure_parameter ${local.anomaly_webhook_url_parameter_name}) || exit 1",
    # Passed as bare `-e NAME`, so docker copies the value from this shell's
    # environment and the URL never appears on a command line. Word-split on
    # purpose below; it holds only variable names. With telegram the chat id
    # goes too (validated in variables.tf, so it is shell-safe), and the URL's
    # shape is checked here, before anything is stopped: the service refuses
    # to start on a malformed one, so a bad SSM value aborts the bootstrap
    # with the running containers untouched instead. printf is a shell
    # builtin, so the URL reaches grep on stdin, never on a command line, and
    # the message never quotes it (the bot token is in its path).
    "ANOMALY_WEBHOOK_DOCKER_ENV=\"\"",
    "if [ -n \"$ANOMALY_WEBHOOK_URL\" ]; then",
    "  export ANOMALY_WEBHOOK_URL",
    "  export ANOMALY_WEBHOOK_FORMAT=${var.anomaly_webhook_format}",
    "  ANOMALY_WEBHOOK_DOCKER_ENV=\"-e ANOMALY_WEBHOOK_URL -e ANOMALY_WEBHOOK_FORMAT\"",
    "  if [ \"$ANOMALY_WEBHOOK_FORMAT\" = telegram ]; then",
    "    [ \"$(printf '%s' \"$ANOMALY_WEBHOOK_URL\" | wc -l)\" -eq 0 ] && printf '%s' \"$ANOMALY_WEBHOOK_URL\" | grep -Eq '^https://api\\.telegram\\.org/bot[0-9]+:[A-Za-z0-9_-]+/sendMessage$' || { echo 'FATAL: SSM parameter ${local.anomaly_webhook_url_parameter_name} is not https://api.telegram.org/bot<token>/sendMessage; the running containers are untouched.' >&2; exit 1; }",
    "    export ANOMALY_TELEGRAM_CHAT_ID='${var.anomaly_telegram_chat_id}'",
    "    ANOMALY_WEBHOOK_DOCKER_ENV=\"$ANOMALY_WEBHOOK_DOCKER_ENV -e ANOMALY_TELEGRAM_CHAT_ID\"",
    "  fi",
    "  echo 'Anomaly webhook configured (format ${var.anomaly_webhook_format}); anomalies will be paged.'",
    "else",
    "  echo 'SSM parameter ${local.anomaly_webhook_url_parameter_name} not found; anomalies are recorded and served from /anomalies/digest but not paged.'",
    "fi",
    # Pulled before anything is stopped, so a failed pull (set -e) leaves the
    # running service and its database untouched.
    # Image digest before and after the pull, as in auth-service's bootstrap:
    # with the default `latest` tag, the SSM command output is what says
    # whether this run changed the image.
    "IMAGE_DIGEST_BEFORE=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"automation-service image digest before pull: $IMAGE_DIGEST_BEFORE\"",
    "docker pull \"$IMAGE_REF\"",
    "IMAGE_DIGEST_AFTER=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"automation-service image digest after pull:  $IMAGE_DIGEST_AFTER\"",
    # Graceful stop (automation-service#46) BEFORE anything else is replaced.
    # `docker stop` sends SIGTERM, which the service now handles: it persists
    # any in-flight arm/pause/abort, drains its scheduler ticks and closes its
    # pool, within an 8 s deadline; -t 9 is the SIGKILL fallback. It must come
    # before Postgres is recreated below: the app needs its database to finish
    # those writes, and with Postgres force-removed under it the shutdown
    # fails. `docker rm -f` alone is SIGKILL and skips all of it. On a first
    # boot there is no container, hence `|| true`.
    #
    # meta#58: stnet must exist before anything is stopped, so a failed create
    # leaves both containers running. Idempotent; the last clause covers a
    # race with another stack's bootstrap creating it at the same time.
    "docker network inspect stnet >/dev/null 2>&1 || docker network create --subnet ${local.stnet_subnet} --gateway ${local.stnet_gateway} stnet || docker network inspect stnet >/dev/null",
    "docker stop -t 9 automation-service >/dev/null 2>&1 || true",
    # Postgres is stopped first (the image's STOPSIGNAL is SIGINT: a fast
    # shutdown with a checkpoint), so the new container starts clean instead
    # of running WAL crash recovery after a SIGKILL.
    "docker stop -t 30 automation-service-postgres >/dev/null 2>&1 || true",
    "docker rm -f automation-service-postgres >/dev/null 2>&1 || true",
    # meta#58 step S6: on stnet, not --network host, and nothing published
    # (it listened on 0.0.0.0:5432 before): automation-service is its only
    # client and reaches it as automation-service-postgres:5432. The volume
    # and image are unchanged. The wait below runs inside the container
    # (docker exec), so it needs no network.
    # Limit 384 MiB (meta#534). Measured 2026-12-31 (one sample at rest, not a peak): 88 MiB.
    # shared_buffers is at its 128 MiB default, so only a runaway reaches it;
    # Postgres recovers from its WAL after an OOM kill.
    # --oom-score-adj -500: when the whole host runs out, the kernel takes a
    # database last.
    "docker run -d --name automation-service-postgres --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --memory 384m --memory-swap 384m --oom-score-adj -500 --network stnet -v /data/automation-service-postgres/pgdata:/var/lib/postgresql/data -e POSTGRES_USER=postgres -e POSTGRES_PASSWORD -e POSTGRES_DB=automation postgres:16-alpine",
    # The wait fails the run (meta#58 crit 10) instead of falling through to an
    # automation-service that cannot reach its database: ~150 s, then a FATAL
    # line, container state and the last log lines, and a non-zero exit.
    "POSTGRES_READY=no",
    "for _ in $(seq 1 30); do",
    "  if docker exec automation-service-postgres pg_isready -U postgres >/dev/null 2>&1; then",
    "    POSTGRES_READY=yes",
    "    break",
    "  fi",
    "  sleep 5",
    "done",
    "if [ \"$POSTGRES_READY\" != yes ]; then",
    "  echo 'FATAL: automation-service-postgres did not answer pg_isready within ~150s of docker run. automation-service is stopped and was not replaced. Container state, restart count and the last 50 log lines follow.' >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} err={{.State.Error}}' automation-service-postgres >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 automation-service-postgres >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "docker rm -f automation-service >/dev/null 2>&1 || true",
    # Token verification is auth-service's (decision 21, meta#80); this service
    # holds no Clerk verification key.
    #
    # meta#58: on stnet, not --network host. Postgres, agent-service,
    # fleet-service, navigation-service and auth-service are reached by
    # container name on stnet; ports come from the owning stacks' state.
    # No host publish (step E6): every caller (Caddy, agent-service,
    # fleet-service) is a container on stnet and uses
    # http://automation-service:${var.automation_service_port}.
    # Limit 384 MiB (meta#534). Measured 2026-12-31 (one sample at rest, not a peak): 93 MiB, no live work
    # yet: look again with Live on. --oom-score-adj -250: a restart drops Live to
    # Shadow, so the kernel takes the other services first, the databases later.
    "docker run -d --name automation-service --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --memory 384m --memory-swap 384m --oom-score-adj -250 --network stnet -e PORT=${var.automation_service_port} -e DATABASE_URL -e NAVIGATION_SERVICE_URL=http://navigation-service:${data.terraform_remote_state.navigation_service.outputs.navigation_service_port}/api/navigation/v1 -e AGENT_SERVICE_URL=http://agent-service:${data.terraform_remote_state.agent_service.outputs.agent_service_port}/api/agent/v1 -e FLEET_SERVICE_URL=http://fleet-service:${data.terraform_remote_state.fleet_service.outputs.fleet_service_port}/api/fleet/v1 -e CORS_ALLOWED_ORIGIN=${var.cors_allowed_origin} -e AUTH_INTROSPECTION_URL=${data.terraform_remote_state.auth_service.outputs.auth_stnet_introspection_url} -e AUTH_INTROSPECTION_SECRET -e AUTH_M2M_TOKEN_URL=${data.terraform_remote_state.auth_service.outputs.auth_stnet_m2m_token_url} -e AUTH_M2M_CALLER_SECRET $ANOMALY_WEBHOOK_DOCKER_ENV \"$IMAGE_REF\"",
    # `docker run -d` returning 0 only means the container was created. From
    # meta#80 step 8 the image refuses to start on a missing or bad
    # AUTH_INTROSPECTION_* value. With --restart unless-stopped such a
    # container is restarted over and over, and Docker reports
    # State.Running=true for most of that loop, so a running check passes a
    # crash-looping container. Poll /api/automation/health for up to ~90 s
    # instead, then a non-zero exit so the SSM command is reported as Failed
    # rather than Success. Same check as fleet-service's bootstrap.
    #
    # meta#58: the poll goes to the container's stnet IP from the host, the
    # path its bridge callers use. The IP is re-read on every attempt, because
    # it is empty while the container restarts. The template uses `index`
    # without `with`/`end`: SSM rejects a bare `{{end}}` (see the document
    # below), and `|| true` keeps a missing network from tripping `set -e`
    # inside the assignment.
    "AUTOMATION_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 30 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  STNET_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks \"stnet\").IPAddress}}' automation-service 2>/dev/null || true)",
    "  if [ -n \"$STNET_IP\" ] && curl -fs -o /dev/null --max-time 2 \"http://$STNET_IP:${var.automation_service_port}/api/automation/health\"; then",
    "    AUTOMATION_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$AUTOMATION_HEALTHY\" != yes ]; then",
    "  echo \"FATAL: automation-service did not answer GET /api/automation/health on its stnet IP ($${STNET_IP:-none}):${var.automation_service_port} within ~90s of docker run. Container state, restart count and the last 50 log lines follow.\" >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} err={{.State.Error}}' automation-service >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 automation-service >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"automation-service is healthy on stnet ($STNET_IP); no host publish.\"",
  ]
}

resource "aws_ssm_document" "automation_service_bootstrap" {
  name            = "automation-service-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install Docker and run automation-service + its Postgres container on shared EC2 host."
    # SSM rejects any bare `{{ word }}` that is not a declared parameter (e.g.
    # `{{end}}`, `{{else}}`); docker --format templates in the script must contain
    # a dot or a space. `terraform plan` cannot catch this, only apply fails.
    parameters = {
      imageTag = {
        type           = "String"
        description    = "Tag of the automation-service image to run: latest (default) or sha-<40 hex git sha> (CI deploys the sha it built; an older sha rolls back)."
        default        = "latest"
        allowedPattern = "^(latest|sha-[0-9a-f]{40})$"
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "bootstrapAutomationService"
        inputs = {
          # SSM's default execution timeout is 3600 s, so a hung bootstrap would
          # outlive CI, which stops waiting after 90 polls x 10 s (about 15 min),
          # and could overlap the next deploy. A string, here in `inputs`;
          # another place or type is ignored and the default stays.
          timeoutSeconds = "900"
          runCommand     = local.automation_service_bootstrap_commands
        }
      }
    ]
  })

  # A new document version is what makes the association re-run the bootstrap
  # on an existing deployment, so the version must not exist before the grant
  # its script relies on (the SSM reads, the optional webhook URL included);
  # a run that beat the policy would fail its reads and abort.
  depends_on = [aws_iam_role_policy.shared_ec2_automation_service_ssm_parameters]
}

resource "aws_ssm_association" "automation_service_bootstrap" {
  name = aws_ssm_document.automation_service_bootstrap.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }

  # The policy too, for a first create (no document change to wait on): the
  # association's initial run reads the SSM parameters the policy grants.
  depends_on = [
    aws_volume_attachment.automation_service_postgres_data,
    aws_iam_role_policy.shared_ec2_automation_service_ssm_parameters,
  ]
}
