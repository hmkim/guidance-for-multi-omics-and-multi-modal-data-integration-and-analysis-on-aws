#!/usr/bin/env python3
"""Verify the CFN templates this repo copied from the workshop repo are current.

source/GenomicsAnalysisCode/s3tables_cfn.yml and vep_cfn.yml are byte copies of
the workshop repo's static/cfn/ templates -- ~130 KB of duplicated YAML that no
build step regenerates. The same duplication bit us once already with the
S3 Tables loader (see the workshop's scripts/sync_loader_into_cfn.py): the copy
that deploys drifts from the copy that gets edited, and nothing notices until a
deployment loads the wrong thing.

Two checks, because drift has two directions:

  * The recorded sha256 catches a hand-edit of the copy in THIS repo.
  * Comparing against the workshop repo, when it is available, catches an
    upstream edit that was never propagated here.

  deployment/check_template_copies.py            check (exit 1 on drift)
  deployment/check_template_copies.py --update   re-copy from upstream and
                                                 refresh the manifest

The workshop repo is located via $WORKSHOP_REPO, else a sibling directory of
this repo. Without it, only the recorded-hash check runs; that is the normal
case for anyone who cloned this repo alone, so it is a skip, not a failure.
"""
import argparse
import hashlib
import os
import shutil
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MANIFEST = os.path.join(REPO, "deployment", "template-copies.txt")

# local path in this repo -> path within the workshop repo
COPIES = {
    "source/GenomicsAnalysisCode/s3tables_cfn.yml": "static/cfn/s3tables-cfn-template.yaml",
    "source/GenomicsAnalysisCode/vep_cfn.yml": "static/cfn/vep-workflow-cfn-template.yaml",
}

# deployment/*.template are `cp`s of source/setup_cfn.yml made by
# build-s3-dist.sh (lines 32-33), but they are committed, so they go stale
# whenever setup_cfn.yml changes and nobody re-runs the build. The published
# template is the committed one, so a stale copy ships the wrong description.
GENERATED_FROM = "source/setup_cfn.yml"
GENERATED = [
    "deployment/guidance-for-multi-omics-and-multi-modal-data-integration-and-analysis-on-aws.template",
    "deployment/genomics-tertiary-analysis-and-data-lakes-using-aws-glue-and-amazon-athena.template",
]

# The workshop repo ships its OWN copy of setup_cfn.yml as the template
# participants launch, with build-s3-dist.sh's placeholders already substituted
# for the published bucket. It is a third copy of the same file and drifted for
# two releases: a stale Description that still advertised Amazon Omics, plus
# Runtime python3.8 after the source had moved on. Compare it modulo exactly the
# substitutions the publish step makes, so the check is not defeated by them.
WORKSHOP_PUBLISHED = (
    "static/genomics-tertiary-analysis-and-data-lakes-using-aws-glue-and-amazon-athena.template"
)
PUBLISH_SUBSTITUTIONS = [
    ("S3Bucket: '%%BUCKET_NAME%%'", "S3Bucket: 'aws-genomics-static'"),
    ("KeyPrefix: '%%SOLUTION_NAME%%/%%VERSION%%'",
     "KeyPrefix: 'genomics-tertiary-analysis-and-data-lakes-using-aws-glue-and-amazon-athena/latest'"),
]


def published_form(setup_text):
    """setup_cfn.yml as it should appear in the workshop repo, post-substitution."""
    out = setup_text
    for placeholder, published in PUBLISH_SUBSTITUTIONS:
        out = out.replace(placeholder, published)
    if "%%" in out:
        raise SystemExit(
            "ERROR: unsubstituted %%PLACEHOLDER%% left in the published form; "
            "PUBLISH_SUBSTITUTIONS is out of date with build-s3-dist.sh."
        )
    return out


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def find_workshop_repo():
    env = os.environ.get("WORKSHOP_REPO")
    if env:
        return env if os.path.isdir(env) else None
    sibling = os.path.join(os.path.dirname(REPO), "multimodal-data-analysis-v2")
    return sibling if os.path.isdir(sibling) else None


def read_manifest():
    recorded = {}
    if not os.path.isfile(MANIFEST):
        return recorded
    for line in open(MANIFEST):
        line = line.split("#", 1)[0].strip()
        if line:
            digest, local = line.split(None, 1)
            recorded[local.strip()] = digest
    return recorded


def write_manifest(digests):
    with open(MANIFEST, "w") as f:
        f.write("# sha256 of each CFN template copied from the workshop repo\n")
        f.write("# (multimodal-data-analysis-v2). Regenerate with:\n")
        f.write("#   deployment/check_template_copies.py --update\n")
        for local in sorted(digests):
            f.write(f"{digests[local]}  {local}\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--update", action="store_true",
                    help="copy from the workshop repo and refresh the manifest")
    args = ap.parse_args()

    workshop = find_workshop_repo()
    recorded = read_manifest()
    rc = 0

    if args.update:
        if not workshop:
            print("ERROR: --update needs the workshop repo; set $WORKSHOP_REPO.",
                  file=sys.stderr)
            return 1
        digests = {}
        for local, upstream in COPIES.items():
            src = os.path.join(workshop, upstream)
            dst = os.path.join(REPO, local)
            if not os.path.isfile(src):
                print(f"ERROR: upstream missing: {src}", file=sys.stderr)
                return 1
            shutil.copyfile(src, dst)
            digests[local] = sha256(dst)
            print(f"  copied {upstream} -> {local} ({digests[local][:12]})")
        for local in GENERATED:
            shutil.copyfile(os.path.join(REPO, GENERATED_FROM),
                            os.path.join(REPO, local))
            print(f"  regenerated {local} from {GENERATED_FROM}")

        with open(os.path.join(REPO, GENERATED_FROM)) as f:
            expected = published_form(f.read())
        dst = os.path.join(workshop, WORKSHOP_PUBLISHED)
        with open(dst, "w") as f:
            f.write(expected)
        print(f"  regenerated {WORKSHOP_PUBLISHED} (workshop repo) "
              f"from {GENERATED_FROM}")

        write_manifest(digests)
        print(f"  wrote {os.path.relpath(MANIFEST, REPO)}")
        return 0

    for local, upstream in COPIES.items():
        path = os.path.join(REPO, local)
        if not os.path.isfile(path):
            print(f"  MISSING {local}")
            rc = 1
            continue
        digest = sha256(path)

        if local not in recorded:
            print(f"  UNRECORDED {local} -- run --update to record it")
            rc = 1
        elif recorded[local] != digest:
            print(f"  EDITED IN PLACE {local}")
            print(f"      recorded {recorded[local][:12]}, found {digest[:12]}")
            print(f"      Edit the workshop repo's {upstream} instead, then "
                  f"run --update.")
            rc = 1
        else:
            print(f"  OK {local} matches its recorded hash ({digest[:12]})")

        if workshop:
            src = os.path.join(workshop, upstream)
            if not os.path.isfile(src):
                print(f"  NOTE upstream {upstream} not found in {workshop}")
            elif sha256(src) != digest:
                print(f"  STALE {local} has drifted from {upstream}")
                print(f"      The workshop repo was updated but this copy was "
                      f"not. Run --update.")
                rc = 1
            else:
                print(f"       and matches upstream {upstream}")

    if not workshop:
        print("  SKIP upstream comparison: workshop repo not found "
              "(set $WORKSHOP_REPO to enable)")

    setup_digest = sha256(os.path.join(REPO, GENERATED_FROM))
    for local in GENERATED:
        path = os.path.join(REPO, local)
        if not os.path.isfile(path):
            print(f"  MISSING {local}")
            rc = 1
        elif sha256(path) != setup_digest:
            print(f"  STALE {local} differs from {GENERATED_FROM}")
            print(f"      build-s3-dist.sh copies setup_cfn.yml over it; the "
                  f"committed copy is what gets published. Run --update.")
            rc = 1
        else:
            print(f"  OK {os.path.basename(local)} matches {GENERATED_FROM}")

    if workshop:
        with open(os.path.join(REPO, GENERATED_FROM)) as f:
            expected = published_form(f.read())
        path = os.path.join(workshop, WORKSHOP_PUBLISHED)
        if not os.path.isfile(path):
            print(f"  NOTE workshop copy not found: {WORKSHOP_PUBLISHED}")
        elif open(path).read() != expected:
            print(f"  STALE {WORKSHOP_PUBLISHED} (workshop repo) differs from "
                  f"{GENERATED_FROM}")
            print("      This is the template participants actually launch. "
                  "Run --update.")
            rc = 1
        else:
            print(f"  OK {os.path.basename(WORKSHOP_PUBLISHED)} (workshop repo) "
                  f"matches {GENERATED_FROM}")

    return rc


if __name__ == "__main__":
    sys.exit(main())
