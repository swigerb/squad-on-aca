using './jobs.bicep'

param location = readEnvironmentVariable('LOCATION')
param acrName = readEnvironmentVariable('RUNNER_ACR')
param storageAccount = readEnvironmentVariable('RUNNER_STORAGE')
param imageDigest = readEnvironmentVariable('RUNNER_DIGEST')
param repoOwner = readEnvironmentVariable('REPO_OWNER')
param repoName = readEnvironmentVariable('REPO_NAME')
param cronExpression = readEnvironmentVariable('CRON_EXPRESSION', '*/15 * * * *')
param provider = readEnvironmentVariable('RUNNER_PROVIDER')
param ghToken = readEnvironmentVariable('GH_TOKEN')
param codexAuthJsonB64 = provider == 'openai' ? readEnvironmentVariable('RUNNER_CREDENTIAL', '') : ''
param azureKey = provider == 'azure' ? readEnvironmentVariable('RUNNER_CREDENTIAL', '') : ''
param claudeCredential = contains(['claude-api', 'claude-subscription'], provider) ? readEnvironmentVariable('RUNNER_CREDENTIAL', '') : ''
param foundryResource = readEnvironmentVariable('ANTHROPIC_FOUNDRY_RESOURCE', '')
param claudeDeployment = readEnvironmentVariable('ANTHROPIC_MODEL', '')
param azureEndpoint = readEnvironmentVariable('AZURE_OPENAI_ENDPOINT', '')
param azureDeployment = readEnvironmentVariable('AZURE_OPENAI_DEPLOYMENT', '')
