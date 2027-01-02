# RDS for PostgreSQL 18: one db.t4g.micro in one zone, in the private subnets, reachable on
# 5432 from the server's security group only (network.tf), and only over TLS.

resource "aws_db_subnet_group" "main" {
  name        = "wedding"
  description = "The two private subnets; RDS needs two zones even for one instance"
  subnet_ids  = aws_subnet.private[*].id
}

# Sets one thing, `rds.force_ssl`, which RDS for PostgreSQL 15 and later already defaults to
# on: written here so no change to the group can turn it off unseen. Nothing else is set, so
# the site never needs a parameter changed while guests use it.
#
# Every parameter here is `pending-reboot`, so a change reaches the database only at a reboot
# the owner chooses, when no guest is using the site (README.md, "Changing a database
# parameter"). A dynamic parameter applied at once is a reload of every session, and when the
# setting is one Postgres reports to clients, such as TimeZone, DateStyle or
# default_transaction_read_only, each session is sent the new value: pg.zig can end the server
# if that message arrives between a failed statement's error and its ReadyForQuery
# (upstream-bugs.md). A reboot instead closes every connection: each the pool held fails one
# request with a 500 and is replaced. Moving the instance to another parameter group needs a
# reboot too.
resource "aws_db_parameter_group" "main" {
  name        = "wedding-postgres18"
  family      = "postgres18"
  description = "wedding: rds.force_ssl on, and nothing else"

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }
}

resource "aws_db_instance" "main" {
  identifier     = "wedding"
  engine         = "postgres"
  engine_version = "18"
  # Minor versions only, in the maintenance window below: a reboot of a few minutes at 3 or 4
  # in the morning, Eastern, on a Tuesday. A major version never changes without the owner.
  auto_minor_version_upgrade  = true
  allow_major_version_upgrade = false
  instance_class              = "db.t4g.micro"

  allocated_storage     = 20
  max_allocated_storage = 0
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = "wedding"
  username = "wedding"
  port     = 5432
  # The master password, from parameters.tf, sent only when its version changes and never kept
  # in the state. It and /wedding/prod/owner-password share that version.
  password_wo         = ephemeral.random_password.owner.result
  password_wo_version = local.secret_versions.owner_password

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.database.id]
  parameter_group_name   = aws_db_parameter_group.main.name
  # The server's zone, so their traffic never crosses zones.
  availability_zone   = var.availability_zones[0]
  multi_az            = false
  publicly_accessible = false
  network_type        = "IPV4"
  # The certificate authority that signs the certificate; it chains to AWS's global bundle,
  # which the server and the operator verify it against.
  ca_cert_identifier = "rds-ca-rsa2048-g1"

  # 7 days of automated backups, so any moment in the week can be restored. The windows are in
  # UTC: 2:00 to 2:30 and Tuesday 3:00 to 3:30 in the morning, Eastern standard time.
  backup_retention_period  = 7
  backup_window            = "07:00-07:30"
  maintenance_window       = "tue:08:00-tue:08:30"
  copy_tags_to_snapshot    = true
  delete_automated_backups = false
  deletion_protection      = true
  # Destroying it, which deletion protection stops until turned off, still leaves a snapshot.
  skip_final_snapshot       = false
  final_snapshot_identifier = "wedding-final"

  # Changes wait for the maintenance window, except the password, which RDS applies at once.
  apply_immediately = false

  performance_insights_enabled        = false
  monitoring_interval                 = 0
  iam_database_authentication_enabled = false

  tags = { Name = "wedding" }
}
