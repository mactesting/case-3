variable "name"      { 
  type = string  
  default = "case3-secure-resilient" 
}
variable "region"    { 
  type = string  
  default = "us-east-1" 
}
variable "vpc_cidr"  { 
  type = string  
  default = "10.30.0.0/16" 
}
variable "azs"       { 
  type = list(string) 
  default = ["us-east-1a","us-east-1b"] 
}

# EC2 sizes
variable "web_instance_type"   { 
  type = string 
  default = "t3.micro" 
}
variable "app_instance_type"   { 
  type = string 
  default = "t3.micro" 
}
variable "backup_instance_type" { 
  type = string 
  default = "t3.nano" 
}

# ASG
variable "web_asg_min"     { 
  type = number 
  default = 2 
}
variable "web_asg_desired" { 
  type = number 
  default = 2 
}
variable "web_asg_max"     { 
  type = number 
  default = 4 
}

# Route 53
# variable "route53_zone_id" {
#   description = "Existing public hosted zone ID"
#   type        = string
# }
# variable "app_domain_name" {
#   description = "Subdomain for app (e.g., app.example.com)"
#   type        = string
# }
