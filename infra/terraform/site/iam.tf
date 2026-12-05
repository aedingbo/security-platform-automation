# Lets automation reach the servers through AWS Systems Manager (no RDP or open ports needed).

resource "aws_iam_role" "ssm" {
  name_prefix = "${lower(var.site_name)}-ssm-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ssm" {
  name_prefix = "${lower(var.site_name)}-ssm-"
  role        = aws_iam_role.ssm.name
}
