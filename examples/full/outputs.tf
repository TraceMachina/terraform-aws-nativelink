output "kubeconfig_command" {
  description = "Points kubectl at the cluster."
  value       = module.nativelink.kubeconfig_command
}

output "bazel_flags" {
  description = "Bazel flags for remote caching and execution."
  value       = module.nativelink.bazel_flags
}

output "feature_summary" {
  description = "What this deployment runs."
  value       = module.nativelink.feature_summary
}

output "ui_endpoint_command" {
  description = "Prints the Web UI address once its load balancer is up."
  value       = module.nativelink.ui_endpoint_command
}

output "s3" {
  description = "The CAS bucket and the IAM role that reaches it."
  value       = module.nativelink.s3
}
