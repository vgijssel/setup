# The tailnet policy file. Only the PiKVM is reached over Tailscale; it is not a
# subnet router, so the policy grants no LAN routes.
resource "tailscale_acl" "policy" {
  acl = file("${path.module}/policy.hujson")

  # The policy was previously edited in the admin console; adopt it on first apply.
  overwrite_existing_content = true
}
