param location string = resourceGroup().location
param acrName string
param storageAccount string
param imageDigest string
param repoOwner string
param repoName string
param cronExpression string = '*/15 * * * *'
@secure()
param ghToken string
@secure()
param codexAuthJsonB64 string = ''
@allowed(['openai', 'azure', 'claude-subscription', 'claude-api', 'claude-foundry'])
param provider string = 'openai'
param azureEndpoint string = ''
param azureDeployment string = ''
@secure()
param azureKey string = ''
@secure()
param claudeCredential string = ''
param foundryResource string = ''
param claudeDeployment string = ''

var modes = ['ralph', 'session']
var isClaude = startsWith(provider, 'claude-')
var runner = isClaude ? 'claude' : 'codex'
var queue = isClaude ? 'squad-sessions-claude' : 'squad-sessions'
resource environment 'Microsoft.App/managedEnvironments@2024-10-02-preview' existing = {
  name: 'cae-squad-${runner}'
}
resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: acrName
}
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = [for mode in modes: {
  name: 'id-squad-${mode}-${runner}'
}]

var inferenceEnv = provider == 'azure' ? [
  { name: 'CODEX_FALLBACK_PROVIDER', value: 'azure' }
  { name: 'AZURE_OPENAI_ENDPOINT', value: azureEndpoint }
  { name: 'AZURE_OPENAI_DEPLOYMENT', value: azureDeployment }
  { name: 'AZURE_OPENAI_API_KEY', secretRef: 'azure-openai-key' }
] : provider == 'openai' ? [
  { name: 'CODEX_AUTH_JSON_B64', secretRef: 'codex-auth-json-b64' }
] : [
  { name: 'CLAUDE_AUTH_MODE', value: replace(provider, 'claude-', '') }
  ...(provider == 'claude-foundry' ? [
    { name: 'ANTHROPIC_FOUNDRY_RESOURCE', value: foundryResource }
    { name: 'ANTHROPIC_MODEL', value: claudeDeployment }
  ] : [{
    name: provider == 'claude-api' ? 'ANTHROPIC_API_KEY' : 'CLAUDE_CODE_OAUTH_TOKEN'
    secretRef: 'claude-credential'
  }])
]

resource jobs 'Microsoft.App/jobs@2025-01-01' = [for (mode, i) in modes: {
  name: 'caj-squad-${mode}-${runner}'
  location: location
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identity[i].id}': {} }
  }
  properties: {
    environmentId: environment.id
    workloadProfileName: 'Consumption'
    configuration: {
      triggerType: mode == 'ralph' ? 'Schedule' : 'Event'
      replicaTimeout: mode == 'ralph' ? 1800 : 3600
      replicaRetryLimit: mode == 'ralph' ? 1 : 0
      ...(mode == 'ralph' ? {
        scheduleTriggerConfig: {
          cronExpression: cronExpression
          parallelism: 1
          replicaCompletionCount: 1
        }
      } : {
        eventTriggerConfig: {
          parallelism: 1
          replicaCompletionCount: 1
          scale: {
            minExecutions: 0
            maxExecutions: isClaude ? 1 : 3
            pollingInterval: 30
            rules: [
              {
                name: 'visible-sessions'
                type: 'azure-queue'
                identity: identity[i].id
                metadata: {
                  accountName: storageAccount
                  queueName: queue
                  queueLength: '1'
                  queueLengthStrategy: 'visibleonly'
                }
              }
            ]
          }
        }
      })
      registries: [
        { server: registry.properties.loginServer, identity: identity[i].id }
      ]
      secrets: [
        { name: 'gh-token', value: ghToken }
        ...(mode == 'session' && provider == 'openai' ? [{ name: 'codex-auth-json-b64', value: codexAuthJsonB64 }] : [])
        ...(mode == 'session' && provider == 'azure' ? [{ name: 'azure-openai-key', value: azureKey }] : [])
        ...(mode == 'session' && contains(['claude-subscription', 'claude-api'], provider) ? [{ name: 'claude-credential', value: claudeCredential }] : [])
      ]
    }
    template: {
      containers: [
        {
          name: 'worker'
          image: '${registry.properties.loginServer}/squad-${runner}@${imageDigest}'
          resources: {
            cpu: mode == 'ralph' ? json('1.0') : json('2.0')
            memory: mode == 'ralph' ? '2.0Gi' : '4.0Gi'
          }
          env: [
            { name: 'SQUAD_MODE', value: mode }
            { name: 'AZURE_CLIENT_ID', value: identity[i].properties.clientId }
            { name: 'STORAGE_ACCOUNT', value: storageAccount }
            { name: 'QUEUE_NAME', value: queue }
            { name: 'GH_TOKEN', secretRef: 'gh-token' }
            { name: 'REPO_OWNER', value: repoOwner }
            { name: 'REPO_NAME', value: repoName }
            ...(mode == 'session' ? inferenceEnv : [])
          ]
        }
      ]
    }
  }
}]
