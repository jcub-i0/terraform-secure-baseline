"""Verify and freeze the gate and independent catalog used by one admission."""

from dataclasses import dataclass, field
from decimal import Decimal
import hashlib
import json
import re

from catalog import InvalidCatalog, JobCatalog, load_catalog


CATALOG_KEY = "catalog:v1:current"
GATE_FIELDS = frozenset("""
    pk schema_version record_type state admission_generation catalog_sha256 execution_ledger_arn
    scope initialization_id tables revision approval_binding closure last_decision updated_at
""".split())
_BINDING_FIELDS = frozenset("""
    foundation deployment_operation_id deployment_binding_sha256 deployment_workflow_sha
    source_revision application_target_sha256 promotion_sha256 package admission_generation
    catalog_sha256 qualification_reference
""".split())
_CATALOG_FIELDS = set("""
    pk schema_version record_type state admission_generation catalog_sha256 execution_ledger_arn
    initialization_id gate_revision catalog_json approval_sha256 proof_sha256
""".split())


def _integer(value):
    # DynamoDB numbers in the control records are integers. Match the protected
    # controller's canonical JSON, including UTF-8 and nested publication versions.
    if isinstance(value, Decimal) and value == value.to_integral_value():
        return int(value)
    raise ValueError("Invalid control record number.")


def _digest(value):
    body = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"),
                      allow_nan=False, default=_integer)
    return hashlib.sha256(body.encode("utf-8")).hexdigest()


def _is_digest(value, length=64):
    return isinstance(value, str) and re.fullmatch(f"[0-9a-f]{{{length}}}", value) is not None


def _text(value):
    return isinstance(value, str) and bool(value.strip())


def valid_reference(value):
    return (isinstance(value, dict) and set(value) == {"uri", "sha256"}
            and _text(value["uri"]) and _is_digest(value["sha256"]))


def valid_binding(value):
    """Shared storage contract. Earlier bindings remain inspectable and closable."""
    if not isinstance(value, dict) or set(value) - {"proof_sha256"} != _BINDING_FIELDS:
        return False
    package = value["package"]
    return (all(_is_digest(value[key]) for key in (
                "deployment_operation_id", "deployment_binding_sha256", "application_target_sha256",
                "promotion_sha256", "catalog_sha256"))
            and ("proof_sha256" not in value or _is_digest(value["proof_sha256"]))
            and _is_digest(value["source_revision"], 40) and _is_digest(value["deployment_workflow_sha"], 40)
            and _text(value["admission_generation"]) and valid_reference(value["qualification_reference"])
            and isinstance(package, dict) and set(package) == {"bucket", "key", "version_id", "sha256"}
            and all(_text(package[k]) for k in ("bucket", "key", "version_id"))
            and package["version_id"] != "null" and _is_digest(package["sha256"]))


def _valid_foundation(foundation, gate_table_arn):
    # Admission uses DynamoDB numbers. Keep this stricter than the historical
    # storage contract so a bad publication never prevents emergency closure.
    def positive_integer(value):
        return isinstance(value, Decimal) and value >= 1 and value == value.to_integral_value()

    if (not isinstance(foundation, dict) or set(foundation) != {"eligibility_epoch", "publication"}
            or not positive_integer(foundation["eligibility_epoch"])):
        return False
    publication = foundation["publication"]
    if not isinstance(publication, dict) or set(publication) != {
        "name", "arn", "version", "foundation_revision", "raw_value_sha256", "terraform_value_sha256",
    }:
        return False
    _, partition, _, region, account, _ = gate_table_arn.split(":", 5)
    name = publication["name"]
    return (isinstance(name, str) and re.fullmatch(r"/[a-zA-Z0-9_.-]+(?:/[a-zA-Z0-9_.-]+)*", name) is not None
            and publication["arn"] == f"arn:{partition}:ssm:{region}:{account}:parameter{name}"
            and positive_integer(publication["version"])
            and _is_digest(publication["foundation_revision"], 40)
            and _is_digest(publication["raw_value_sha256"])
            and _is_digest(publication["terraform_value_sha256"]))


def approval_check(table, item):
    # The complete, validated low-level item is also the expected duplicate
    # snapshot. Use aliases for all names, including DynamoDB reserved words.
    return {"ConditionCheck": {
        "TableName": table, "Key": {"pk": item["pk"]},
        "ConditionExpression": " AND ".join(f"#{key} = :{key}" for key in sorted(item)),
        "ExpressionAttributeNames": {"#" + key: key for key in item},
        "ExpressionAttributeValues": {":" + key: value for key, value in item.items()},
    }}


@dataclass(frozen=True)
class ApprovedCatalog:
    catalog: JobCatalog = field(repr=False)
    gate_table_arn: str
    ledger_table_arn: str
    items_json: str = field(repr=False)

    def items(self):
        """Return fresh low-level gate and catalog items without exposing mutable state."""
        return json.loads(self.items_json)


def verify_approval(gate_item, catalog_item, *, gate_key, gate_table_arn, ledger_table_arn,
                    application_id, environment, catalog_approvals):
    """Load only catalog bytes approved for the same open gate and protected scope."""
    from boto3.dynamodb.types import TypeDeserializer, TypeSerializer

    decode = TypeDeserializer().deserialize
    encode = TypeSerializer().serialize
    gate = decode({"M": gate_item})
    row = decode({"M": catalog_item})
    # Reject ambiguous AttributeValues instead of trusting the first type tag.
    if (encode(gate) != {"M": gate_item} or encode(row) != {"M": catalog_item}
            or set(gate) != GATE_FIELDS or set(row) != _CATALOG_FIELDS
            or gate_item["schema_version"] != {"N": "1"} or catalog_item["schema_version"] != {"N": "1"}
            or gate["pk"] != gate_key or row["pk"] != CATALOG_KEY
            or gate["record_type"] != "GATE" or row["record_type"] != "APPROVED_CATALOG"
            or gate["state"] != "OPEN" or gate["closure"] is not None or row["state"] != "APPROVED"):
        raise InvalidCatalog("Admission is not approved.")

    region, account = gate_table_arn.split(":")[3:5]
    tables = gate["tables"]
    decision = gate["last_decision"]
    if (gate["scope"] != {"application_id": application_id, "environment": environment,
                         "region": region, "account_id": account}
            or not _text(gate["updated_at"]) or not isinstance(decision, dict)
            or set(decision) != {"decision_id", "reference"} or not _is_digest(decision["decision_id"])
            or not valid_reference(decision["reference"])
            or gate_table_arn == ledger_table_arn or gate["execution_ledger_arn"] != ledger_table_arn
            or not isinstance(tables, dict) or set(tables) != {"gate", "ledger"}
            or any(not isinstance(tables[name], dict) or set(tables[name]) != {"table_arn", "table_id"}
                   or tables[name]["table_arn"] != arn or not _text(tables[name]["table_id"])
                   for name, arn in (("gate", gate_table_arn), ("ledger", ledger_table_arn)))):
        raise InvalidCatalog("Admission scope changed.")

    binding = gate["approval_binding"]
    if (not _is_digest(gate["initialization_id"]) or not _is_digest(row["proof_sha256"])
            or not isinstance(gate["revision"], Decimal) or _integer(gate["revision"]) < 1
            or gate_item["revision"] != catalog_item["gate_revision"]
            or any(gate[key] != row[key] for key in (
                "initialization_id", "execution_ledger_arn", "admission_generation", "catalog_sha256"))
            or not valid_binding(binding) or not _valid_foundation(binding["foundation"], gate_table_arn)
            or row["approval_sha256"] != _digest(binding)
            or binding.get("proof_sha256") != row["proof_sha256"]
            or binding.get("catalog_sha256") != row["catalog_sha256"]
            or binding.get("admission_generation") != row["admission_generation"]):
        raise InvalidCatalog("Catalog approval changed.")

    catalog = load_catalog(row["catalog_json"], **catalog_approvals)
    if (catalog.source_sha256 != row["catalog_sha256"]
            or catalog.admission_generation != row["admission_generation"]
            or (catalog.application_id, catalog.environment) != (application_id, environment)):
        raise InvalidCatalog("Catalog contents changed.")
    return ApprovedCatalog(catalog, gate_table_arn, ledger_table_arn,
                           json.dumps([gate_item, catalog_item], sort_keys=True, separators=(",", ":")))
