# Dead-man switch (meta#48): a host timer asks automation-service whether it is
# healthy and pushes one metric point only if it is. The alarm fires on the
# absence of points, so it also covers a dead host.

locals {
  # Used by the grant, the host script and the alarm: all three must agree.
  heartbeat_namespace = "SpaceTraders/Autopilot"
}

resource "aws_iam_role_policy" "shared_ec2_automation_heartbeat_metric" {
  name = "automation-heartbeat-metric"
  role = data.terraform_remote_state.personal.outputs.ec2_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "cloudwatch:PutMetricData"
        # The action has no resource-level scoping; the namespace condition is
        # the only limit.
        Resource = "*"
        Condition = {
          StringEquals = {
            "cloudwatch:namespace" = local.heartbeat_namespace
          }
        }
      }
    ]
  })
}

# Its own document, so that changing the heartbeat never re-runs the bootstrap
# (which restarts automation-service and Postgres). The script is a list of
# one-line strings, so a CRLF checkout cannot put a CR into it.
resource "aws_ssm_document" "automation_heartbeat" {
  name            = "automation-heartbeat-${var.ec2_instance_id}"
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Install the systemd timer that pushes the automation-service heartbeat metric."
    mainSteps = [
      {
        action = "aws:runShellScript"
        name   = "installAutomationHeartbeat"
        inputs = {
          timeoutSeconds = "120"
          runCommand = [
            "set -eu",
            "mkdir -p /opt/automation-heartbeat",
            "cat > /opt/automation-heartbeat/push.sh <<'EOF'",
            "#!/bin/bash",
            "set -euo pipefail",
            "STNET_IP=$(docker inspect -f '{{(index .NetworkSettings.Networks \"stnet\").IPAddress}}' automation-service)",
            "curl -fsS -o /dev/null --max-time 5 \"http://$STNET_IP:${var.automation_service_port}/api/automation/heartbeat\"",
            "aws cloudwatch put-metric-data --region ${var.aws_region} --cli-connect-timeout 5 --cli-read-timeout 10 --namespace ${local.heartbeat_namespace} --metric-name Heartbeat --value 1",
            "EOF",
            "cat > /etc/systemd/system/automation-heartbeat.service <<'EOF'",
            "[Unit]",
            "Description=Push the automation-service heartbeat metric",
            "[Service]",
            "Type=oneshot",
            "TimeoutStartSec=50",
            "ExecStart=/bin/bash /opt/automation-heartbeat/push.sh",
            "EOF",
            "cat > /etc/systemd/system/automation-heartbeat.timer <<'EOF'",
            "[Unit]",
            "Description=Run the automation-service heartbeat every minute",
            "[Timer]",
            "OnCalendar=minutely",
            "AccuracySec=1s",
            "[Install]",
            "WantedBy=timers.target",
            "EOF",
            "systemctl daemon-reload",
            "systemctl enable --now automation-heartbeat.timer",
            "systemctl restart automation-heartbeat.timer",
          ]
        }
      }
    ]
  })
}

resource "aws_ssm_association" "automation_heartbeat" {
  name = aws_ssm_document.automation_heartbeat.name

  targets {
    key    = "InstanceIds"
    values = [var.ec2_instance_id]
  }

  # The first run starts the timer, whose pushes need the grant.
  depends_on = [aws_iam_role_policy.shared_ec2_automation_heartbeat_metric]
}

# 5 of 10 minutes, not 5 of 5: a crash loop that gets one push through every few
# minutes must still alarm, and a deploy misses 1 to 3 points. The metric is only
# ever 1, so with missing data alone CloudWatch would look further back for real
# points and stay OK; FILL gives every minute a value. treat_missing_data covers
# a query that returns nothing at all.
resource "aws_cloudwatch_metric_alarm" "automation_heartbeat" {
  alarm_name        = "spacetraders-autopilot-heartbeat"
  alarm_description = "No autopilot heartbeat: automation-service or the host is down, the armed scheduler is stuck or failing for 5 min (an unreachable agent-service counts), or the host timer broke."

  metric_query {
    id          = "heartbeat"
    return_data = false

    metric {
      namespace   = local.heartbeat_namespace
      metric_name = "Heartbeat"
      period      = 60
      stat        = "Sum"
    }
  }

  metric_query {
    id          = "filled"
    expression  = "FILL(heartbeat, 0)"
    return_data = true
  }

  evaluation_periods  = 10
  datapoints_to_alarm = 5
  comparison_operator = "LessThanThreshold"
  threshold           = 1
  treat_missing_data  = "breaching"

  alarm_actions = [data.terraform_remote_state.personal.outputs.alerts_topic_arn]
  ok_actions    = [data.terraform_remote_state.personal.outputs.alerts_topic_arn]
}
