# Configuration data model
The website example shows how the deployment engine uses project files and how the test runner gets passwords.

## Project files

`ProjectRoot` selects the project directory.
`ConfigSubfolder` selects `<cloud>` in `config/<cloud>/`.
For example, `example/website` and `localhost` select `example/website/config/localhost/` in `yuruna-project`.
Source paths start at the root of Yuruna unless they start with `yuruna-project/`.

Each target for a complete deployment has three YAML files.
Each file can have a `globalVariables` map.
The list in each file gives the records for one phase.

```mermaid
erDiagram
    project-root["Project root"]
    config-subfolder["Target directory"]
    resources-yml["resources.yml"] {
        map globalVariables
        list resources
    }
    components-yml["components.yml"] {
        map globalVariables
        list components
    }
    workloads-yml["workloads.yml"] {
        map globalVariables
        list workloads
    }
    project-root ||--|{ config-subfolder : contains
    config-subfolder ||--|| resources-yml : contains
    config-subfolder ||--|| components-yml : contains
    config-subfolder ||--|| workloads-yml : contains
```

**Sources**

- `framework/automation/Deploy-Resource.ps1`
- `framework/automation/Publish-Component.ps1`
- `framework/automation/Deploy-Workload.ps1`
- `framework/automation/Test-DeploymentConfig.ps1`
- `framework/automation/Yuruna.Validation.psm1`
- `yuruna-project/template/config/localhost/resources.yml`
- `yuruna-project/template/config/localhost/components.yml`
- `yuruna-project/template/config/localhost/workloads.yml`
- `yuruna-project/example/website/config/localhost/resources.yml`
- `yuruna-project/example/website/config/localhost/components.yml`
- `yuruna-project/example/website/config/localhost/workloads.yml`

## Phase records

The diagram shows the fields of one record from each list.
A component or workload can use outputs from more than one resource.
The engine uses `name` for resources, `project` for components and `context` for workloads.
In each of these lists, the records must have different identifiers.

```mermaid
erDiagram
    resources["Resource"] {
        string name
        string template
        map variables
    }
    output["Resource output"] {
        boolean sensitive
        data value
    }
    components["Component"] {
        string project
        string buildPath
        map variables
        string buildCommand
        string tagCommand
        string pushCommand
    }
    workloads["Workload"] {
        string context
        map variables
        list deployments
    }
    deployments["Deployment"] {
        string chart
        string kubectl
        string helm
        string shell
        map variables
    }
    resources ||--o{ output : has
    output }o..o{ components : supplies
    output }o..o{ workloads : supplies
    workloads ||--o{ deployments : contains
```

| Phase | How the engine uses the fields |
| --- | --- |
| Resources | The engine uses `resources/<template>/` in the project. If this directory is missing, the engine uses `framework/deployment/resources/<template>/`. |
| Components | The engine uses `components/<buildPath>/`. If `buildPath` is empty, the engine uses `project`. For each missing command, the engine uses the command in `globalVariables`. |
| Workloads | Each `context` selects a Kubernetes context. The engine runs the deployments in sequence. The alternatives are `chart`, `kubectl`, `helm` and `shell`. |

For a chart, the engine reads `workloads/<chart>/` and uses `variables.installName` as the Helm release name.
Releases in the same context must have different names.

The engine reads resource outputs, `globalVariables`, workload variables and deployment variables in this sequence.
If a key occurs again, the engine uses the last value.

### Registry address

The resource phase writes `config/<cloud>/resources.output.yml`.
This file contains `globalVariables` and the outputs for each resource name.
The next two phases read `<resource>.<output>.value` as the environment variable `<resource>.<output>`.
If the file is missing, only the workload phase can use `config/resources.output.yml`.

In the website project, `registryName` identifies the resource `componentsRegistry`.
The component phase uses `componentsRegistry.registryLocation` for `docker tag` and `docker push`.
The workload phase writes the same key to `values.yaml`.
The chart uses this key for the image address.
It also uses the Kubernetes Secret `registry-credential` for access to the registry.

**Sources**

- `framework/automation/Yuruna.Validation.psm1`
- `framework/automation/Yuruna.Resource.psm1`
- `framework/automation/Yuruna.VariableExpansion.psm1`
- `framework/automation/Yuruna.Component.psm1`
- `framework/automation/Yuruna.Workload.psm1`
- `framework/automation/Yuruna.DeploymentKind.psm1`
- `framework/deployment/resources/localhost/registry/localhost-registry.tf`
- `yuruna-project/example/website/config/localhost/resources.yml`
- `yuruna-project/example/website/config/localhost/components.yml`
- `yuruna-project/example/website/config/localhost/workloads.yml`
- `yuruna-project/example/website/components/frontend/website/Dockerfile`
- `yuruna-project/example/website/workloads/frontend/website/templates/01-website.yml`

## Host vault and secrets

The test runner can use the host vault for passwords.
The deployment engine does a check of the secret files in the project.
This check does not use the host vault.

```mermaid
erDiagram
    vault-yml["Host vault"] {
        map users
    }
    users["Vault entry"] {
        string password
        string previousPassword
        string updatedUtc
    }
    logical-user["User mapping"] {
        string localOSUser
        string vaultKey
        string localOSPasswordRef
    }
    project-root["Project root"]
    config-subfolder["Target directory"]
    config-secrets["Project secrets"]
    config-cloud-secrets["Target secrets"]
    vault-yml ||--o{ users : contains
    logical-user }o..o{ users : selects
    project-root ||--|{ config-subfolder : contains
    project-root ||..o{ config-secrets : contains
    config-subfolder ||..o{ config-cloud-secrets : contains
```

### Host passwords

The default authentication module reads `config/current/users.yml`.
The test sequence gives the user name in `variables.username`.
The module uses this name to find the user mapping.
The host vault in `vault/current/vault.yml` contains plaintext passwords at `users.<key>.password`.
The fields `previousPassword` and `updatedUtc` are optional.

| Function | Selection of the key | If the entry is missing |
| --- | --- | --- |
| `Get-Password` | `vaultKey` or the user name if `vaultKey` is empty | If `vaultKey` has a value, the module gives an error. If `vaultKey` is empty, the module can make a password. |
| `Get-LocalOSPassword` | `localOSPasswordRef` or the user name if this field is empty | The module can make a password with or without a value for `localOSPasswordRef`. |

### Project secrets

The two directories for secret files are optional.
`config/secrets/` applies to the project.
`config/<cloud>/secrets/` applies to one target.
If a `*.txt` file in one of these directories is empty or contains only whitespace, the workload phase stops with an error.

**Sources**

- `yuruna-project/example/website/test/workload.guest.ubuntu.server.26.k8s.website.yml`
- `config/template/users.yml.template`
- `framework/runner/schemas/users.schema.yml`
- `framework/runner/schemas/vault.schema.yml`
- `framework/runner/extension/authentication/default.psm1`
- `framework/automation/Yuruna.Configuration.psm1`
- `framework/automation/Yuruna.Validation.psm1`

---

[Architecture](../architecture.md) · [Design overview](README.md)
