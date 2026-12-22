# VPC across two Availability Zones:
#   public subnets   load balancer and one NAT gateway per zone
#   app subnets      ECS tasks and Liftproof (private, outbound through the
#                    NAT gateway in their own zone)
#   data subnets     RDS (private, no internet route)

resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = local.name }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = { Name = local.name }
}

resource "aws_subnet" "public" {
  count = 2

  vpc_id                  = aws_vpc.main.id
  availability_zone       = local.azs[count.index]
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, count.index)
  map_public_ip_on_launch = false

  tags = { Name = "${local.name}-public-${local.azs[count.index]}" }
}

resource "aws_subnet" "app" {
  count = 2

  vpc_id            = aws_vpc.main.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 10 + count.index)

  tags = { Name = "${local.name}-app-${local.azs[count.index]}" }
}

resource "aws_subnet" "data" {
  count = 2

  vpc_id            = aws_vpc.main.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, 20 + count.index)

  tags = { Name = "${local.name}-data-${local.azs[count.index]}" }
}

resource "aws_eip" "nat" {
  domain = "vpc"

  tags = { Name = "${local.name}-nat" }
}

resource "aws_nat_gateway" "main" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id

  tags = { Name = local.name }

  depends_on = [aws_internet_gateway.main]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "${local.name}-public" }
}

resource "aws_route_table" "app" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.main.id
  }

  tags = { Name = "${local.name}-app" }
}

# Second NAT gateway, so the app subnet in the second zone does not depend on
# the first zone for outbound traffic (Bedrock, SQS, ECR, Secrets Manager).
resource "aws_eip" "nat_b" {
  count  = var.nat_gateway_per_az ? 1 : 0
  domain = "vpc"

  tags = { Name = "${local.name}-nat-b" }
}

resource "aws_nat_gateway" "b" {
  count         = var.nat_gateway_per_az ? 1 : 0
  allocation_id = aws_eip.nat_b[0].id
  subnet_id     = aws_subnet.public[1].id

  tags = { Name = "${local.name}-b" }

  depends_on = [aws_internet_gateway.main]
}

resource "aws_route_table" "app_b" {
  count  = var.nat_gateway_per_az ? 1 : 0
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.b[0].id
  }

  tags = { Name = "${local.name}-app-b" }
}

resource "aws_route_table" "data" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "${local.name}-data" }
}

resource "aws_route_table_association" "public" {
  count = 2

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "app" {
  count = 2

  subnet_id      = aws_subnet.app[count.index].id
  route_table_id = count.index == 1 && var.nat_gateway_per_az ? aws_route_table.app_b[0].id : aws_route_table.app.id
}

resource "aws_route_table_association" "data" {
  count = 2

  subnet_id      = aws_subnet.data[count.index].id
  route_table_id = aws_route_table.data.id
}

# S3 traffic from the private subnets stays on the AWS network and is free.
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = concat([aws_route_table.app.id, aws_route_table.data.id], aws_route_table.app_b[*].id)

  tags = { Name = "${local.name}-s3" }
}

# Security group for the application tasks (ECS API and worker). Created here
# so the database can allow it; the tasks themselves come in a later change.
resource "aws_security_group" "app" {
  name        = "${local.name}-app"
  description = "RAAS application tasks"
  vpc_id      = aws_vpc.main.id

  egress {
    description = "Outbound to AWS APIs, the database and S3"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.name}-app" }
}
