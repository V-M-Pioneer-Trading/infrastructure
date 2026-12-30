output "market_service_port" {
  description = "Port market-service listens on, on stnet. Read by the caddy stack."
  value       = local.market_service_port
}
