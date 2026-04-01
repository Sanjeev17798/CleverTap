terraform {
  backend "s3" {
    bucket         = "tf-state-bucket"
    key            = "dev/eks/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "tf-locks"
    encrypt        = true
  }
}