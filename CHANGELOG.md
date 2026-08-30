# Change Log
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2020-07-07
### Added
- initial release

## [1.0.1] - 2020-08-20
### Added
- Removed "Admin" as a key administrator from data catalog encryption key so an "Admin" role is not required to exist in the account for the solution to install and work.

## [2.0.0] - 2022-06-20
### Added
- Added guidance for multi-omics multi-modal analysis using The Cancer Genome Atlas (TCGA) and The Cancer Genome Imaging Atlas (TCIA)

## [3.0.0] - 2023-01-10
### Added
- Added guidance on working with a Reference Store, Variant Store & Annotation Store in Amazon Omics in a multi-modal context.
- Replaced ETL pipelines for Genomics data (1k, clinvar and example VCF) with Amazon Omics 

## [3.0.0] - 2023-04-28
### Added
- Update bucket creation steps to comply with https://aws.amazon.com/about-aws/whats-new/2023/04/amazon-s3-two-security-best-practices-buckets-default/

## [4.0.0] - 2026-07-31
AWS HealthOmics Variant and Annotation stores were closed to new customers on
2025-11-07, so the variant analytics path is rebuilt on Amazon S3 Tables and
Ensembl VEP. Existing store-based deployments are unaffected; new deployments use
the resources below.

### Added
- `vep` stack (`source/GenomicsAnalysisCode/vep_cfn.yml`): an AWS HealthOmics
  Nextflow workflow that runs Ensembl VEP in offline mode against a cache subset
  for chromosome 22, so the run needs no internet access and no VPC
  configuration. The stack can build the VEP container image into Amazon ECR or
  adopt an existing repository.
- `s3tables` stack (`source/GenomicsAnalysisCode/s3tables_cfn.yml`): an Amazon S3
  table bucket holding the `genomic_variants` and `clinvar_variants` Apache
  Iceberg tables under a `variant_analytics` namespace, plus an AWS CodeBuild
  loader that Amazon EventBridge starts when the annotation workflow completes.
  Athena reaches the tables through the federated `s3tablescatalog` catalog.
- `deployment/check_template_copies.py` and `deployment/template-copies.txt`,
  which assert that each template copied between this repository and the
  companion workshop still matches its recorded hash.
- `source/GenomicsAnalysisCode/resources/lambda-assets/`: the two CDK
  custom-resource provider bundles that `s3tables_cfn.yml` loads its
  `framework-onEvent` Lambda code from. The CDK app that synthesised the template
  is not vendored here, so nothing rebuilds them and they are checked in;
  `copyresources_buildspec.yml` syncs `resources/` to the bucket root, which puts
  them at the `lambda-assets/` prefix the template defaults to. Without them
  `CreateS3TablesStack` fails at CREATE, because `TableBucketProvider` carries no
  `Condition` and is created on every deploy.

### Changed
- The pipeline deploys the `vep` stack before the `s3tables` stack, because the
  annotation workflow has to produce its output before the loader can read it.
- The SageMaker runbook notebook queries the Iceberg tables through Athena
  instead of the Omics analytics stores.
- `source/setup.sh` stages the workflow bundle, the PyIceberg Lambda layer, the
  chr22 VCF subsets, and the VEP cache subset before the commit that triggers the
  pipeline.
- `source/teardown.sh` deletes the two new stacks in place of the `Omics` stack,
  and removes the S3 table bucket explicitly, since its custom resource preserves
  it on stack deletion so a rollback cannot destroy loaded variant data. It also
  empties the HealthOmics output bucket first, which otherwise takes the `vep`
  stack to `DELETE_FAILED`, and derives the ECR repository name from the stack
  output rather than assuming the `ensemblorg/ensembl-vep` default — in a shared
  account that default may belong to another workload.

### Removed
- `omics_cfn.yml`, `omicsresources_buildspec.yml`, and the six
  `resources/omics/*_lambda.py` custom resources that created and imported into
  the Reference, Variant, and Annotation stores.
- Staging and publishing of the four bulk artifacts that only those stores read:
  `references/hg38/Homo_sapiens_assembly38.fasta` (3.03 GiB),
  `variants/1kg/ALL.chr22.shapeit2...filtNA.vcf.gz` (66 MiB),
  `annotation/clinvar/clinvar.vcf.gz` (56 MiB) and
  `variants/vcf/variants.vcf.gz` (9.8 MiB). `omics_cfn.yml` named all four as
  parameter defaults, so with it gone nothing reads them: no Glue crawler targets
  `/references`, `/variants` or `/annotation`, and neither the runbook nor the
  workshop content queries them. That takes 3.16 GiB out of every deployment and
  rather more in wall-clock, since `setup.sh` downloaded each file to the
  CodeBuild volume and re-uploaded it — the FASTA alone moved ~6 GiB. The chr22
  inputs the VEP workflow reads instead are staged by `copy_genomics_assets`.
  The objects are untouched in `solutions-$REGION/v3.0.0`; only the four
  `copy_and_upload` calls in `source/setup.sh`, the four `aws s3 cp` lines in
  `deployment/copy-static-files.sh` and the four now-empty `mkdir`s in
  `deployment/build-s3-dist.sh` are gone. The six TCGA/TCIA zips stay, and
  `run-unit-tests.sh` gained a check that keeps it that way.

### Account and Region settings this release depends on
- The `s3tables` stack adds its integration role to the AWS Lake Formation data
  lake administrators list, which is per account and per Region rather than per
  stack. Nothing removes entries from it automatically; `teardown.sh` does not
  touch it, because `put-data-lake-settings` replaces the list wholesale and in a
  shared account it holds other workloads' principals.
- Where the account has Glue Data Catalog encryption at rest enabled with a
  customer-managed key, every Glue call goes through that key. The three roles
  that call Glue are granted `kms:Decrypt` and `kms:GenerateDataKey`, scoped with
  a `kms:ViaService` condition so the grant covers nothing outside Glue. The key
  id is discoverable only at runtime, so `Resource` is `"*"`.
- IAM role names include `${AWS::Region}`, because IAM is a global namespace and
  deploying to a second Region otherwise collides with the first.