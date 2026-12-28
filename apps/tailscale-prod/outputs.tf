output "tailnet_policy_id" {
  description = "Tailscale policy file resource ID"
  value       = tailscale_acl.policy.id
}
