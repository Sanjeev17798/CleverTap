region       = "eu-west-1"
cluster_name = "prod-eks"

vpc_cidr = "10.1.0.0/16"

public_subnets  = ["10.1.1.0/24"]
private_subnets = ["10.1.2.0/24"]
intra_subnets   = ["10.1.3.0/24"]

on_demand_instance_type = "m5.large"
spot_instance_types     = ["m5.large", "m5.xlarge"]

desired_size_on_demand = 3
desired_size_spot      = 2
min_size               = 2
max_size               = 6