# --- AWS placement -----------------------------------------------------------

variable "region" {
  type        = string
  description = "AWS region for the host, e.g. us-west-2. Must be the region of vpc_id and subnet_id (and of the RDS instance, if any)."
}

variable "name" {
  type        = string
  description = "Host name. Used as the EC2 Name tag, the hostname cloud-init sets, the security group name prefix, and the description of the RDS ingress rule."
  default     = "hadron-host"
}

variable "vpc_id" {
  type        = string
  description = "ID of an EXISTING VPC (vpc-...). This project never creates a VPC."
}

variable "subnet_id" {
  type        = string
  description = "ID of an EXISTING PUBLIC subnet in vpc_id. Its route table must route 0.0.0.0/0 to an internet gateway, or the public IP times out and the host cannot reach the internet (see README)."
}

# --- Instance ----------------------------------------------------------------

variable "instance_type" {
  type        = string
  description = "EC2 instance type. m7i.large = 2 vCPU, 8 GiB RAM."
  default     = "m7i.large"
}

variable "ami" {
  type        = string
  description = "AMI ID. null = the latest official Debian 13 (trixie) amd64 AMI, looked up at plan time. The instance ignores later AMI changes (see main.tf)."
  default     = null
}

variable "key_name" {
  type        = string
  description = "Name of an EXISTING EC2 key pair in this region. Its key logs in as the Debian default user, `admin`."
}

variable "root_volume_size" {
  type        = number
  description = "Root volume size in GiB (gp3, encrypted)."
  default     = 50
}

variable "swap_size_gib" {
  type        = number
  description = "Size of /swapfile in GiB, created by cloud-init on first boot."
  default     = 4

  validation {
    condition     = var.swap_size_gib >= 1 && floor(var.swap_size_gib) == var.swap_size_gib
    error_message = "swap_size_gib must be a whole number of at least 1."
  }
}

variable "disable_api_termination" {
  type        = bool
  description = "EC2 termination protection. Set false (and apply) before `tofu destroy`."
  default     = true
}

variable "iam_instance_profile" {
  type        = string
  description = "Optional name of an existing IAM instance profile, e.g. one with ECR pull rights. null = no instance profile."
  default     = null
}

# --- Network access ----------------------------------------------------------

variable "ssh_cidrs" {
  type        = list(string)
  description = "IPv4 CIDRs allowed to reach SSH (22), e.g. [\"203.0.113.10/32\"]. Required; there is deliberately no open default."

  validation {
    condition     = length(var.ssh_cidrs) > 0 && alltrue([for c in var.ssh_cidrs : can(cidrhost(c, 0)) && !strcontains(c, ":")])
    error_message = "ssh_cidrs must be a non-empty list of IPv4 CIDRs."
  }
}

variable "web_cidrs" {
  type        = list(string)
  description = "IPv4 CIDRs allowed to reach HTTP (80) and HTTPS (443). Behind the Cloudflare proxy, restrict this to Cloudflare's IPv4 ranges (https://www.cloudflare.com/ips-v4)."
  default     = ["0.0.0.0/0"]

  validation {
    condition     = alltrue([for c in var.web_cidrs : can(cidrhost(c, 0)) && !strcontains(c, ":")])
    error_message = "web_cidrs must be a list of IPv4 CIDRs."
  }
}

variable "rds_security_group_id" {
  type        = string
  description = "Optional security group of an EXISTING RDS PostgreSQL instance. When set, one ingress rule is added to it allowing 5432 from this host's security group. Nothing else of the RDS is touched. null = no rule."
  default     = null
}

# --- Cloudflare DNS (optional) -----------------------------------------------

variable "cloudflare_zone_id" {
  type        = string
  description = "Optional Cloudflare zone ID. When set, A records for portal_hostname and api_hostname point at the Elastic IP. null = no DNS records, and no Cloudflare token is needed."
  default     = null
}

variable "cloudflare_api_token" {
  type        = string
  sensitive   = true
  description = "Cloudflare API token with Zone:DNS:Edit on cloudflare_zone_id. Required only when cloudflare_zone_id is set. Set via environment as TF_VAR_cloudflare_api_token."
  default     = null
}

variable "portal_hostname" {
  type        = string
  description = "FQDN of the portal, e.g. portal.example.com. Gets an A record when cloudflare_zone_id is set."
  default     = null
}

variable "api_hostname" {
  type        = string
  description = "FQDN of hadron-server, e.g. api.example.com. Gets an A record when cloudflare_zone_id is set."
  default     = null
}

variable "cloudflare_proxied" {
  type        = bool
  description = "Whether the portal and API records go through the Cloudflare proxy."
  default     = true
}
