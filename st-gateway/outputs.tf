output "gateway_port" {
  description = "Port st-gateway listens on (shared EC2 host). Containers on stnet or authnet reach it as http://st-gateway:<port>; caddy/main.tf switches to this output in meta#58 step S7."
  value       = var.gateway_port
}
