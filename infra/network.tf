# One VPC: a public subnet for the server, and two private ones for RDS, which has no route to
# the internet. No NAT gateway: the server has a public address of its own, and the database
# needs nothing outside the VPC.

resource "aws_vpc" "main" {
  cidr_block           = "10.60.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = "wedding" }
}

# The VPC's default security group, emptied, so nothing that lands in it by accident is open.
resource "aws_default_security_group" "main" {
  vpc_id = aws_vpc.main.id
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id

  tags = { Name = "wedding" }
}

resource "aws_subnet" "public" {
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.60.0.0/24"
  availability_zone = var.availability_zones[0]
  # The server's address is the Elastic IP on its network interface (server.tf), which it has
  # from its first boot; nothing in this subnet gets an address of its own.
  map_public_ip_on_launch = false

  tags = { Name = "wedding-public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }

  tags = { Name = "wedding-public" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

# The private subnets use the VPC's main route table, which has only the local route.
resource "aws_subnet" "private" {
  count = 2

  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.60.${10 + count.index}.0/24"
  availability_zone = var.availability_zones[count.index]

  tags = { Name = "wedding-private-${count.index}" }
}

# EC2 takes only these characters in a security group's description and in a rule's:
# letters, digits, spaces and ._-:/()#,@[]+=&;{}!$*, at most 255. `tofu validate` does not
# check it, and EC2 refuses the apply, so every description is in this map and the precondition
# on aws_security_group.server checks each at plan time.
locals {
  ec2_description_pattern = "^[a-zA-Z0-9 ._:/()#,@\\[\\]+=&;{}!$*-]{0,255}$"
  security_group_descriptions = {
    server          = "wedding-server: HTTP and HTTPS in, for Caddy"
    server_http     = "HTTP, for the ACME challenge from Lets Encrypt and the redirect to HTTPS"
    server_https    = "HTTPS, the site"
    server_out_tls  = "HTTPS out"
    server_out_http = "HTTP out, for the Ubuntu package mirrors"
    server_database = "Postgres, to the database"
    database        = "wedding database: Postgres from the server only"
    database_in     = "Postgres from the server"
  }
}

# The server accepts 80 and 443 from anywhere and nothing else: no SSH, since shell access is
# Systems Manager's, whose agent connects out. wedding-server's 8080 is not here: it binds
# 127.0.0.1 alone, so only Caddy on the same machine reaches it.
resource "aws_security_group" "server" {
  name        = "wedding-server"
  description = local.security_group_descriptions.server
  vpc_id      = aws_vpc.main.id

  tags = { Name = "wedding-server" }

  lifecycle {
    precondition {
      condition = alltrue([
        for d in values(local.security_group_descriptions) : can(regex(local.ec2_description_pattern, d))
      ])
      error_message = "A security group or rule description holds a character EC2 refuses; it takes only letters, digits, spaces and ._-:/()#,@[]+=&;{}!$*."
    }
  }
}

resource "aws_vpc_security_group_ingress_rule" "server_http" {
  security_group_id = aws_security_group.server.id
  description       = local.security_group_descriptions.server_http
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_ingress_rule" "server_https" {
  security_group_id = aws_security_group.server.id
  description       = local.security_group_descriptions.server_https
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

# Out: HTTPS to anywhere (Resend, S3, Systems Manager, Let's Encrypt, the snap store and the
# downloads cloud-init makes), HTTP to anywhere (Ubuntu's package mirrors and certificate
# revocation checks), and Postgres to the database's group alone. DNS and NTP go to the VPC's
# own resolver and time service, which security groups do not filter.
resource "aws_vpc_security_group_egress_rule" "server_https" {
  security_group_id = aws_security_group.server.id
  description       = local.security_group_descriptions.server_out_tls
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "server_http" {
  security_group_id = aws_security_group.server.id
  description       = local.security_group_descriptions.server_out_http
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_vpc_security_group_egress_rule" "server_database" {
  security_group_id            = aws_security_group.server.id
  description                  = local.security_group_descriptions.server_database
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.database.id
}

# The database accepts 5432 from the server's group and nothing else, and starts nothing.
resource "aws_security_group" "database" {
  name        = "wedding-database"
  description = local.security_group_descriptions.database
  vpc_id      = aws_vpc.main.id

  tags = { Name = "wedding-database" }
}

resource "aws_vpc_security_group_ingress_rule" "database_from_server" {
  security_group_id            = aws_security_group.database.id
  description                  = local.security_group_descriptions.database_in
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.server.id
}
