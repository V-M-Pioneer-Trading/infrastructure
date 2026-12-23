provider "aws" {
  region = var.aws_region
}

# meta#58 step A1: st-gateway's own stack. Until now its container rode
# agent-service's bootstrap document, so every st-gateway deploy restarted
# agent-service and its MySQL. This stack owns only the document and its
# association; step A2 removes the st-gateway block from agent-service's
# document once st-gateway's CI sends this one.
#
# No IAM here: the two secrets st-gateway needs are auth-service's
# parameters, and auth-service's own policy
# (aws_iam_role_policy.shared_ec2_auth_service_ssm_parameters) already grants
# the shared EC2 role ssm:GetParameter on both and kms:Decrypt on the SSM key.
# Only the parameter names are read, from that stack's outputs.
data "terraform_remote_state" "auth_service" {
  backend = "s3"

  config = {
    bucket = var.state_bucket
    key    = "auth-service/terraform.tfstate"
    region = var.aws_region
  }
}

locals {
  # increment 3 Stage 4 / auth-design.md decision 9: the authnet subnet and
  # st-gateway's fixed IP, hand-coordinated literals repeated in
  # auth-service/main.tf and caddy/main.tf; see auth-service's locals comment
  # for why. The fixed IP matters only to auth-service's iptables guards.
  authnet_subnet     = "172.28.0.0/24"
  authnet_gateway_ip = "172.28.0.10"
  # meta#58: stnet, the shared bridge every service moves onto. Same
  # hand-coordinated literal as auth-service/main.tf (see the comment there);
  # whichever stack's bootstrap runs first creates it.
  stnet_subnet  = "172.29.0.0/24"
  stnet_gateway = "172.29.0.1"

  # gateway_image with its tag stripped, so the SSM document's imageTag
  # parameter can select another tag of the same repository (deploy or roll
  # back by sha).
  gateway_image_repo = try(regex("^([^@]*?)(?::[^:/@]+)?(?:@.+)?$", var.gateway_image)[0], var.gateway_image)

  auth_service_port = data.terraform_remote_state.auth_service.outputs.auth_service_port

  st_gateway_bootstrap_commands = [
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
    # Secret reads, all BEFORE `docker stop`, and a failed or empty read
    # aborts the script with the running container untouched. st-gateway
    # refuses to start without AUTH_SERVICE_SHARED_SECRET (its half of the
    # vault secret, decision 5) or AUTH_INTROSPECTION_SECRET (meta#80 step 9),
    # and a crash-looping st-gateway is the single egress to SpaceTraders down:
    # every game call from every service answers 502. Same guarded reader as
    # the sibling stacks; the retry covers IAM propagation.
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
    "  echo \"FATAL: SSM parameter $_param_name read back empty after ~60s. Refusing to restart st-gateway with an empty secret; the running container is untouched.\" >&2",
    "  return 1",
    "}",
    "AUTH_SERVICE_SHARED_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_service_shared_secret_parameter_name}) || exit 1",
    "AUTH_INTROSPECTION_SECRET=$(read_secure_parameter ${data.terraform_remote_state.auth_service.outputs.auth_introspection_secret_parameter_name}) || exit 1",
    "[ -n \"$AUTH_SERVICE_SHARED_SECRET\" ] || { echo 'FATAL: AUTH_SERVICE_SHARED_SECRET is empty.' >&2; exit 1; }",
    "[ -n \"$AUTH_INTROSPECTION_SECRET\" ] || { echo 'FATAL: AUTH_INTROSPECTION_SECRET is empty.' >&2; exit 1; }",
    # Idempotent: see auth-service/main.tf's identical lines. The last stnet
    # clause covers a race with another stack's bootstrap creating it first.
    "docker network inspect authnet >/dev/null 2>&1 || docker network create --subnet ${local.authnet_subnet} authnet",
    "docker network inspect stnet >/dev/null 2>&1 || docker network create --subnet ${local.stnet_subnet} --gateway ${local.stnet_gateway} stnet || docker network inspect stnet >/dev/null",
    # Pin by sha (meta#89): the document's optional imageTag parameter
    # (default `latest`, which is what the association sends) picks the tag of
    # the st-gateway image. CI sends the sha its run built; a manual
    # send-command with an older sha rolls back. Same parameter, pattern and
    # script as the sibling stacks. The SSM allowedPattern already limits it
    # to `latest` or sha-<40 hex>; the case below re-checks after substitution
    # so a malformed value can never reach docker. With `latest` the image
    # reference is exactly var.gateway_image.
    "IMAGE_TAG='{{ imageTag }}'",
    "case \"$IMAGE_TAG\" in latest|sha-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) echo 'FATAL: imageTag must be latest or sha-<40 hex>.' >&2; exit 1 ;; esac",
    "if [ \"$IMAGE_TAG\" = latest ]; then IMAGE_REF='${var.gateway_image}'; else IMAGE_REF='${local.gateway_image_repo}':\"$IMAGE_TAG\"; fi",
    "echo \"st-gateway image: $IMAGE_REF\"",
    "if [ \"$IMAGE_TAG\" != latest ]; then",
    "  echo 'NOTE: pinned to '\"$IMAGE_TAG\"'; the container is replaced.'",
    "fi",
    "IMAGE_DIGEST_BEFORE=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"st-gateway image digest before pull: $IMAGE_DIGEST_BEFORE\"",
    "docker pull \"$IMAGE_REF\"",
    "IMAGE_DIGEST_AFTER=$(docker image inspect --format '{{join .RepoDigests \",\"}}' \"$IMAGE_REF\" 2>/dev/null || true)",
    "echo \"st-gateway image digest after pull:  $IMAGE_DIGEST_AFTER\"",
    # Stop st-gateway before replacing it, so SIGTERM runs its graceful
    # shutdown (answer Connection: close, stop accepting, finish in-flight
    # calls for up to 8 s, exit 0; exit 1 if the 8 s bound dropped some)
    # instead of `docker rm -f` SIGKILLing it mid-request. -t 9 is the SIGKILL
    # backstop above the gateway's 8 s bound. `|| true`: no container yet, or
    # already stopped.
    "docker stop -t 9 st-gateway >/dev/null 2>&1 || true",
    # The stopped container's exit code (0 clean drain, 1 bound hit, 137
    # SIGKILLed) and last log lines, which `docker rm -f` would otherwise discard.
    "echo \"st-gateway stopped: exit=$(docker inspect -f '{{.State.ExitCode}}' st-gateway 2>/dev/null)\"",
    "docker logs --tail 3 st-gateway 2>&1 || true",
    "docker rm -f st-gateway >/dev/null 2>&1 || true",
    # Dual-homed (meta#58): authnet with its fixed IP, where auth-service's
    # iptables guards expect it, plus stnet, where moved services reach it as
    # http://st-gateway:${var.gateway_port}. `docker create` -> `docker
    # network connect` -> `docker start`, never `run` then `connect`:
    # connecting a container that is already booting or restarting can fail
    # after the app has started on authnet only.
    #
    # shortcut: -p 127.0.0.1 publish keeps the --network host callers
    # (navigation, agent, fleet) reaching http://localhost:${var.gateway_port};
    # remove in step E2.
    #
    # auth-service is reached by container name (bridge DNS), never through
    # the localhost URL in auth-service's outputs: localhost inside this
    # container is the container itself. AUTH_INTROSPECTION_URL is the FULL
    # endpoint URL, used verbatim.
    "docker create --name st-gateway --restart unless-stopped --network authnet --ip ${local.authnet_gateway_ip} -p 127.0.0.1:${var.gateway_port}:${var.gateway_port} -e PORT=${var.gateway_port} -e SPACETRADERS_BASE_URL=https://api.spacetraders.io/v2 -e AUTH_SERVICE_URL=http://auth-service:${local.auth_service_port} -e AUTH_SERVICE_SHARED_SECRET=\"$AUTH_SERVICE_SHARED_SECRET\" -e AUTH_INTROSPECTION_URL=http://auth-service:${local.auth_service_port}/auth/v1/introspect -e AUTH_INTROSPECTION_SECRET=\"$AUTH_INTROSPECTION_SECRET\" \"$IMAGE_REF\"",
    # If the stnet connect fails, start st-gateway on authnet anyway, so the
    # host-network callers and Caddy keep their game calls, and fail the run so
    # the missing stnet leg is reported.
    "if ! docker network connect stnet st-gateway; then",
    "  docker start st-gateway >/dev/null || true",
    "  echo 'FATAL: docker network connect stnet st-gateway failed. st-gateway was started on authnet only (loopback publish intact); services on stnet cannot reach it. Re-run the association.' >&2",
    "  exit 1",
    "fi",
    "docker start st-gateway",
    # `docker start` returning 0 only means the container started; a
    # crash-looping container reports State.Running=true for most of its
    # restart loop. Poll /health on st-gateway's stnet IP from the host for up
    # to ~90 s, then a non-zero exit so the SSM command is reported as Failed.
    # The IP is re-read on every attempt, because it is empty while the
    # container restarts. The template uses `index` without `with`/`end`: SSM
    # rejects a bare `{{end}}` (see the document below), and `|| true` keeps a
    # missing network from tripping `set -e` inside the assignment.
    "GATEWAY_HEALTHY=no",
    "_attempt=0",
    "while [ \"$_attempt\" -lt 30 ]; do",
    "  _attempt=$((_attempt + 1))",
    "  STNET_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks \"stnet\").IPAddress}}' st-gateway 2>/dev/null || true)",
    "  if [ -n \"$STNET_IP\" ] && curl -fs -o /dev/null --max-time 2 \"http://$STNET_IP:${var.gateway_port}/health\"; then",
    "    GATEWAY_HEALTHY=yes",
    "    break",
    "  fi",
    "  sleep 3",
    "done",
    "if [ \"$GATEWAY_HEALTHY\" != yes ]; then",
    "  echo \"FATAL: st-gateway did not answer GET /health on its stnet IP ($${STNET_IP:-none}):${var.gateway_port} within ~90s of docker start. Every game call is failing with 502. Container state, restart count and the last 50 log lines follow.\" >&2",
    "  docker inspect -f 'state={{.State.Status}} running={{.State.Running}} restarting={{.State.Restarting}} restarts={{.RestartCount}} exit={{.State.ExitCode}} err={{.State.Error}}' st-gateway >&2 2>/dev/null || echo 'no such container' >&2",
    "  docker logs --tail 50 st-gateway >&2 2>&1 || true",
    "  exit 1",
    "fi",
    "echo \"st-gateway is healthy on stnet ($STNET_IP) and authnet, published on 127.0.0.1:${var.gateway_port}.\"",
  ]
}

resource "aws_ssm_document" "st_gateway_bootstrap" {
  name            = "st-gateway-bootstrap-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install Docker and run st-gateway on shared EC2 host."
    # SSM rejects any bare `{{ word }}` that is not a declared parameter (e.g.
    # `{{end}}`, `{{else}}`); docker --format templates in the script must contain
    # a dot or a space. `terraform plan` cannot catch this, only apply fails.
    parameters = {
      imageTag = {
        type           = "String"
        description    = "Tag of the st-gateway image to run: latest (default) or sha-<40 hex git sha> (CI deploys the sha it built; an older sha rolls back)."
        default        = "latest"
        allowedPattern = "^(latest|sha-[0-9a-f]{40})$"
      }
    }
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "bootstrapStGateway"
        inputs = {
          # SSM's default execution timeout is 3600 s, so a hung bootstrap would
          # outlive CI, which stops waiting after 90 polls x 10 s (about 15 min),
          # and could overlap the next deploy. A string, here in `inputs`;
          # another place or type is ignored and the default stays.
          timeoutSeconds = "900"
          runCommand     = local.st_gateway_bootstrap_commands
        }
      }
    ]
  })
}

resource "aws_ssm_association" "st_gateway_bootstrap" {
  name = aws_ssm_document.st_gateway_bootstrap.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }
}
