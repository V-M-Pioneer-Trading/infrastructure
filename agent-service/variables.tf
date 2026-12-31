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


# Plain configuration, not a secret: the service signs in to Atlas as the
# host's AWS role (MONGODB-AWS). No default and no value in this repository.
# The check keeps a whole connection string (which could carry a password) out,
# and keeps quotes and spaces out of the bootstrap script.
variable "mongodb_srv_host" {
  description = "Atlas SRV host name alone, e.g. cluster0.example.mongodb.net: no scheme, user, port or path."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$", var.mongodb_srv_host))
    error_message = "mongodb_srv_host must be a host name alone: no mongodb+srv://, user, port or path."
  }
}
