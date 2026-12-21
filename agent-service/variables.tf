variable "aws_region" {
  description = "AWS region for agent-service infrastructure."
  type        = string
  default     = "eu-central-1"
}

variable "state_bucket" {
  description = "S3 bucket that stores Terraform state, including personal/terraform.tfstate and auth-service/terraform.tfstate."
  type        = string
}

variable "ec2_instance_id" {
  description = "Shared EC2 instance ID where agent-service and its MySQL container are provisioned."
  type        = string
}

variable "agent_service_port" {
  description = "Port exposed by agent-service on shared EC2 host. Keep at 80: the container is not passed PORT, so it listens on agent-service's default (80)."
  type        = number
  default     = 80
}

variable "agent_service_image" {
  description = "Container image (with tag) used for agent-service."
  type        = string
  default     = "ghcr.io/v-m-pioneer-trading/agent-service:latest"
}

variable "agent_service_mysql_data_volume_size_gb" {
  description = "Size in GiB for encrypted EBS volume mounted for agent-service's MySQL data."
  type        = number
  default     = 10
}

variable "cors_allowed_origin" {
  description = "Origin allowed to call agent-service via CORS in production."
  type        = string
  default     = "https://spacetraders.radomskyi.com"
}

# shortcut: kept for caddy until S7, remove in step E4. Unused here since
# meta#58 step A2; st-gateway/variables.tf owns the image now.
variable "gateway_image" {
  description = "Container image (with tag) used for st-gateway."
  type        = string
  default     = "ghcr.io/v-m-pioneer-trading/st-gateway:latest"
}

# shortcut: kept for caddy until S7, remove in step E4. Still feeds
# agent-service's own ST_GATEWAY_URL until step S4.
variable "gateway_port" {
  description = "Port st-gateway listens on."
  type        = number
  default     = 3002
}

