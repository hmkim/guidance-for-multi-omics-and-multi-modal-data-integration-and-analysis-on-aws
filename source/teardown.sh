#!/bin/bash

export AWS_DEFAULT_OUTPUT=text

export RESOURCE_PREFIX=${PROJECT_NAME:-GenomicsAnalysis}
export RESOURCE_PREFIX_LOWERCASE=$(echo ${RESOURCE_PREFIX} | tr '[:upper:]' '[:lower:]')

export ZONE_STACKNAME=${RESOURCE_PREFIX}-LandingZone
export PIPE_STACKNAME=${RESOURCE_PREFIX}-Pipeline
export GENE_STACKNAME=${RESOURCE_PREFIX}-Genomics
export IMG_STACKNAME=${RESOURCE_PREFIX}-Imaging
export QS_STACKNAME=${RESOURCE_PREFIX}-Quicksight
# Replaces ${RESOURCE_PREFIX}-Omics, which held the retired HealthOmics
# Variant/Annotation Stores. Deleting these is now two stacks, not one.
export S3TABLES_STACKNAME=${RESOURCE_PREFIX}-S3Tables
export VEP_STACKNAME=${RESOURCE_PREFIX}-Vep
export REPOSITORY_NAME=${RESOURCE_PREFIX_LOWERCASE}

HAS_QS_STACK=$(aws cloudformation describe-stacks --stack-name ${QS_STACKNAME} && echo 1)
HAS_GENE_STACK=$(aws cloudformation describe-stacks --stack-name ${GENE_STACKNAME} && echo 1)
HAS_IMG_STACK=$(aws cloudformation describe-stacks --stack-name ${IMG_STACKNAME} && echo 1)
HAS_S3TABLES_STACK=$(aws cloudformation describe-stacks --stack-name ${S3TABLES_STACKNAME} && echo 1)
HAS_VEP_STACK=$(aws cloudformation describe-stacks --stack-name ${VEP_STACKNAME} && echo 1)
HAS_PIPE_STACK=$(aws cloudformation describe-stacks --stack-name ${PIPE_STACKNAME} && echo 1)
HAS_ZONE_STACK=$(aws cloudformation describe-stacks --stack-name ${ZONE_STACKNAME} && echo 1)

set -e

# Clear Buckets

if [[ -n $HAS_PIPE_STACK ]]; then
    BUILD_BUCKET=$(aws cloudformation describe-stacks --stack-name ${PIPE_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`BuildBucket`].OutputValue'); echo ${BUILD_BUCKET}
    RESOURCES_BUCKET=$(aws cloudformation describe-stacks --stack-name ${PIPE_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`ResourcesBucket`].OutputValue'); echo ${RESOURCES_BUCKET}
    DATALAKE_BUCKET=$(aws cloudformation describe-stacks --stack-name ${PIPE_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`DataLakeBucket`].OutputValue'); echo ${DATALAKE_BUCKET}
    LOGS_BUCKET=$(aws cloudformation describe-stacks --stack-name ${PIPE_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`LogsBucket`].OutputValue'); echo ${LOGS_BUCKET}

    [[ -n $BUILD_BUCKET ]] && aws s3 rm --recursive s3://${BUILD_BUCKET}/
    [[ -n $RESOURCES_BUCKET ]] && aws s3 rm --recursive s3://${RESOURCES_BUCKET}/
    [[ -n $DATALAKE_BUCKET ]] && aws s3 rm --recursive s3://${DATALAKE_BUCKET}/
    [[ -n $LOGS_BUCKET ]] && aws s3 rm --recursive s3://${LOGS_BUCKET}/ 
fi

# Disable Termination Protection on Stacks

[[ -n $HAS_PIPE_STACK ]] && aws cloudformation update-termination-protection --no-enable-termination-protection --stack-name ${PIPE_STACKNAME} 
[[ -n $HAS_ZONE_STACK ]] && aws cloudformation update-termination-protection --no-enable-termination-protection --stack-name ${ZONE_STACKNAME}

# Get Repo Names from Stacks

PIPE_REPO=$(aws cloudformation describe-stacks --stack-name ${ZONE_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`RepoName`].OutputValue'); echo ${PIPE_REPO}
CODE_REPO=$(aws cloudformation describe-stacks --stack-name ${PIPE_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`RepoName`].OutputValue'); echo ${CODE_REPO}

# Delete Stacks

if [[ -n $HAS_QS_STACK ]]; then
    aws cloudformation delete-stack --stack-name ${QS_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${QS_STACKNAME}
fi
if [[ -n $HAS_IMG_STACK ]]; then
    aws cloudformation delete-stack --stack-name ${IMG_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${IMG_STACKNAME}
fi
if [[ -n $HAS_GENE_STACK ]]; then
    aws cloudformation delete-stack --stack-name ${GENE_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${GENE_STACKNAME}
fi
if [[ -n $HAS_S3TABLES_STACK ]]; then
    # The S3 Table bucket OUTLIVES this stack on purpose: its custom resource
    # logs "Delete requested - bucket <name> preserved" and returns without
    # deleting, so that a stack rollback cannot destroy loaded variant data.
    # Teardown therefore has to remove it explicitly, or the account keeps
    # paying for Iceberg storage after teardown "succeeds".
    # The stack output is a bucket NAME; every `aws s3tables` call takes an ARN.
    TABLE_BUCKET_NAME=$(aws cloudformation describe-stacks --stack-name ${S3TABLES_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`S3TableBucketName`].OutputValue')
    ACCOUNT_ID=$(aws sts get-caller-identity --query Account)
    REGION=$(aws configure get region || echo ${AWS_REGION:-${AWS_DEFAULT_REGION}})
    TABLE_BUCKET_ARN=""
    [[ -n $TABLE_BUCKET_NAME ]] && TABLE_BUCKET_ARN="arn:aws:s3tables:${REGION}:${ACCOUNT_ID}:bucket/${TABLE_BUCKET_NAME}"
    echo "S3 Tables bucket to remove after stack deletion: ${TABLE_BUCKET_ARN}"

    aws cloudformation delete-stack --stack-name ${S3TABLES_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${S3TABLES_STACKNAME}

    if [[ -n $TABLE_BUCKET_ARN ]]; then
        # Namespaces and tables must go before the bucket will delete.
        for ns in $(aws s3tables list-namespaces --table-bucket-arn ${TABLE_BUCKET_ARN} --query 'namespaces[].namespace[0]' 2>/dev/null); do
            for tbl in $(aws s3tables list-tables --table-bucket-arn ${TABLE_BUCKET_ARN} --namespace ${ns} --query 'tables[].name' 2>/dev/null); do
                echo "Deleting table ${ns}.${tbl}"
                aws s3tables delete-table --table-bucket-arn ${TABLE_BUCKET_ARN} --namespace ${ns} --name ${tbl}
            done
            echo "Deleting namespace ${ns}"
            aws s3tables delete-namespace --table-bucket-arn ${TABLE_BUCKET_ARN} --namespace ${ns}
        done
        aws s3tables delete-table-bucket --table-bucket-arn ${TABLE_BUCKET_ARN}
    fi
fi
if [[ -n $HAS_VEP_STACK ]]; then
    # AWS::ECR::Repository has no EmptyOnDelete here, so a repository holding
    # the pushed VEP image blocks stack deletion. Delete it force-fully first.
    # The repository NAME comes from the EcrRepositoryName parameter, so it is
    # not necessarily the ensemblorg/ensembl-vep default. Deriving it from the
    # URI (<account>.dkr.ecr.<region>.amazonaws.com/<name>) keeps a custom name
    # from leaving its repository behind -- and keeps teardown from deleting the
    # default repository, which in a shared account may belong to someone else.
    # The output is CreateEcrRepo-conditional, so it is absent, and nothing is
    # deleted, when the stack adopted an existing repository.
    ECR_REPO_URI=$(aws cloudformation describe-stacks --stack-name ${VEP_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`VepEcrRepositoryUri`].OutputValue')
    if [[ -n $ECR_REPO_URI ]]; then
        ECR_REPO_NAME=${ECR_REPO_URI#*/}
        echo "Deleting ECR repository ${ECR_REPO_NAME}"
        aws ecr delete-repository --repository-name ${ECR_REPO_NAME} --force || true
    fi

    # OmicsOutputBucket has no DeletionPolicy: Retain, so CloudFormation tries to
    # delete it and a non-empty bucket takes the whole stack to DELETE_FAILED.
    # It always holds something by this point: the staged inputs plus every
    # workflow run's output and logs. Empty it first.
    # Only when this stack created it -- with CreateOutputBucket=false the bucket
    # is not a resource of this stack and its contents are not ours to remove.
    CREATE_OUTPUT_BUCKET=$(aws cloudformation describe-stacks --stack-name ${VEP_STACKNAME} --query 'Stacks[].Parameters[?ParameterKey==`CreateOutputBucket`].ParameterValue')
    OMICS_OUTPUT_BUCKET=$(aws cloudformation describe-stacks --stack-name ${VEP_STACKNAME} --query 'Stacks[].Outputs[?OutputKey==`OutputBucketName`].OutputValue')
    if [[ $CREATE_OUTPUT_BUCKET == "true" && -n $OMICS_OUTPUT_BUCKET ]]; then
        echo "Emptying HealthOmics output bucket ${OMICS_OUTPUT_BUCKET}"
        aws s3 rm --recursive s3://${OMICS_OUTPUT_BUCKET}/ || true
    else
        echo "Leaving HealthOmics output bucket ${OMICS_OUTPUT_BUCKET} alone (not created by this stack)"
    fi

    aws cloudformation delete-stack --stack-name ${VEP_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${VEP_STACKNAME}
fi
if [[ -n $HAS_PIPE_STACK ]]; then
    aws cloudformation delete-stack --stack-name ${PIPE_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${PIPE_STACKNAME}
    if [[ -n $LOGS_BUCKET ]]; then
        aws s3 rm --recursive s3://${LOGS_BUCKET}/
        sleep 1
        aws s3 rb s3://${LOGS_BUCKET}
    fi
fi
if [[ -n $HAS_ZONE_STACK ]]; then
    aws cloudformation delete-stack --stack-name ${ZONE_STACKNAME}
    aws cloudformation wait stack-delete-complete --stack-name ${ZONE_STACKNAME}
fi

# Delete Repos

[[ -n $PIPE_REPO ]] && aws codecommit delete-repository --repository-name ${PIPE_REPO}
[[ -n $CODE_REPO ]] && aws codecommit delete-repository --repository-name ${CODE_REPO}

# Cleanup Local Git Repo

find . \( -name ".git" -o -name ".gitignore" -o -name ".gitmodules" -o -name ".gitattributes" \) -exec rm -rf -- {} +
