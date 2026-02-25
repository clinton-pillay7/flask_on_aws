terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

############################
# VARIABLES
############################

variable "region" {
  default = "us-east-1"
}

variable "instance_type" {
  default = "c7i-flex.large"
}

variable "key_name" {
  default = "kube_1"
}

variable "db_password" {
  description = "Database password"
  type        = string
  sensitive   = true
}

variable "db_username" {
  default = "admin"
}

############################
# PROVIDER
############################

provider "aws" {
  region = var.region
}

############################
# DATA SOURCES
############################

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["amzn2-ami-hvm-*-x86_64-gp2"]
  }
}

############################
# SECURITY GROUPS
############################

resource "aws_security_group" "ec2_sg" {
  name   = "flask-ec2-sg"
  vpc_id = data.aws_vpc.default.id

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    description = "SSH"
    from_port   = 30007
    to_port     = 30007
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "Flask App"
    from_port   = 5000
    to_port     = 5000
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "rds_sg" {
  name   = "flask-rds-sg"
  vpc_id = data.aws_vpc.default.id

  ingress {
    description     = "MySQL from EC2 only"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.ec2_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

############################
# EC2 INSTANCE
############################

resource "aws_instance" "flask_ec2" {
  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = var.instance_type
  key_name                    = var.key_name
  associate_public_ip_address = true
  vpc_security_group_ids      = [aws_security_group.ec2_sg.id]

  user_data = <<-EOF
              #!/bin/bash
              yum update -y
              amazon-linux-extras enable docker
              yum install -y docker conntrack curl git -y
              systemctl start docker
              systemctl enable docker
              usermod -aG docker ec2-user

              # Install kubectl
              curl -LO "https://dl.k8s.io/release/v1.35.0/bin/linux/amd64/kubectl"
              chmod +x kubectl
              mv kubectl /usr/local/bin/

              # Install Minikube
              curl -LO https://storage.googleapis.com/minikube/releases/latest/minikube-linux-amd64
              install minikube-linux-amd64 /usr/local/bin/minikube

              # Start Minikube headless 
              #minikube start --driver=docker --force --embed-certs --wait=all

              su - ec2-user -c "bash -lc 'minikube start --driver=docker'"
              # Ensure kubeconfig exists 
              export KUBECONFIG=/home/ec2-user/.kube/config

              # Deployment manifest
              cat <<EOT > /home/ec2-user/deployment.yaml
              apiVersion: apps/v1
              kind: Deployment
              metadata:
                name: flask-crud-deployment
              spec:
                replicas: 2
                selector:
                  matchLabels:
                    app: flask-crud
                template:
                  metadata:
                    labels:
                      app: flask-crud
                  spec:
                    containers:
                    - name: flask-crud-container
                      image: clintonpillay7/flask-crud-app:latest
                      ports:
                      - containerPort: 5000
                      env:
                      - name: DB_HOST
                        value: "${aws_db_instance.flask_rds.address}"
                      - name: DB_USER
                        value: "${var.db_username}"
                      - name: DB_PASSWORD
                        value: "${var.db_password}"
                      - name: DB_NAME
                        value: "appdb"
              EOT

              # Service manifest
              cat <<EOT > /home/ec2-user/service.yaml
                apiVersion: v1
                kind: Service
                metadata:
                  name: flask-crud-service
                spec:
                  selector:
                    app: flask-crud
                  ports:
                    - protocol: TCP
                      port: 5000
                      targetPort: 5000
                      nodePort: 30007
                  type: NodePort
              EOT

              # Job manifest to init DB schema
              cat <<EOT > /home/ec2-user/job.yaml
              apiVersion: batch/v1
              kind: Job
              metadata:
                name: init-db-job
              spec:
                template:
                  spec:
                    containers:
                    - name: init-db
                      image: mysql:8.0
                      command: ["sh", "-c"]
                      args:
                        - >
                          mysql -h ${aws_db_instance.flask_rds.address} -u ${var.db_username} -p${var.db_password} -e "
                          USE ${aws_db_instance.flask_rds.db_name};
                          CREATE TABLE IF NOT EXISTS contacts (
                            id INT AUTO_INCREMENT PRIMARY KEY,
                            name VARCHAR(255) NOT NULL,
                            phone VARCHAR(50) NOT NULL,
                            address VARCHAR(255) NOT NULL
                          );"
                    restartPolicy: Never
              EOT

              # Apply manifests
              kubectl apply -f /home/ec2-user/job.yaml
              kubectl wait --for=condition=complete job/init-db-job --timeout=60s
              kubectl apply -f /home/ec2-user/deployment.yaml
              kubectl apply -f /home/ec2-user/service.yaml
              EOF

  tags = {
    Name = "Flask-EC2"
  }
}

############################
# RDS INSTANCE
############################

resource "aws_db_subnet_group" "rds_subnet_group" {
  name       = "flask-rds-subnet-group"
  subnet_ids = data.aws_subnets.default.ids
}

resource "aws_db_instance" "flask_rds" {
  identifier              = "flask-mysql-db"
  engine                  = "mysql"
  engine_version          = "8.0"
  instance_class          = "db.t3.micro"
  allocated_storage       = 20
  db_name                 = "appdb"
  username                = var.db_username
  password                = var.db_password
  db_subnet_group_name    = aws_db_subnet_group.rds_subnet_group.name
  vpc_security_group_ids  = [aws_security_group.rds_sg.id]
  skip_final_snapshot     = true
  deletion_protection     = false
}

############################
# OUTPUTS
############################

output "ec2_public_ip" {
  value = aws_instance.flask_ec2.public_ip
}

output "rds_endpoint" {
  value = aws_db_instance.flask_rds.address
}
