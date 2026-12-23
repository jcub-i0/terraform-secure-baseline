output "vpc_id" {
  value = aws_vpc.main.id
}

output "main_vpc_cidr" {
  description = "CIDR block of the main workload VPC."
  value       = aws_vpc.main.cidr_block
}

output "ecs_job_security_group_ids" {
  description = "Dedicated standalone ECS job security group IDs keyed by job name."

  value = {
    for job_name, sg in aws_security_group.ecs_job :
    job_name => sg.id
  }
}

output "subnet_cidrs_by_az" {
  description = "Terraform-managed subnet CIDRs keyed by subnet family and Availability Zone."

  value = {
    ingress_public = {
      for az, subnet in aws_subnet.ingress_public :
      az => subnet.cidr_block
    }

    egress_public = {
      for az, subnet in aws_subnet.egress_public :
      az => subnet.cidr_block
    }

    compute_private = {
      for az, subnet in aws_subnet.compute_private :
      az => subnet.cidr_block
    }

    data_private = {
      for az, subnet in aws_subnet.data_private :
      az => subnet.cidr_block
    }

    serverless_private = {
      for az, subnet in aws_subnet.serverless_private :
      az => subnet.cidr_block
    }

    firewall_private = {
      for az, subnet in aws_subnet.firewall_private :
      az => subnet.cidr_block
    }

    endpoint_private = {
      for az, subnet in aws_subnet.endpoint_private :
      az => subnet.cidr_block
    }
  }
}

# For resources using for_each patterns
output "nat_gateway_ids_map" {
  description = "map(string) of NATGW IDs by AZ"
  value       = { for az, natgw in aws_nat_gateway.natgw : az => natgw.id }
}

output "compute_private_subnet_ids_map" {
  description = "map(string) of Compute Private Subnet IDs"
  value       = { for az, subnet in aws_subnet.compute_private : az => subnet.id }
}

output "compute_private_route_table_ids_map" {
  description = "map(String) of Compute Private Route Table IDs"
  value       = { for az, subnet in aws_route_table.compute_private : az => subnet.id }
}

output "data_private_subnet_ids_map" {
  description = "map(string) of Data Private Subnet IDs"
  value       = { for az, subnet in aws_subnet.data_private : az => subnet.id }
}

output "serverless_private_subnet_ids_map" {
  description = "map(string) of Serverless Private Subnet IDs"
  value       = { for az, subnet in aws_subnet.serverless_private : az => subnet.id }
}

output "serverless_private_route_table_ids_map" {
  description = "map(string) of Serverless Private Route Table IDs"
  value       = { for az, rt in aws_route_table.serverless_private : az => rt.id }
}

output "firewall_private_subnet_ids_map" {
  description = "map(string) of Firewall Private Subnet IDs"
  value       = { for az, subnet in aws_subnet.firewall_private : az => subnet.id }
}

output "endpoint_private_subnet_ids_map" {
  description = "map(string) of Endpoint Private Subnet IDs"
  value       = { for az, subnet in aws_subnet.endpoint_private : az => subnet.id }
}

output "endpoint_private_route_table_ids_map" {
  description = "map(string) of Endpoint Private Route Table IDs"
  value       = { for az, rt in aws_route_table.endpoint_private : az => rt.id }
}

output "ingress_public_subnet_ids_map" {
  value = {
    for az, subnet in aws_subnet.ingress_public :
    az => subnet.id
  }
}

output "egress_public_subnet_ids_map" {
  value = {
    for az, subnet in aws_subnet.egress_public :
    az => subnet.id
  }
}

# For resources that need list(string) (i.e. RDS)
output "ingress_public_subnet_ids_list" {
  value = [
    for subnet in aws_subnet.ingress_public :
    subnet.id
  ]
}

output "compute_private_subnet_ids_list" {
  description = "list(string) of Compute Private Subnet IDs"
  value       = [for subnet in aws_subnet.compute_private : subnet.id]
}

output "data_private_subnet_ids_list" {
  description = "list(string) of Data Private Subnet IDs"
  value       = [for subnet in aws_subnet.data_private : subnet.id]
}

output "serverless_private_subnet_ids_list" {
  description = "list(string) of Serverless Private Subnet IDs"
  value       = [for subnet in aws_subnet.serverless_private : subnet.id]
}

output "internet_gateway_id" {
  description = "ID of the Internet Gateway"
  value       = aws_internet_gateway.igw.id
}
