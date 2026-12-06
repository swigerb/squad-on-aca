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
param codexAuthJsonB64 string
@allowed(['openai', 'azure'])
param provider string = 'openai'
param azureEndpoint string = ''
param azureDeployment string = ''
@secure()
param azureKey string = ''

var modes = ['ralph', 'session']
var queue = 'squad-sessions'
resource environment 'Microsoft.App/managedEnvironments@2024-10-02-preview' existing = {
  name: 'cae-squad-codex'
}
resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: acrName
}
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = [for mode in modes: {
  name: 'id-squad-${mode}-codex'
}]

var inferenceEnv = [
  { name: 'CODEX_AUTH_JSON_B64', secretRef: 'codex-auth-json-b64' }
  { name: 'CODEX_FALLBACK_PROVIDER', value: provider }
]
var azureEnv = [
  { name: 'AZURE_OPENAI_ENDPOINT', value: azureEndpoint }
  { name: 'AZURE_OPENAI_DEPLOYMENT', value: azureDeployment }
  { name: 'AZURE_OPENAI_API_KEY', secretRef: 'azure-openai-key' }
]

resource jobs 'Microsoft.App/jobs@2025-01-01' = [for (mode, i) in modes: {
  name: 'caj-squad-${mode}-codex'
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
            maxExecutions: 3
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
        ...(mode == 'session' ? [{ name: 'codex-auth-json-b64', value: codexAuthJsonB64 }] : [])
        ...(mode == 'session' && provider == 'azure' ? [{ name: 'azure-openai-key', value: azureKey }] : [])
      ]
    }
    template: {
      containers: [
        {
          name: 'worker'
          image: '${registry.properties.loginServer}/squad-codex@${imageDigest}'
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
            ...(mode == 'session' && provider == 'azure' ? azureEnv : [])
          ]
        }
      ]
    }
  }
}]
