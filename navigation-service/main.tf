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

# auth-service publishes the introspection endpoint URL and the name of the
# SSM parameter holding the caller secret (meta#80 step 3). Read, not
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

# meta#58 step S3: st-gateway's port, from the stack that owns st-gateway.
# Apply st-gateway before navigation-service.
data "terraform_remote_state" "st_gateway" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "st-gateway/terraform.tfstate"
    region = var.aws_region
  }
}

data "aws_instance" "navigation_service_host" {
  instance_id = var.ec2_instance_id
}

# KMS resource-based matching needs the key ARN, not the alias ARN.
data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

# Lets the shared host's bootstrap script decrypt SecureString parameters it
# reads at container-start time (the parameters themselves are granted in
# their owning stacks).
resource "aws_iam_role_policy" "shared_ec2_navigation_service_ssm_parameters" {
  name = "navigation-service-ssm-parameters"
  role = data.terraform_remote_state.personal.outputs.ec2_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = data.aws_kms_alias.ssm.target_key_arn
      }
    ]
  })
}

locals {
  # 2 GiB host, no swap: heap and the other JVM areas are capped below the
  # container's 512 MiB limit, as in the market-service stack (meta#479). The
  # image sets no JVM options of its own (without these the JVM would take a
  # quarter of the limit, 128 MiB, as its heap).
  java_tool_options = "-Xmx192m -Xss512k -XX:MaxMetaspaceSize=128m -XX:ReservedCodeCacheSize=48m -XX:MaxDirectMemorySize=16m -XX:+UseSerialGC -XX:+ExitOnOutOfMemoryError"

  # meta#58: stnet, the shared bridge every service moves onto. A
  # hand-coordinated literal repeated in every stack whose bootstrap creates
  # it; see auth-service/main.tf's locals comment.
  stnet_subnet  = "172.29.0.0/24"
  stnet_gateway = "172.29.0.1"

  # navigation_service_image with its tag stripped, so the SSM document's imageTag parameter
  # can select another tag of the same repository (deploy or roll back by sha).
  navigation_service_image_repo = try(regex("^([^@]*?)(?::[^:/@]+)?(?:@.+)?$", var.navigation_service_image)[0], var.navigation_service_image)

  navigation_service_bootstrap_commands = [
    "set -euo pipefail",
    "cloud-init status --wait >/dev/null 2>&1 || true",
    "DATA_DEVICE_SYMLINK=\"/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${replace(aws_ebs_volume.navigation_service_data.id, "-", "")}\"",
    "DATA_DEVICE=\"\"",
    "for _ in $(seq 1 30); do",
    "  if [ -e \"$DATA_DEVICE_SYMLINK\" ]; then",
    "    DATA_DEVICE=$(readlink -f \"$DATA_DEVICE_SYMLINK\")",
    "    break",
    "  fi",
    "  if [ -b /dev/xvdf ]; then",
    "    DATA_DEVICE=/dev/xvdf",
    "    break",
    "  fi",
    "  sleep 5",
    "done",
    "[ -n \"$DATA_DEVICE\" ] || { echo 'Data volume device not found.' >&2; exit 1; }",
    "if ! blkid \"$DATA_DEVICE\" >/dev/null 2>&1; then",
    "  mkfs.ext4 -F \"$DATA_DEVICE\"",
    "fi",
    "mkdir -p /data",
    "DATA_UUID=$(blkid -s UUID -o value \"$DATA_DEVICE\")",
    "grep -q \"^UUID=$DATA_UUID /data \" /etc/fstab || echo \"UUID=$DATA_UUID /data ext4 defaults,nofail 0 2\" >> /etc/fstab",
    "mountpoint -q /data || mount /data",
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
    # Secret reads, all BEFORE `docker rm -f`, and a failed or empty read
    # aborts the script with the running container untouched. From meta#80
    # step 7 the image refuses to start without AUTH_INTROSPECTION_SECRET, so
    # an unguarded `$(...)` that read back empty (the AWS CLI prints nothing
    # on AccessDenied, and `None` for a parameter that resolves to nothing)
    # would replace a healthy container with a crash-looping one. Same guard
    # and retry as fleet-service's and auth-service's bootstraps; the retry
    # covers IAM propagation.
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
    "  echo \"FATAL: SSM parameter $_param_name read back empty after ~60s. Refusing to restart navigation-service with an empty secret; the running container is untouched.\" >&2",
    "  return 1",
    "}",
    "AUTH_INTROSPECTION_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_introspection_secret_parameter_name}) || exit 1",
    "[ -n \"$AUTH_INTROSPECTION_SECRET\" ] || { echo 'FATAL: AUTH_INTROSPECTION_SECRET is empty.' >&2; exit 1; }",
    # Exported so docker takes each secret by name (`-e NAME`), keeping the
    # value off its command line and out of the host's process list (meta#499).
    "export AUTH_INTROSPECTION_SECRET",
    # Image digest before and after the pull, as in fleet-service's and
    # auth-service's bootstraps: with `:latest`, the SSM command output is
    # what says whether this run changed the image.
    # Pin by sha (meta#89): the document's optional imageTag parameter
    # (default `latest`, which is what the association sends) picks the tag
    # of the navigation-service image. CI sends the sha its run built; a
    # manual send-command with an older sha rolls back. Same parameter,
    # pattern and script as agent-service's, auth-service's and
    # fleet-service's bootstraps. The SSM allowedPattern already limits it to
    # `latest` or sha-<40 hex>; the case below re-checks after substitution so
    # a malformed value can never reach docker. With `latest` the image
    # reference is exactly var.navigation_service_image, as before.
    "IMAGE_TAG='{{ imageTag }}'",
    "case \"$IMAGE_TAG\" in latest|sha-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) echo 'FATAL: imageTag must be latest or sha-<40 hex>.' >&2; exit 1 ;; esac",
    "if [ \"$IMAGE_TAG\" = latest ]; then IMAGE_REF='${var.navigation_service_image}'; else IMAGE_REF='${local.navigation_service_image_repo}':\"$IMAGE_TAG\"; fi",
    "echo \"navigation-service image: $IMAGE_REF\"",
    "if [ \"$IMAGE_TAG\" != latest ]; then",
    "  echo 'NOTE: pinned to '\"$IMAGE_TAG\"'; the container is replaced.'",
    "fi",
    "IMAGE_DIGEST_BEFORE=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"navigation-service image digest before pull: $IMAGE_DIGEST_BEFORE\"",
    "docker pull \"$IMAGE_REF\"",
    "IMAGE_DIGEST_AFTER=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"navigation-service image digest after pull:  $IMAGE_DIGEST_AFTER\"",
    # Idempotent: whichever stack's bootstrap runs first creates stnet; the
    # last clause covers a race with another one creating it at the same time.
    "docker network inspect stnet >/dev/null 2>&1 || docker network create --subnet ${local.stnet_subnet} --gateway ${local.stnet_gateway} stnet || docker network inspect stnet >/dev/null",
    "docker rm -f navigation-service >/dev/null 2>&1 || true",
    # meta#58 step S3: on the stnet bridge, not --network host. Every
    # address the container uses is a container name on stnet:
    # st-gateway (dual-homed since step A1) and auth-service (since step S1).
    # A localhost URL would be the container's own loopback here, which is why
    # this service once ran on the host network (its default ST_GATEWAY_URL
    # was http://localhost:3002, and every upstream call was refused).
    #
    # No host publish (step E3): every caller (Caddy, fleet-service,
    # automation-service) is a container on stnet and uses
    # http://navigation-service:${var.navigation_service_port}.
    #
    # Token verification is auth-service's (decision 21, meta#80); this service
    # holds no Clerk verification key.
    # meta#577: the container mounts nothing; its data is in Atlas. The volume
    # stays mounted on the host at /data (above): the other services' volumes are
    # mounted below it.
    # meta#570: MONGODB_SRV_HOST is the Atlas host; the service signs in there as
    # the host's AWS role. No AWS_* variable may ever be set here, or the MongoDB
    # driver prefers it over that role.
    # Limit 512 MiB (meta#534). Measured 2026-12-31 (one sample at rest, not a peak): 221 MiB with default JVM
    # options; look again under load. Heap cap: see local.java_tool_options.
    "docker run -d --name navigation-service --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --memory 512m --memory-swap 512m --network stnet -e MONGODB_SRV_HOST='${var.mongodb_srv_host}' -e SPRING_PROFILES_ACTIVE=prod -e JAVA_TOOL_OPTIONS='${local.java_tool_options}' -e ST_GATEWAY_URL=http://st-gateway:${data.terraform_remote_state.st_gateway.outputs.gateway_port} -e CORS_ALLOWED_ORIGIN=${var.cors_allowed_origin} -e AUTH_INTROSPECTION_URL=${data.terraform_remote_state.auth_service.outputs.auth_stnet_introspection_url} -e AUTH_INTROSPECTION_SECRET \"$IMAGE_REF\"",
    # `docker run -d` returning 0 only means the container was created. From
    # meta#80 step 7 the image refuses to start on a missing or bad
    # AUTH_INTROSPECTION_* value. With --restart unless-stopped such a
    # container is restarted over and over, and Docker reports
    # State.Running=true for most of that loop, so a running check passes a
    # crash-looping container. Poll /health instead, then a non-zero exit so
    # the SSM command is reported as Failed rather than Success. Same check as
    # fleet-service's, agent-service's and auth-service's bootstraps, but with
    # a longer window (60 x 3 s, ~180 s instead of ~90 s): navigation-service
    # is a Spring Boot JVM, and on this shared t4g host a cold start with
    # drained CPU credits, or alongside other containers starting, takes far
    # longer than the Node and Go services' to answer. The window is headroom,
    # not a measurement; a healthy container that answers late is not removed
    # by a Failed command, only reported.
    #
    # meta#58: the poll goes to the container's stnet IP from the host, the
    # path its bridge callers use. The IP is re-read on every attempt, because
    # it is empty while the container restarts. The template uses `index`
    # without `with`/`end`: SSM rejects a bare `{{end}}` (see the document
    # below), and `|| true` keeps a missing network from tripping `set -e`
    # inside the assignment.
    "NAVIGATION_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 60 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  STNET_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks \"stnet\").IPAddress}}' navigation-service 2>/dev/null || true)",
    "  if [ -n \"$STNET_IP\" ] && curl -fs -o /dev/null --max-time 2 \"http://$STNET_IP:${var.navigation_service_port}/health\"; then",
    "    NAVIGATION_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$NAVIGATION_HEALTHY\" != yes ]; then",
    "  echo \"FATAL: navigation-service did not answer GET /health on its stnet IP ($${STNET_IP:-none}):${var.navigation_service_port} within ~180s of docker run. Container state, restart count and the last 50 log lines follow.\" >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} err={{.State.Error}}' navigation-service >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 navigation-service >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"navigation-service is healthy on stnet ($STNET_IP); no host publish.\"",
  ]
}

data "aws_ec2_managed_prefix_list" "cloudfront" {
  name = "com.amazonaws.global.cloudfront.origin-facing"
}

// Only 443 is exposed now: the on-host Caddy edge proxy is the single service
// CloudFront reaches, terminating TLS and routing to the backend containers by
// container name on the stnet bridge (meta#58). The old 80-8080 span (one rule
// for navigation/agent/fleet/automation/st-gateway ports) is gone — those ports
// are no longer reachable from off-host.
// Source stays the CloudFront origin-facing prefix list.
resource "aws_vpc_security_group_ingress_rule" "shared_backend_ports_from_cloudfront" {
  description       = "Allow HTTPS from CloudFront to the Caddy edge proxy only."
  security_group_id = data.terraform_remote_state.personal.outputs.ec2_security_group_id
  prefix_list_id    = data.aws_ec2_managed_prefix_list.cloudfront.id
  from_port         = 443
  to_port           = 443
  ip_protocol       = "tcp"
}

resource "aws_ebs_volume" "navigation_service_data" {
  availability_zone = data.aws_instance.navigation_service_host.availability_zone
  encrypted         = true
  size              = var.navigation_service_data_volume_size_gb
  type              = "gp3"

  tags = {
    Backup = "navigation-service-daily"
  }
}

resource "aws_volume_attachment" "navigation_service_data" {
  device_name = "/dev/xvdf"
  volume_id   = aws_ebs_volume.navigation_service_data.id
  instance_id = var.ec2_instance_id
}

# ============================================================
# Daily EBS snapshots for the data volume mounted at /data (7-day retention)
# ============================================================

resource "aws_iam_role" "dlm_lifecycle" {
  name = "navigation-service-dlm-role"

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

resource "aws_dlm_lifecycle_policy" "navigation_service_data" {
  description        = "Daily snapshots for navigation-service EBS data volume"
  execution_role_arn = aws_iam_role.dlm_lifecycle.arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]

    target_tags = {
      Backup = "navigation-service-daily"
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

resource "aws_ssm_document" "navigation_service_bootstrap" {
  name            = "navigation-service-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install Docker and run navigation-service on shared EC2 host."
    # SSM rejects any bare `{{ word }}` that is not a declared parameter (e.g.
    # `{{end}}`, `{{else}}`); docker --format templates in the script must contain
    # a dot or a space. `terraform plan` cannot catch this, only apply fails.
    parameters = {
      imageTag = {
        type           = "String"
        description    = "Tag of the navigation-service image to run: latest (default) or sha-<40 hex git sha> (CI deploys the sha it built; an older sha rolls back)."
        default        = "latest"
        allowedPattern = "^(latest|sha-[0-9a-f]{40})$"
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "bootstrapNavigationService"
        inputs = {
          # SSM's default execution timeout is 3600 s, so a hung bootstrap would
          # outlive CI, which stops waiting after 90 polls x 10 s (about 15 min),
          # and could overlap the next deploy. A string, here in `inputs`;
          # another place or type is ignored and the default stays.
          timeoutSeconds = "900"
          runCommand     = local.navigation_service_bootstrap_commands
        }
      }
    ]
  })
}

resource "aws_ssm_association" "navigation_service_bootstrap" {
  name = aws_ssm_document.navigation_service_bootstrap.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }

  depends_on = [aws_volume_attachment.navigation_service_data]
}
