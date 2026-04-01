region       = "ap-south-1"
cluster_name = "dev-eks"

vpc_cidr = "10.0.0.0/16"

public_subnets  = ["10.0.1.0/24"]
private_subnets = ["10.0.2.0/24"]
intra_subnets   = ["10.0.3.0/24"]

on_demand_instance_type = "t3.medium"
spot_instance_types     = ["t3.medium"]

desired_size_on_demand = 2
desired_size_spot      = 1
min_size               = 1
max_size               = 3