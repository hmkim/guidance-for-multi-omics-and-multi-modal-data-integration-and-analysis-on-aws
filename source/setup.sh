#!/bin/bash -e

export AWS_DEFAULT_OUTPUT=text

create_stack() {
  local stack_name=${1}
  local template_name=${2}
  local ResourcePrefix=${3}

  local ResourcePrefix_lowercase=$(echo ${ResourcePrefix} | tr '[:upper:]' '[:lower:]')
  
  aws cloudformation create-stack --stack-name ${stack_name} --template-body file://${template_name} --parameters ParameterKey=ResourcePrefix,ParameterValue=${ResourcePrefix} ParameterKey=ResourcePrefixLowercase,ParameterValue=${ResourcePrefix_lowercase} --capabilities CAPABILITY_NAMED_IAM --no-enable-termination-protection; aws cloudformation wait stack-create-complete --stack-name ${stack_name}
}

clone_and_commit() {
  local stack_name=${1}

  local repo_http_url=$(aws cloudformation describe-stacks --stack-name ${stack_name} --query 'Stacks[].Outputs[?OutputKey==`RepoHttpUrl`].OutputValue')

  git init .; git remote add origin ${repo_http_url}

  git add *; git commit -m "first commit"; git push --set-upstream origin master

}

wait_for_pipeline() {
  local pipeline_name=${1}
  local commit_id=${2}

  local message="Max attempts reached. Pipeline execution failed for commit: ${commit_id}"
  for i in {1..60}; do

    stage_status=$(aws codepipeline list-pipeline-executions --pipeline-name ${pipeline_name} --query 'pipelineExecutionSummaries[?sourceRevisions[0].revisionId==`'${commit_id}'`].status')

    if [ "${stage_status}" == "InProgress" ] || [ -z "${stage_status}" ]; then
      printf '.'
      sleep 30
    elif [ "${stage_status}" == "Succeeded" ]; then
      message="CodePipeline execution succeeded for commit: ${commit_id}"
      break
    elif [ "${stage_status}" == "Failed" ]; then
      message="CodePipeline execution Failed for commit: ${commit_id}"
      break
    fi

  done
  printf "\n${message}\n"
  if [ "${stage_status}" == "Failed" ]; then exit 1; fi
}

copy_unpack_zip() {
  local source_artifact=${1}
  local dest_prefix=${2}

  echo "Unpacking ${source_artifact} to ${dest_prefix}"
  aws s3 cp ${source_artifact} ./temporary.zip
  mkdir stage
  pushd stage; unzip ../temporary.zip; popd
  aws s3 sync stage/ ${dest_prefix}
  rm -rf stage temporary.zip
}

copy_test_data() {
  local artifact_bucket=${1}
  local artifact_key_prefix=${2}
  local pipe_stackname=${3}

  local data_lake_bucket=$(aws cloudformation describe-stacks --stack-name ${pipe_stackname} --query 'Stacks[].Outputs[?OutputKey==`DataLakeBucket`].OutputValue' --output text)

  
  copy_unpack_zip s3://${artifact_bucket}/${artifact_key_prefix}/tcga/tcga-clinical.zip s3://${data_lake_bucket}/
  copy_unpack_zip s3://${artifact_bucket}/${artifact_key_prefix}/tcga/tcga-cnv.zip s3://${data_lake_bucket}/
  copy_unpack_zip s3://${artifact_bucket}/${artifact_key_prefix}/tcga/tcga-expression.zip s3://${data_lake_bucket}/
  copy_unpack_zip s3://${artifact_bucket}/${artifact_key_prefix}/tcga/tcga-mutation.zip s3://${data_lake_bucket}/
  copy_unpack_zip s3://${artifact_bucket}/${artifact_key_prefix}/tcga/tcia-metadata.zip s3://${data_lake_bucket}/
  copy_unpack_zip s3://${artifact_bucket}/${artifact_key_prefix}/tcga/tcga-summary.zip s3://${data_lake_bucket}/

  # Four bulk artifacts used to be staged here as well and are not any more:
  #
  #   references/hg38/Homo_sapiens_assembly38.fasta                    3.03 GiB
  #   variants/1kg/ALL.chr22.shapeit2...filtNA.vcf.gz                  66   MiB
  #   annotation/clinvar/clinvar.vcf.gz                                56   MiB
  #   variants/vcf/variants.vcf.gz                                     9.8  MiB
  #
  # Their only consumer was omics_cfn.yml, which named all four as parameter
  # defaults and imported them into the HealthOmics reference, variant and
  # annotation stores. Those stores closed to new customers on 2025-11-07 and
  # that template is gone, so the copies were dead weight: no Glue crawler
  # targets /references, /variants or /annotation -- every crawler S3 target in
  # TCIA_etl.yaml is under /tcga-* or /tcia-metadata -- and nothing in the
  # runbook or the workshop content queries them.
  #
  # Removing them takes 3.16 GiB out of every deployment, and more than that in
  # wall-clock: copy_and_upload downloaded each file to the CodeBuild volume and
  # re-uploaded it, so the FASTA alone moved ~6 GiB. VEP now reads the chr22
  # inputs staged by copy_genomics_assets below instead.
  #
  # The TCGA/TCIA zips above stay: their crawlers and the QuickSight dashboards
  # are unchanged by the S3 Tables migration.
}

copy_genomics_assets() {
  local artifact_bucket=${1}
  local artifact_key_prefix=${2}
  local pipe_stackname=${3}

  local resources_bucket=$(aws cloudformation describe-stacks --stack-name ${pipe_stackname} --query 'Stacks[].Outputs[?OutputKey==`ResourcesBucket`].OutputValue' --output text)

  # Assets the S3 Tables and VEP stacks read at CREATE time (they replaced the
  # HealthOmics Variant/Annotation Stores):
  #   vep-offline-workflow.zip  -> Omics::Workflow definition (main.nf at root)
  #   pyiceberg_layer.zip       -> layer for the Iceberg schema Lambda
  #   na12_chr22.vcf.gz         -> VEP input
  #   vep_cache_..._chr22.tar.gz-> VEP offline cache subset
  #   clinvar_chr22.vcf.gz      -> ClinVar side of the 4-key JOIN
  # These MUST be in place before the pipeline reaches the CreateStack stage,
  # which is why this runs before clone_and_commit triggers the pipeline.
  for asset in \
      workflows/nextflow/vep-offline-workflow.zip \
      lambda-layers/pyiceberg_layer.zip \
      na12_chr22.vcf.gz \
      clinvar_chr22.vcf.gz \
      vep/vep_cache_homo_sapiens_114_GRCh38_chr22.tar.gz ; do
    echo "Staging assets/${asset} -> s3://${resources_bucket}/assets/${asset}"
    aws s3 cp "s3://${artifact_bucket}/${artifact_key_prefix}/assets/${asset}" \
              "s3://${resources_bucket}/assets/${asset}" --copy-props none
  done
}

setup() {

  local resource_prefix=$1
  local artifact_bucket=$2
  local artifact_key_prefix=$3

  local dir_prefix="GenomicsAnalysis"

  local zone_dir="${dir_prefix}Zone"
  local pipe_dir="${dir_prefix}Pipe"
  local code_dir="${dir_prefix}Code"

  local zone_stackname=${resource_prefix}-LandingZone
  local pipe_stackname=${resource_prefix}-Pipeline

  # Create stacks
  create_stack "${zone_stackname}" "${zone_dir}/zone_cfn.yml" "${resource_prefix}"
  create_stack "${pipe_stackname}" "${pipe_dir}/pipe_cfn.yml" "${resource_prefix}"

  # Stage the S3 Tables / VEP assets BEFORE the commit below, because that
  # commit is what triggers the pipeline that deploys the stacks reading them.
  copy_genomics_assets "${artifact_bucket}" "${artifact_key_prefix}" "${pipe_stackname}"

  # Clone and commit resources
  cd "${pipe_dir}"; clone_and_commit "${zone_stackname}"; cd ..
  cd "${code_dir}"; clone_and_commit "${pipe_stackname}";

  # Get the last commit id
  commit_id=$(git log -1 --pretty=format:%H)
  cd ..

  # Get pipeline name
  pipeline_name=$(aws cloudformation describe-stack-resource --stack-name ${pipe_stackname} --logical-resource-id CodePipeline --query 'StackResourceDetail.PhysicalResourceId')

  # Copy Test Data
  copy_test_data "${artifact_bucket}" "${artifact_key_prefix}" "${pipe_stackname}"

  # Wait for pipeline execution using commit id
  wait_for_pipeline "${pipeline_name}" "${commit_id}"

  # Run Crawlers for TCGA data
  "${code_dir}/run_crawlers.sh" "${resource_prefix}"
}

project_name=${PROJECT_NAME:-GenomicsAnalysis}

setup "$project_name" "${ARTIFACT_BUCKET}" "${ARTIFACT_KEY_PREFIX}"
