variable "state_bucket" {
  description = "S3 bucket that stores Terraform state, including auth-service/terraform.tfstate."
  type        = string
}

variable "ec2_instance_id" {
  description = "Shared EC2 instance ID where the market-service container is provisioned."
  type        = string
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
