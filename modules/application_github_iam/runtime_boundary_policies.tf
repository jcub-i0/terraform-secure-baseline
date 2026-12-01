# These documents come from protected account-bootstrap configuration, never
# application state or ordinary application CI. Use aws_iam_policy_document in
# the calling configuration to describe each independently approved ceiling.
data "aws_iam_policy_document" "runtime_boundary" {
  for_each = var.runtime_roles

  source_policy_documents = [each.value.boundary_policy_json]
}

resource "aws_iam_policy" "runtime_boundary" {
  for_each = var.runtime_roles

  name   = "${each.key}-boundary"
  path   = "/application-runtime/"
  policy = data.aws_iam_policy_document.runtime_boundary[each.key].json
  tags   = local.tags
}
