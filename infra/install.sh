#!/bin/bash
# Run once after deploying the foundation. Do not override an existing function.
set -euo pipefail
cd "$(dirname "$0")"
export AWS_REGION=us-west-2 AWS_DEFAULT_REGION=us-west-2 AWS_PAGER=""
client=${STENO_GOOGLE_CLIENT:?Supply the Google Desktop client ID}
[[ $client =~ ^[0-9]+-[a-z0-9]+\.apps\.googleusercontent\.com$ ]] || exit 1
zip=relay/target/lambda/steno-workspace/bootstrap.zip
test -s "$zip"
output() {
  aws cloudformation describe-stacks --stack-name steno-pilot --query "Stacks[0].Outputs[?OutputKey=='$1'].OutputValue | [0]" --output text
}
api=$(output ApiId)
role=$(output RuntimeRole)
table=$(output MailboxName)
[[ "$table" == steno-pilot-mailbox && "$api" =~ ^[a-z0-9]+$ && "$role" == arn:aws:iam::*:role/steno-pilot-Runtime-* ]] || exit 1
umask 077
mkdir -p ../target
secret=../target/pilot-owner.code
if [[ ! -f "$secret" ]]; then
  (set -C; openssl rand -hex 32 >"$secret")
fi
grep -Eq '^[a-f0-9]{64}$' "$secret"
hash=$(tr -d '\n' <"$secret" | shasum -a 256 | cut -d' ' -f1)
aws lambda create-function --function-name steno-pilot --role "$role" --runtime provided.al2023 \
  --handler bootstrap --zip-file "fileb://$zip" --architectures arm64 --timeout 15 --memory-size 256 \
  --environment "Variables={STENO_API=$api,STENO_TABLE=$table,STENO_BOOTSTRAP=$hash,STENO_CLIENT=$client}" \
  --query State --output text
aws lambda wait function-active-v2 --function-name steno-pilot
aws cloudformation deploy --template-file routes.yaml --stack-name steno-pilot-routes \
  --parameter-overrides "ApiId=$api" --no-fail-on-empty-changeset
printf 'Workspace ready at wss://%s.execute-api.%s.amazonaws.com/pilot\n' "$api" "$AWS_REGION"
echo "One-time owner invite in target/pilot-owner.code. Keep it private."
