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
