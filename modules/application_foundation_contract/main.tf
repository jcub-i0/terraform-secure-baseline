data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

data "aws_ssm_parameter" "foundation" {
  # Read the current publication and compare its version; do not select history
  # or labels to make an obsolete approval appear current.
  name            = var.expected_publication.name
  with_decryption = false

  lifecycle {
    precondition {
      condition = (
        data.aws_caller_identity.current.account_id == var.account_id &&
        data.aws_region.current.region == var.primary_region &&
        var.expected_publication.arn == "arn:${data.aws_partition.current.partition}:ssm:${var.primary_region}:${var.account_id}:parameter${var.expected_publication.name}"
      )
      error_message = "Provider identity and expected parameter ARN must match the protected account, Region, and exact parameter path."
    }

    postcondition {
      condition = (
        self.type == "String" &&
        self.name == var.expected_publication.name &&
        self.arn == var.expected_publication.arn &&
        self.version == var.expected_publication.version
      )
      error_message = "The current String publication must match the approved parameter name, ARN, and AWS version. Obtain a fresh approval after a publication change."
    }

    postcondition {
      # Terraform normalizes Unicode strings. The protected release process
      # must independently hash the exact UTF-8 Value bytes returned by SSM.
      condition     = try(sha256(self.insecure_value) == var.expected_publication.value_sha256, false)
      error_message = "The Terraform value digest does not match the independently expected publication digest."
    }
  }
}
