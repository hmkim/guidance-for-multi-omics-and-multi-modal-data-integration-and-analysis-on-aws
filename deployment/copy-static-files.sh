#!/bin/bash -e

AWS_PROFILE=$1

# use profile if 2nd argument provided
if [ $# -eq 1 ]
  then
    AWS_PROFILE=" --profile ${1}"
fi

# Four bulk artifacts are deliberately no longer published here:
#
#   references/hg38/Homo_sapiens_assembly38.fasta                      3.03 GiB
#   variants/1kg/ALL.chr22.shapeit2...filtNA.vcf.gz                    66   MiB
#   annotation/clinvar/clinvar.vcf.gz                                  56   MiB
#   variants/vcf/variants.vcf.gz                                       9.8  MiB
#
# omics_cfn.yml was their only consumer and it is gone with the HealthOmics
# variant and annotation stores. setup.sh no longer stages them, so copying them
# forward each release would move 3.16 GiB per Region for nothing. The chr22
# inputs the VEP workflow reads instead are in the assets/ block below.
#
# They are still in solutions-$REGION/v3.0.0, so a release that needs them back
# only has to restore these four lines. Nothing is deleted from the source
# bucket by this change.

# S3 Tables + VEP assets (replace the HealthOmics Variant/Annotation Stores).
# These are NOT in solutions-$REGION/v3.0.0 -- they are produced by the
# workshop repo's scripts/build-assets.sh, scripts/make_chr22_data.sh and
# scripts/make_chr22_cache.sh, so they are copied from a staging location.
# Set GENOMICS_ASSETS_SOURCE to that location (e.g. s3://my-bucket/assets).
if [ -n "${GENOMICS_ASSETS_SOURCE}" ]; then
  for asset in \
      workflows/nextflow/vep-offline-workflow.zip \
      lambda-layers/pyiceberg_layer.zip \
      na12_chr22.vcf.gz \
      clinvar_chr22.vcf.gz \
      vep/vep_cache_homo_sapiens_114_GRCh38_chr22.tar.gz ; do
    aws s3 cp ${GENOMICS_ASSETS_SOURCE}/${asset} s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/assets/${asset} --copy-props none $AWS_PROFILE
  done
else
  echo "WARNING: GENOMICS_ASSETS_SOURCE is unset, so the VEP workflow zip, the" >&2
  echo "         PyIceberg layer and the chr22 inputs were NOT published." >&2
  echo "         The S3 Tables and VEP stacks will fail to create without them." >&2
fi

aws s3 cp s3://solutions-$REGION/$SOLUTION_NAME/v3.0.0/tcga/tcga-clinical.zip s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/tcga/tcga-clinical.zip --copy-props none $AWS_PROFILE
aws s3 cp s3://solutions-$REGION/$SOLUTION_NAME/v3.0.0/tcga/tcga-cnv.zip s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/tcga/tcga-cnv.zip --copy-props none $AWS_PROFILE
aws s3 cp s3://solutions-$REGION/$SOLUTION_NAME/v3.0.0/tcga/tcga-expression.zip s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/tcga/tcga-expression.zip --copy-props none $AWS_PROFILE
aws s3 cp s3://solutions-$REGION/$SOLUTION_NAME/v3.0.0/tcga/tcga-mutation.zip s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/tcga/tcga-mutation.zip --copy-props none $AWS_PROFILE
aws s3 cp s3://solutions-$REGION/$SOLUTION_NAME/v3.0.0/tcga/tcia-metadata.zip s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/tcga/tcia-metadata.zip --copy-props none $AWS_PROFILE
aws s3 cp s3://solutions-$REGION/$SOLUTION_NAME/v3.0.0/tcga/tcga-summary.zip s3://$DIST_OUTPUT_BUCKET-$REGION/$SOLUTION_NAME/$VERSION/tcga/tcga-summary.zip --copy-props none $AWS_PROFILE

