param location string = resourceGroup().location
@allowed(['codex', 'claude'])
param runner string = 'codex'

var suffix = uniqueString(resourceGroup().id)
var roles = {
  pull: '7f951dda-4ed3-4680-a7ca-43fe172d538d'
  send: 'c6a89b2d-59bc-44d0-9896-0f6e12d7b80a'
  process: '8a0f0c08-91a1-4084-bc3d-661d67233fed'
  read: '19e7f393-937e-4f77-808e-94535e297925'
}
var modes = ['ralph', 'session']

module environment 'environment.bicep' = {
  name: '${runner}-environment'
  params: { location: location, runner: runner }
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-11-01' = {
  name: 'acr${runner}${suffix}'
  location: location
  sku: { name: 'Basic' }
  properties: {
    adminUserEnabled: false
    roleAssignmentMode: 'LegacyRegistryPermissions'
    policies: { azureADAuthenticationAsArmPolicy: { status: 'enabled' } }
  }
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: 'st${runner}${suffix}'
  location: location
  kind: 'StorageV2'
  sku: { name: 'Standard_LRS' }
  properties: {
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}
resource queues 'Microsoft.Storage/storageAccounts/queueServices@2023-05-01' existing = {
  parent: storage
  name: 'default'
}
resource work 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' = {
  parent: queues
  name: runner == 'codex' ? 'squad-sessions' : 'squad-sessions-claude'
  properties: {}
}
resource poison 'Microsoft.Storage/storageAccounts/queueServices/queues@2023-05-01' = {
  parent: queues
  name: '${work.name}-poison'
  properties: {}
}

resource identities 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = [for mode in modes: {
  name: 'id-squad-${mode}-${runner}'
  location: location
}]
resource pull 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for (mode, i) in modes: {
  scope: registry
  name: guid(registry.id, identities[i].id, roles.pull)
  properties: {
    principalId: identities[i].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.pull)
  }
}]
resource dispatch 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: work
  name: guid(work.id, identities[0].id, roles.send)
  properties: {
    principalId: identities[0].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.send)
  }
}
resource consume 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for role in [roles.read, roles.process]: {
  scope: work
  name: guid(work.id, identities[1].id, role)
  properties: {
    principalId: identities[1].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', role)
  }
}]
resource quarantine 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: poison
  name: guid(poison.id, identities[1].id, roles.send)
  properties: {
    principalId: identities[1].properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.send)
  }
}

output acrName string = registry.name
output storageAccount string = storage.name
