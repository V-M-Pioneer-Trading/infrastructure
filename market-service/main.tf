# market-service (meta#479): one container on the shared host's stnet, its data
# in MongoDB Atlas. No volume and no IAM here: it keeps nothing on the host, the
# shared EC2 role may already read the introspection secret (auth-service) and
# decrypt it (the service stacks), and Atlas knows that role.
provider "aws" {
  region = local.aws_region
}

# auth-service publishes the introspection endpoint URL and the name of the
# SSM parameter holding the caller secret. Apply auth-service before this stack.
data "terraform_remote_state" "auth_service" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "auth-service/terraform.tfstate"
    region = local.aws_region
  }
}

locals {
  aws_region = "eu-central-1"

  # Fixed in the service; no environment variable sets it.
  market_service_port = 3006

  cors_allowed_origin = "https://spacetraders.radomskyi.com"

  # `latest` is what the association sends; CI sends imageTag=sha-<40 hex>.
  market_service_image_repo = "ghcr.io/v-m-pioneer-trading/market-service"

  # 2 GiB host, no swap: heap and the other JVM areas are capped well below the
  # container's 384 MiB limit (meta#479 decision 8).
  java_tool_options = "-Xmx128m -Xss512k -XX:MaxMetaspaceSize=128m -XX:ReservedCodeCacheSize=48m -XX:MaxDirectMemorySize=16m -XX:+UseSerialGC -XX:+ExitOnOutOfMemoryError"

  # Hand-coordinated literals, the same in every stack whose bootstrap creates
  # stnet; see auth-service/main.tf.
  stnet_subnet  = "172.29.0.0/24"
  stnet_gateway = "172.29.0.1"

  market_service_bootstrap_commands = [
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
    # Secret read BEFORE `docker rm -f`: a failed or empty read aborts with the
    # running container untouched. The retry covers IAM propagation. Same guard
    # as navigation-service's bootstrap.
    "read_secure_parameter() {",
    "  _param_name=\"$1\"",
    "  _param_value=\"\"",
    "  _attempt=0",
    "  while [ \"$_attempt\" -lt 12 ]; do",
    "    _attempt=$((_attempt + 1))",
    "    _param_value=$(aws ssm get-parameter --region ${local.aws_region} --name \"$_param_name\" --with-decryption --query Parameter.Value --output text 2>/dev/null || true)",
    "    if [ -n \"$_param_value\" ] && [ \"$_param_value\" != None ]; then",
    "      printf '%s' \"$_param_value\"",
    "      return 0",
    "    fi",
    "    echo \"waiting for SSM parameter $_param_name to read back non-empty (attempt $_attempt/12)\" >&2",
    "    sleep 5",
    "  done",
    "  echo \"FATAL: SSM parameter $_param_name read back empty after ~60s. Refusing to restart market-service with an empty secret; the running container is untouched.\" >&2",
    "  return 1",
    "}",
    "AUTH_INTROSPECTION_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_introspection_secret_parameter_name}) || exit 1",
    "[ -n \"$AUTH_INTROSPECTION_SECRET\" ] || { echo 'FATAL: AUTH_INTROSPECTION_SECRET is empty.' >&2; exit 1; }",
    # Exported so docker run takes it by name (`-e NAME`), keeping the value
    # off its command line and out of the host's process list.
    "export AUTH_INTROSPECTION_SECRET",
    # Pin by sha, as in the sibling documents: the SSM allowedPattern limits the
    # value, and the case re-checks it after substitution.
    "IMAGE_TAG='{{ imageTag }}'",
    "case \"$IMAGE_TAG\" in latest|sha-${join("", [for _ in range(40) : "[0-9a-f]"])}) ;; *) echo 'FATAL: imageTag must be latest or sha-<40 hex>.' >&2; exit 1 ;; esac",
    "IMAGE_REF='${local.market_service_image_repo}':\"$IMAGE_TAG\"",
    "echo \"market-service image: $IMAGE_REF\"",
    "IMAGE_DIGEST_BEFORE=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"market-service image digest before pull: $IMAGE_DIGEST_BEFORE\"",
    "docker pull \"$IMAGE_REF\"",
    "IMAGE_DIGEST_AFTER=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"market-service image digest after pull:  $IMAGE_DIGEST_AFTER\"",
    # Idempotent: whichever stack's bootstrap runs first creates stnet; the
    # last clause covers a race with another one creating it at the same time.
    "docker network inspect stnet >/dev/null 2>&1 || docker network create --subnet ${local.stnet_subnet} --gateway ${local.stnet_gateway} stnet || docker network inspect stnet >/dev/null",
    "docker rm -f market-service >/dev/null 2>&1 || true",
    # No host publish: Caddy reaches it by name on stnet. No AWS_* variable may
    # ever be set here, or the MongoDB driver prefers it over the host role.
    # --oom-score-adj: if the host runs out of memory, the kernel takes this
    # service before a database.
    # meta#534: limit 384 MiB as above. Measured 2026-12-31 (one sample at rest, not a peak): 184 MiB.
    "docker run -d --name market-service --restart unless-stopped --log-opt max-size=10m --log-opt max-file=3 --network stnet --memory 384m --memory-swap 384m --oom-score-adj 500 -e JAVA_TOOL_OPTIONS='${local.java_tool_options}' -e MONGODB_SRV_HOST='${var.mongodb_srv_host}' -e CORS_ALLOWED_ORIGIN='${local.cors_allowed_origin}' -e AUTH_INTROSPECTION_URL=${data.terraform_remote_state.auth_service.outputs.auth_stnet_introspection_url} -e AUTH_INTROSPECTION_SECRET \"$IMAGE_REF\"",
    # Health gate, as navigation-service's (60 x 3 s for a cold JVM): `docker
    # run -d` returning 0 proves nothing under --restart unless-stopped. /health
    # answers 200 also while Atlas is unreachable ("store":"down"), so a green
    # run does not prove the Atlas sign-in; read the store field for that.
    "MARKET_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 60 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  STNET_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks \"stnet\").IPAddress}}' market-service 2>/dev/null || true)",
    "  if [ -n \"$STNET_IP\" ] && curl -fs -o /dev/null --max-time 2 \"http://$STNET_IP:${local.market_service_port}/health\"; then",
    "    MARKET_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$MARKET_HEALTHY\" != yes ]; then",
    "  echo \"FATAL: market-service did not answer GET /health on its stnet IP ($${STNET_IP:-none}):${local.market_service_port} within ~180s of docker run. Container state, restart count and the last 50 log lines follow.\" >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} err={{.State.Error}}' market-service >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 market-service >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"market-service is healthy on stnet ($STNET_IP); no host publish.\"",
  ]
}

resource "aws_ssm_document" "market_service_bootstrap" {
  name            = "market-service-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install Docker and run market-service on shared EC2 host."
    # SSM rejects any bare `{{ word }}` that is not a declared parameter (e.g.
    # `{{end}}`, `{{else}}`); docker --format templates in the script must contain
    # a dot or a space. `terraform plan` cannot catch this, only apply fails.
    parameters = {
      imageTag = {
        type           = "String"
        description    = "Tag of the market-service image to run: latest (default) or sha-<40 hex git sha> (CI deploys the sha it built; an older sha rolls back)."
        default        = "latest"
        allowedPattern = "^(latest|sha-[0-9a-f]{40})$"
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "bootstrapMarketService"
        inputs = {
          # A string, here in `inputs`; anywhere else the 3600 s default stays.
          # 900 s is what CI waits for.
          timeoutSeconds = "900"
          runCommand     = local.market_service_bootstrap_commands
        }
      }
    ]
  })
}

resource "aws_ssm_association" "market_service_bootstrap" {
  name = aws_ssm_document.market_service_bootstrap.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }
}
