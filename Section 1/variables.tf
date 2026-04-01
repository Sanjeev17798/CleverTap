variable "region" {
  type = string
}

variable "cluster_name" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "public_subnets" {
  type = list(string)
}

variable "private_subnets" {
  type = list(string)
}

variable "intra_subnets" {
  type = list(string)
}

variable "on_demand_instance_type" {
  type = string
}

variable "spot_instance_types" {
  type = list(string)
}

variable "desired_size_on_demand" {
  type = number
}

variable "desired_size_spot" {
  type = number
}

variable "min_size" {
  type = number
}

variable "max_size" {
  type = number
}