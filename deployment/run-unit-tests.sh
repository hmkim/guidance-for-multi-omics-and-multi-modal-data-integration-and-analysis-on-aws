#!/bin/bash
#
# This assumes all of the OS-level configuration has been completed and git repo has already been cloned
#
# This script should be run from the repo's deployment directory
# cd deployment
# ./run-unit-tests.sh
#
# Checks the CloudFormation sources and the setup/teardown scripts without
# needing AWS credentials. Before the S3 Tables + VEP rewiring this script
# printed two banners and exited 0 without asserting anything, so a broken
# template still produced a green run.
#
# Requires: python3 with pyyaml. cfn-lint is used if present.

set -uo pipefail

# Get reference for all important folders
template_dir="$PWD"
source_dir="$template_dir/../source"
PYTHON="${PYTHON:-python3}"
FAILED=0

step() { echo; echo "------------------------------------------------------------------------------"; echo "$*"; echo "------------------------------------------------------------------------------"; }
note_fail() { echo "  FAILED: $*" >&2; FAILED=1; }

if ! "$PYTHON" -c "import yaml" 2>/dev/null; then
  echo "ERROR: $PYTHON cannot import 'yaml'." >&2
  echo "       pip install pyyaml   (or: PYTHON=/path/to/venv/bin/python $0)" >&2
  exit 1
fi

# Shared helpers for the checks below. Two things trip up any naive check of
# these particular files:
#   * the rewiring left comments explaining what was removed, so a plain
#     substring search for a removed name matches its own tombstone comment;
#   * !Sub / !GetAtt are short-form tags, so a SafeLoader that discards unknown
#     tags turns "TemplatePath: !Sub SourceStageOutput::x.yml" into None.
HELPERS_DIR=$(mktemp -d)
trap 'rm -rf "$HELPERS_DIR"' EXIT
cat > "$HELPERS_DIR/cfnhelp.py" <<'PY'
import re
import yaml


def load(path):
    """Parse a CFN template, keeping short-form intrinsics' arguments."""
    class L(yaml.SafeLoader):
        pass

    def keep(loader, suffix, node):
        if isinstance(node, yaml.ScalarNode):
            return loader.construct_scalar(node)
        if isinstance(node, yaml.SequenceNode):
            return loader.construct_sequence(node, deep=True)
        return loader.construct_mapping(node, deep=True)

    L.add_multi_constructor('!', keep)
    with open(path) as f:
        return yaml.load(f, Loader=L)


def code(path):
    """File text with comments stripped, so tombstone comments don't match."""
    out = []
    for line in open(path):
        if re.match(r'\s*#', line):
            continue
        out.append(re.sub(r'\s+#.*$', '', line.rstrip('\n')))
    return '\n'.join(out)
PY
export PYTHONPATH="$HELPERS_DIR${PYTHONPATH:+:$PYTHONPATH}"

step "[Test] CloudFormation templates parse"
"$PYTHON" - "$source_dir" <<'PY' || note_fail "template parsing"
import sys, os
from cfnhelp import load

src = sys.argv[1]
templates = [
    "GenomicsAnalysisPipe/pipe_cfn.yml",
    "GenomicsAnalysisCode/code_cfn.yml",
    "GenomicsAnalysisCode/s3tables_cfn.yml",
    "GenomicsAnalysisCode/vep_cfn.yml",
    "GenomicsAnalysisCode/quicksight_cfn.yml",
    "GenomicsAnalysisZone/zone_cfn.yml",
    "setup_cfn.yml",
    "TCIA_etl.yaml",
]
rc = 0
for t in templates:
    p = os.path.join(src, t)
    if not os.path.isfile(p):
        print(f"  MISSING {t}")
        rc = 1
        continue
    try:
        d = load(p)
        print(f"  OK {t} ({len(d.get('Resources') or {})} resources)")
    except Exception as e:
        print(f"  BAD {t}: {e}")
        rc = 1
sys.exit(rc)
PY

step "[Test] the retired HealthOmics analytics stores are fully removed"
"$PYTHON" - "$source_dir" <<'PY' || note_fail "retired store references remain"
import sys, os, re
from cfnhelp import code

src = sys.argv[1]
rc = 0

# The Variant and Annotation Stores closed to new customers on 2025-11-07.
# Any leftover reference means the pipeline still tries to build or deploy them.
gone = [
    "GenomicsAnalysisCode/omics_cfn.yml",
    "GenomicsAnalysisCode/omicsresources_buildspec.yml",
    "GenomicsAnalysisCode/resources/omics/create_variant_store_lambda.py",
    "GenomicsAnalysisCode/resources/omics/create_annotation_store_lambda.py",
    "GenomicsAnalysisCode/resources/omics/create_reference_store_lambda.py",
    "GenomicsAnalysisCode/resources/omics/import_variant_lambda.py",
    "GenomicsAnalysisCode/resources/omics/import_annotation_lambda.py",
    "GenomicsAnalysisCode/resources/omics/import_reference_lambda.py",
]
for f in gone:
    if os.path.exists(os.path.join(src, f)):
        print(f"  STILL PRESENT {f}")
        rc = 1
    else:
        print(f"  OK removed {f}")

pipe = code(os.path.join(src, "GenomicsAnalysisPipe/pipe_cfn.yml"))
dangling = 0
for pat, why in [
    (r"omicsresources_buildspec\.yml", "buildspec for the deleted store Lambdas"),
    (r"omics_cfn\.yml",               "deleted template"),
    (r"CodeBuildOmicsResourcesProject", "deleted CodeBuild project"),
    (r"OmicsApiModels",               "boto3 model layer for the retired stores"),
    (r"-Omics/\*",                    "deleted stack in an IAM resource ARN"),
]:
    if re.search(pat, pipe):
        print(f"  DANGLING pipe_cfn.yml references {pat} ({why})")
        rc = 1
        dangling += 1
if not dangling:
    print("  OK pipe_cfn.yml has no dangling references to the deleted resources")
sys.exit(rc)
PY

step "[Test] pipeline deploys the S3 Tables and VEP stacks correctly"
"$PYTHON" - "$source_dir" <<'PY' || note_fail "pipeline wiring"
import sys, os
from collections import defaultdict
from cfnhelp import load

src = sys.argv[1]
d = load(os.path.join(src, "GenomicsAnalysisPipe/pipe_cfn.yml"))
stages = {s["Name"]: s for s in d["Resources"]["CodePipeline"]["Properties"]["Stages"]}
actions = {a["Name"]: a for a in stages["CreateStack"]["Actions"]}
rc = 0

for name, template in [("CreateVepStack", "vep_cfn.yml"),
                       ("CreateS3TablesStack", "s3tables_cfn.yml")]:
    if name not in actions:
        print(f"  MISSING action {name}")
        rc = 1
        continue
    got = str(actions[name]["Configuration"]["TemplatePath"])
    if template not in got:
        print(f"  {name} points at {got!r}, expected {template}")
        rc = 1
    else:
        print(f"  OK {name} -> {template}")

# The VEP stack registers the workflow and stages the offline cache; the
# S3 Tables stack loads the annotated output. Equal RunOrder would race them.
if "CreateVepStack" in actions and "CreateS3TablesStack" in actions:
    vep = actions["CreateVepStack"]["RunOrder"]
    s3t = actions["CreateS3TablesStack"]["RunOrder"]
    if not vep < s3t:
        print(f"  VEP RunOrder {vep} must be < S3 Tables RunOrder {s3t}")
        rc = 1
    else:
        print(f"  OK VEP (RunOrder {vep}) runs before S3 Tables (RunOrder {s3t})")

# Two actions sharing a RunOrder run in parallel, which is only correct when
# they are genuinely independent.
by_order = defaultdict(list)
for a in stages["CreateStack"]["Actions"]:
    by_order[a["RunOrder"]].append(a["Name"])
for order, names in sorted(by_order.items()):
    if len(names) > 1:
        print(f"  NOTE RunOrder {order} runs in parallel: {', '.join(names)}")

# Every template the pipeline deploys has to exist in the committed source.
for a in stages["CreateStack"]["Actions"]:
    tp = a["Configuration"].get("TemplatePath")
    if not tp:
        continue
    fname = str(tp).split("::")[-1]
    for _root, _dirs, files in os.walk(src):
        if fname in files:
            break
    else:
        print(f"  {a['Name']} deploys {fname}, which is not in source/")
        rc = 1
sys.exit(rc)
PY

step "[Test] IAM permissions cover the new resource types"
"$PYTHON" - "$source_dir" <<'PY' || note_fail "IAM permissions"
import sys, os

src = sys.argv[1]
raw = open(os.path.join(src, "GenomicsAnalysisPipe/pipe_cfn.yml")).read()
rc = 0

# CloudFormation creates these on the pipeline role's behalf, so a missing
# action surfaces only as an AccessDenied partway through a deploy.
needed = [
    "s3tables:CreateTableBucket", "s3tables:CreateNamespace", "s3tables:CreateTable",
    "omics:CreateWorkflow", "omics:DeleteWorkflow",
    "ecr:CreateRepository",
    "codebuild:CreateProject",
    "events:PutRule",
    "lakeformation:RegisterResource",
    "glue:CreateCatalog",
]
for action in needed:
    if action in raw:
        print(f"  OK {action}")
    else:
        print(f"  MISSING {action}")
        rc = 1

# The S3 Tables and VEP stacks name their IAM roles and Lambdas from a
# LOWERCASE prefix (the same prefix builds S3 bucket ARNs, and bucket names
# cannot be uppercase). IAM ARN matching is case-sensitive, so the pipeline
# role must allow the lowercase form too or those creations are denied.
for kind in ["role", "function"]:
    if f":{kind}/${{ResourcePrefixLowercase}}" in raw or f":{kind}:${{ResourcePrefixLowercase}}" in raw:
        print(f"  OK lowercase-prefixed {kind} ARNs allowed")
    else:
        print(f"  MISSING lowercase-prefixed {kind} ARN "
              f"(stacks would fail: IAM matching is case-sensitive)")
        rc = 1
sys.exit(rc)
PY

step "[Test] no bulk artifact is staged that nothing reads"
"$PYTHON" - "$source_dir" "$template_dir" <<'PY' || note_fail "orphaned bulk artifacts"
import sys, os, re
from cfnhelp import code, load

src, dep = sys.argv[1], sys.argv[2]
setup = code(os.path.join(src, "setup.sh"))
rc = 0

# Staging these four cost 3.16 GiB per deployment for data nobody read once
# omics_cfn.yml went away with the retired HealthOmics stores. They are checked
# by prefix rather than by filename: what makes them dead is that no consumer
# targets the data-lake prefix, so a re-added copy under any filename is the
# same bug.
#
# cfnhelp.code() strips comments, so the tombstones in setup.sh explaining the
# removal do not match here.
DEAD = {
    "references/hg38/": "GRCh38 FASTA, 3.03 GiB",
    "variants/1kg/": "1000 Genomes chr22 VCF, 66 MiB",
    "variants/vcf/": "sample VCF, 9.8 MiB",
    "annotation/clinvar/": "whole-genome ClinVar, 56 MiB",
}
for prefix, what in DEAD.items():
    if prefix in setup:
        print(f"  setup.sh stages {prefix} again ({what}); nothing reads it -- "
              f"see copy_test_data")
        rc = 1
    else:
        print(f"  OK setup.sh does not stage {prefix}")

# The publish step must not carry them forward either, or the next release pays
# the copy cost even though no deployment consumes it.
for f in ["copy-static-files.sh", "build-s3-dist.sh"]:
    body = code(os.path.join(dep, f))
    back = [p for p in DEAD if p in body]
    if back:
        print(f"  {f} publishes {', '.join(back)} again")
        rc = 1
    else:
        print(f"  OK {f} publishes none of them")

# The claim above -- "nothing reads it" -- is what makes the removal safe, so
# assert it instead of trusting the comment. Every Glue crawler S3 target must
# stay under a prefix the TCGA/TCIA ETL owns; a crawler pointed at /variants or
# /references would mean the data has to come back.
def flat(v):
    """Path is a !Join, so cfnhelp.load() leaves a nested [delimiter, [parts]].
    Flatten to the joined string; !Ref parts stay as their logical name, which
    is enough to tell which prefix the crawler points at."""
    if isinstance(v, str):
        return v
    if isinstance(v, dict):
        return "".join(flat(x) for x in v.values())
    if isinstance(v, (list, tuple)):
        return "".join(flat(x) for x in v)
    return str(v)


targets = []
for f in ["GenomicsAnalysisCode/TCIA_etl.yaml", "TCIA_etl.yaml"]:
    p = os.path.join(src, f)
    if not os.path.isfile(p):
        continue
    for r in (load(p).get("Resources") or {}).values():
        if r.get("Type") != "AWS::Glue::Crawler":
            continue
        for t in (r.get("Properties", {}).get("Targets", {}).get("S3Targets") or []):
            targets.append(flat(t.get("Path", "")))

if not targets:
    print("  found no Glue crawler S3 targets; the check below proves nothing")
    rc = 1
else:
    stray = [t for t in targets
             if not re.search(r"/(tcga-[a-z]+|tcia-metadata)$", t)]
    if stray:
        print(f"  crawler targets outside /tcga-* and /tcia-metadata: {stray}. "
              f"If one of these needs a bulk artifact, restore its staging.")
        rc = 1
    else:
        print(f"  OK all {len(targets)} crawler S3 targets are TCGA/TCIA prefixes")

# And the TCGA/TCIA zips those crawlers do read must still be staged. Trimming
# 3.16 GiB is only a win if it did not take a live input with it.
zips = ["tcga-clinical.zip", "tcga-cnv.zip", "tcga-expression.zip",
        "tcga-mutation.zip", "tcia-metadata.zip", "tcga-summary.zip"]
gone = [z for z in zips if z not in setup]
if gone:
    print(f"  setup.sh no longer stages {', '.join(gone)}, but crawlers read them")
    rc = 1
else:
    print(f"  OK setup.sh still stages all {len(zips)} TCGA/TCIA zips")
sys.exit(rc)
PY

step "[Test] buildspecs declare nothing their CodeBuild image cannot provide"
"$PYTHON" - "$source_dir" <<'PY' || note_fail "buildspec / image mismatch"
import sys, os, re

import yaml

src = sys.argv[1]
path = os.path.join(src, "GenomicsAnalysisCode", "copyresources_buildspec.yml")
with open(path) as f:
    buildspec = yaml.safe_load(f)

rc = 0
phases = buildspec.get("phases") or {}
if phases.get("install"):
    print("  copyresources_buildspec.yml declares an install phase even though "
          "the copy job only needs the AWS CLI baked into standard:5.0")
    rc = 1
else:
    print("  OK copyresources_buildspec.yml has no unnecessary install phase")

raw = open(path).read()
active = "\n".join(
    line for line in raw.splitlines()
    if not line.lstrip().startswith("#")
)
for unsupported in ["apt-key", "apt-get", "python: 3.8"]:
    if unsupported in active:
        print(f"  copyresources_buildspec.yml still declares {unsupported}")
        rc = 1
    else:
        print(f"  OK copyresources_buildspec.yml does not declare {unsupported}")

commands = "\n".join((phases.get("build") or {}).get("commands") or [])
if "aws s3 sync ./resources" in commands:
    print("  OK CopyResources retains its S3 sync build command")
else:
    print("  copyresources_buildspec.yml lost its S3 sync build command")
    rc = 1

sys.exit(rc)
PY

step "[Test] setup.sh stages assets and teardown.sh removes both new stacks"
"$PYTHON" - "$source_dir" <<'PY' || note_fail "setup/teardown scripts"
import sys, os, re
from cfnhelp import code

src = sys.argv[1]
setup = code(os.path.join(src, "setup.sh"))
teardown = code(os.path.join(src, "teardown.sh"))
rc = 0

# The stacks read these at CREATE time, so staging must happen before the
# commit that triggers the pipeline.
for asset in ["vep-offline-workflow.zip", "pyiceberg_layer.zip",
              "na12_chr22.vcf.gz", "clinvar_chr22.vcf.gz",
              "vep_cache_homo_sapiens_114_GRCh38_chr22.tar.gz"]:
    if asset in setup:
        print(f"  OK setup.sh stages {asset}")
    else:
        print(f"  MISSING setup.sh does not stage {asset}")
        rc = 1

stage_pos = setup.find("copy_genomics_assets \"${artifact_bucket}\"")
commit_pos = setup.find("clone_and_commit \"${pipe_stackname}\"")
if stage_pos == -1 or commit_pos == -1:
    print("  could not locate the staging / commit calls in setup.sh")
    rc = 1
elif stage_pos > commit_pos:
    print("  assets are staged AFTER the commit that triggers the pipeline; "
          "the stacks would be created before their inputs exist")
    rc = 1
else:
    print("  OK assets are staged before the pipeline-triggering commit")

for name in ["${RESOURCE_PREFIX}-S3Tables", "${RESOURCE_PREFIX}-Vep"]:
    if name in teardown:
        print(f"  OK teardown.sh handles {name}")
    else:
        print(f"  MISSING teardown.sh does not delete {name}")
        rc = 1

if re.search(r"\$\{RESOURCE_PREFIX\}-Omics", teardown):
    print("  teardown.sh still deletes the removed -Omics stack")
    rc = 1

# The table bucket OUTLIVES the stack on purpose: its custom resource logs
# "bucket preserved" and returns without deleting, so a stack delete alone
# leaves it -- and its Iceberg storage cost -- behind.
if "delete-table-bucket" in teardown:
    print("  OK teardown.sh deletes the preserved S3 Tables bucket")
else:
    print("  MISSING teardown.sh leaves the S3 Table bucket behind "
          "(its custom resource preserves it on stack delete)")
    rc = 1

# AWS::ECR::Repository has no EmptyOnDelete here, so a repo holding the
# pushed VEP image blocks stack deletion.
if re.search(r"ecr delete-repository.*--force", teardown):
    print("  OK teardown.sh force-deletes the non-empty VEP ECR repository")
else:
    print("  MISSING teardown.sh does not force-delete the ECR repository "
          "(a non-empty repo blocks stack deletion)")
    rc = 1
sys.exit(rc)
PY

step "[Test] copied templates match the workshop repo"
# s3tables_cfn.yml and vep_cfn.yml are byte copies of the workshop repo's
# static/cfn/ templates and nothing regenerates them, so drift is silent.
"$PYTHON" "$template_dir/check_template_copies.py" || note_fail "template copies drifted"

step "[Test] cfn-lint"
if command -v cfn-lint >/dev/null 2>&1; then
  for f in "$source_dir"/GenomicsAnalysisPipe/pipe_cfn.yml \
           "$source_dir"/GenomicsAnalysisCode/s3tables_cfn.yml \
           "$source_dir"/GenomicsAnalysisCode/vep_cfn.yml; do
    n=$(cfn-lint "$f" 2>&1 | grep -cE '^E[0-9]')
    echo "  $(basename "$f"): $n error(s)"
    # pipe_cfn.yml carries one pre-existing E3001 (a Description on
    # SourceEventRole) that predates the S3 Tables work.
    limit=0
    [ "$(basename "$f")" = "pipe_cfn.yml" ] && limit=1
    if [ "$n" -gt "$limit" ]; then
      cfn-lint "$f" 2>&1 | grep -E '^E[0-9]' | head
      note_fail "cfn-lint $(basename "$f")"
    fi
  done
else
  echo "  SKIP: cfn-lint not installed (pip install cfn-lint)"
fi

echo
if [ "$FAILED" -eq 0 ]; then
  echo "== ALL CHECKS PASSED =="
else
  echo "== FAILURES ABOVE ==" >&2
fi
exit "$FAILED"
