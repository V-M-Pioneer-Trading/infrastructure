variable "aws_region" {
  description = "AWS region for st-gateway infrastructure."
  type        = string
  default     = "eu-central-1"
}

variable "state_bucket" {
  description = "S3 bucket that stores Terraform state, including auth-service/terraform.tfstate."
  type        = string
}

variable "ec2_instance_id" {
  description = "Shared EC2 instance ID where st-gateway is provisioned."
  type        = string
}

variable "gateway_port" {
  description = "Port st-gateway listens on."
  type        = number
  default     = 3002
}

variable "gateway_image" {
  description = "Container image (with tag) used for st-gateway."
  type        = string
  default     = "ghcr.io/v-m-pioneer-trading/st-gateway:latest"
}
