#!/usr/bin/env bash
# Creates the AWS resources for the SettleTrack front end:
# private S3 bucket + CloudFront (OAC, HTTPS, SPA routing) + GitHub OIDC deploy role.
# Run from the repository root with: bash infra/aws-setup.sh
# Safe to re-run: existing resources are reused.
set -euo pipefail

REGION="eu-north-1"
REPO="davidset87/settletrack"
# GitHub puts the immutable owner/repo IDs in the OIDC subject claim.
SUBJECT="repo:davidset87@184261754/settletrack@1470183185:ref:refs/heads/main"
ROLE_NAME="settletrack-github-deploy"
CF_COMMENT="SettleTrack front end"

export AWS_DEFAULT_REGION="$REGION"
export MSYS_NO_PATHCONV=1

# Temporary JSON files are written to the current directory and removed on exit.
trap 'rm -f cf.json bucket-policy.json trust.json permissions.json' EXIT

# AWS CLI on Windows prints CRLF line endings; strip the carriage returns.
clean() { tr -d '\r'; }

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text | clean)
BUCKET="settletrack-web-${ACCOUNT_ID}"
OAC_NAME="settletrack-oac-${ACCOUNT_ID}"

echo "==> S3 bucket ${BUCKET}"
if ! aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
  aws s3api create-bucket --bucket "$BUCKET" --region "$REGION" \
    --create-bucket-configuration LocationConstraint="$REGION" > /dev/null
fi
aws s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "==> CloudFront origin access control"
OAC_ID=$(aws cloudfront list-origin-access-controls \
  --query "OriginAccessControlList.Items[?Name=='${OAC_NAME}'].Id | [0]" --output text | clean)
if [ -z "$OAC_ID" ] || [ "$OAC_ID" = "None" ]; then
  OAC_ID=$(aws cloudfront create-origin-access-control \
    --origin-access-control-config "Name=${OAC_NAME},SigningProtocol=sigv4,SigningBehavior=always,OriginAccessControlOriginType=s3" \
    --query 'OriginAccessControl.Id' --output text | clean)
fi

echo "==> CloudFront distribution"
DIST_ID=$(aws cloudfront list-distributions \
  --query "DistributionList.Items[?Comment=='${CF_COMMENT}'].Id | [0]" --output text | clean)
if [ -z "$DIST_ID" ] || [ "$DIST_ID" = "None" ]; then
  cat > cf.json <<EOF
{
  "CallerReference": "settletrack-$(date +%s)",
  "Comment": "${CF_COMMENT}",
  "Enabled": true,
  "DefaultRootObject": "index.html",
  "PriceClass": "PriceClass_100",
  "Origins": {
    "Quantity": 1,
    "Items": [{
      "Id": "s3-origin",
      "DomainName": "${BUCKET}.s3.${REGION}.amazonaws.com",
      "OriginAccessControlId": "${OAC_ID}",
      "S3OriginConfig": { "OriginAccessIdentity": "" }
    }]
  },
  "DefaultCacheBehavior": {
    "TargetOriginId": "s3-origin",
    "ViewerProtocolPolicy": "redirect-to-https",
    "AllowedMethods": { "Quantity": 2, "Items": ["GET", "HEAD"] },
    "Compress": true,
    "CachePolicyId": "658327ea-f89d-4fab-a63d-7e88639e58f6"
  },
  "CustomErrorResponses": {
    "Quantity": 2,
    "Items": [
      { "ErrorCode": 403, "ResponsePagePath": "/index.html", "ResponseCode": "200", "ErrorCachingMinTTL": 0 },
      { "ErrorCode": 404, "ResponsePagePath": "/index.html", "ResponseCode": "200", "ErrorCachingMinTTL": 0 }
    ]
  }
}
EOF
  DIST_ID=$(aws cloudfront create-distribution \
    --distribution-config file://cf.json \
    --query 'Distribution.Id' --output text | clean)
fi
DIST_DOMAIN=$(aws cloudfront get-distribution --id "$DIST_ID" \
  --query 'Distribution.DomainName' --output text | clean)
DIST_ARN=$(aws cloudfront get-distribution --id "$DIST_ID" \
  --query 'Distribution.ARN' --output text | clean)

echo "==> Allowing only this CloudFront distribution to read the bucket"
cat > bucket-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "AllowCloudFrontRead",
    "Effect": "Allow",
    "Principal": { "Service": "cloudfront.amazonaws.com" },
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::${BUCKET}/*",
    "Condition": { "StringEquals": { "AWS:SourceArn": "${DIST_ARN}" } }
  }]
}
EOF
aws s3api put-bucket-policy --bucket "$BUCKET" --policy file://bucket-policy.json

echo "==> GitHub OIDC provider"
aws iam create-open-id-connect-provider \
  --url https://token.actions.githubusercontent.com \
  --client-id-list sts.amazonaws.com \
  --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 > /dev/null 2>&1 \
  || echo "    (already exists, continuing)"

echo "==> Deploy role for ${REPO} (main branch only)"
cat > trust.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
        "token.actions.githubusercontent.com:sub": "${SUBJECT}"
      }
    }
  }]
}
EOF
if ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query 'Role.Arn' --output text 2>/dev/null); then
  ROLE_ARN=$(echo "$ROLE_ARN" | clean)
  aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document file://trust.json
else
  ROLE_ARN=$(aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document file://trust.json \
    --query 'Role.Arn' --output text | clean)
fi

cat > permissions.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": "arn:aws:s3:::${BUCKET}"
    },
    {
      "Effect": "Allow",
      "Action": ["s3:PutObject", "s3:DeleteObject", "s3:GetObject"],
      "Resource": "arn:aws:s3:::${BUCKET}/*"
    },
    {
      "Effect": "Allow",
      "Action": ["cloudfront:CreateInvalidation"],
      "Resource": "${DIST_ARN}"
    }
  ]
}
EOF
aws iam put-role-policy --role-name "$ROLE_NAME" \
  --policy-name settletrack-deploy --policy-document file://permissions.json

echo
echo "=============== COPY THESE VALUES ==============="
echo "AWS_ROLE_ARN                = ${ROLE_ARN}"
echo "S3_BUCKET                   = ${BUCKET}"
echo "CLOUDFRONT_DISTRIBUTION_ID  = ${DIST_ID}"
echo "SITE URL                    = https://${DIST_DOMAIN}"
echo "================================================="