variable "region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "cluster_name" {
  description = "EKS cluster name"
  type        = string
  default     = "llm-autoscaling-keda"
}

variable "cluster_version" {
  description = "EKS Kubernetes version"
  type        = string
  default     = "1.33"
}

variable "gpu_instance_type" {
  description = "GPU node instance type. g6.xlarge = L4 24GB (cheaper); fallback g5.xlarge = A10G 24GB."
  type        = string
  default     = "g6.xlarge"
}

variable "gpu_node_count" {
  description = <<-EOT
    Number of GPU nodes. Default 2, and the scale-out half of this demo needs both:
    qwen-1p5b scaling 1 -> 2 replicas requires a second card, which is the one freed
    up by parking the 7b engine.

    Set to 1 and you can still demo scale-to-zero (0 -> 1 -> 0), but KEDA's 1 -> 2
    step will leave the second replica Pending on Insufficient nvidia.com/gpu.
  EOT
  type        = number
  default     = 2
}

variable "system_instance_type" {
  description = "Non-GPU system node instance type. Runs CoreDNS, the GPU Operator controller, and the vLLM router (a proxy — no GPU needed)."
  type        = string
  default     = "m7i.large"
}
