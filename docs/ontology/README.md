<a id="425aed30-0004"></a>

# Yuruna ontology

The Yuruna ontology gives the English terms for translation, discovery
and diagnosis of configuration problems. Each version has one OWL 2 file
with its own version IRI and namespaces. Yuruna publishes only the current
version. A new version replaces it each month.

Each IRI includes the version. A name in one version identifies a different
resource from the same name in another version. Thus, a reader can load
both files and keep their resources separate.

| Version | Status | Guide | Ontology file | Version IRI |
| --- | --- | --- | --- | --- |
| 2026/12 | Current. Edits within the month are made in place. | [README](2026/12/README.md) | [yuruna.owl](2026/12/yuruna.owl) | `https://yuruna.com/ontology/2026/12/yuruna` |

The guide explains the tools that open the ontology (Protege, WebVOWL, and
rdflib) and gives a runnable query.

<a id="425aed30-0005"></a>

## Diagrams

Each area has a namespace under `https://yuruna.com/ontology/2026/12/`.
The base namespace `y:` includes the annotations and the categories and
relations that all areas use. Its top class is `y:Entity`.
The main categories are `y:SystemElement`, `y:InformationArtifact`,
`y:Process` and `y:Situation`.

Seven namespaces contain the terms for the framework.
The namespace `examples:` contains the terms for the example projects.
These classes also use the categories and relations of the framework.
Each class has one namespace. Its parent classes and the ranges of its
properties can have other namespaces.

[OntoMermaid](https://github.com/floresbakker/OntoMermaid) uses the
subclass axioms, object properties and existential restrictions to draw
the diagrams. The first diagram shows the base namespace. Its boxes show
direct subclasses of `y:Entity` from other namespaces.

Some viewers show only one of the 3 arrows from `y:Entity` to `y:Entity`.
These arrows show the relations `y:dependsOn`, `y:hasPart` and `y:partOf`.
Each relation can connect 2 different entities.

Each other namespace has one or more pages. The `network:` namespace has
one page for each main category. The `software:` namespace has one page for
localization and documentation and one for delivery and configuration.
The `examples:` namespace has one page for each project.

A box identifies a class from another page. Each page stays within the
Mermaid limits of 500 edges and 50,000 characters.

```mermaid
%%{init: {"flowchart": {"useMaxWidth": 0}}}%%
graph LR
classDef Datatype fill:#9c6,stroke:#9c6;
examples:AmisAdDomainEntity[examples:AmisAdDomainEntity] -- subClassOf --> y:Entity((y:Entity))
examples:TextSQLDomainEntity[examples:TextSQLDomainEntity] -- subClassOf --> y:Entity((y:Entity))
security:AssessmentView[security:AssessmentView] -- subClassOf --> y:Entity((y:Entity))
y:Artifact((y:Artifact)) -- subClassOf --> y:InformationArtifact((y:InformationArtifact))
y:ConfigurationArtifact((y:ConfigurationArtifact)) -- subClassOf --> security:AssessmentView[security:AssessmentView]
y:ConfigurationArtifact((y:ConfigurationArtifact)) -- subClassOf --> y:Artifact((y:Artifact))
y:Entity -- y:dependsOn --> y:Entity
y:Entity -- y:hasPart --> y:Entity
y:Entity -- y:partOf --> y:Entity
y:Entity((y:Entity))
y:Identifier((y:Identifier)) -- subClassOf --> y:InformationArtifact((y:InformationArtifact))
y:InformationArtifact((y:InformationArtifact)) -- subClassOf --> y:Entity((y:Entity))
y:Policy((y:Policy)) -- subClassOf --> y:ConfigurationArtifact((y:ConfigurationArtifact))
y:Process -- y:consumes --> y:Entity
y:Process -- y:precedes --> y:Process
y:Process -- y:produces --> y:Entity
y:Process -- y:verifiesArtifact --> y:Artifact
y:Process((y:Process)) -- subClassOf --> y:Entity((y:Entity))
y:Quantity((y:Quantity)) -- subClassOf --> y:InformationArtifact((y:InformationArtifact))
y:Situation((y:Situation)) -- subClassOf --> y:Entity((y:Entity))
y:SoftwareService((y:SoftwareService)) -- subClassOf --> y:SystemElement((y:SystemElement))
y:State((y:State)) -- subClassOf --> y:Situation((y:Situation))
y:SystemElement((y:SystemElement)) -- subClassOf --> y:Entity((y:Entity))
```

| Namespace | Prefix | Classes | Holds | Diagrams |
| --- | --- | ---: | --- | --- |
| `https://yuruna.com/ontology/2026/12/yuruna#` | `y:` | 12 | The upper categories every area shares and the relations defined between them. | overview above |
| `https://yuruna.com/ontology/2026/12/compute#` | `compute:` | 89 | The computing vocabulary: physical machines, VMs, hypervisors, OSs, firmware, CPUs, RAM, disks, images, snapshots, and guest provisioning. | [Compute](2026/12/diagrams/compute.md) |
| `https://yuruna.com/ontology/2026/12/diagnostics#` | `diagnostics:` | 74 | The diagnostics vocabulary: incidents, failures and their classification, evidence, checks, recovery, telemetry, logs, metrics, dashboards, and alerts. | [Diagnostics](2026/12/diagrams/diagnostics.md) |
| `https://yuruna.com/ontology/2026/12/network#` | `network:` | 176 | The networking vocabulary: protocols, interfaces, links, addressing, name resolution, routing, proxies and caches, and the network conditions, failures, and checks. | [Network system elements](2026/12/diagrams/network-elements.md), [Network information artifacts](2026/12/diagrams/network-information.md), [Network processes and situations](2026/12/diagrams/network-processes.md) |
| `https://yuruna.com/ontology/2026/12/security#` | `security:` | 52 | The security vocabulary: credentials, secrets, authentication, certificates, trust, permissions, and the assessment views and conditions. | [Security](2026/12/diagrams/security.md) |
| `https://yuruna.com/ontology/2026/12/software#` | `software:` | 109 | The software engineering vocabulary: artifacts, releases, container images and registries, configuration, deployment, Kubernetes resources, packages, localization, and documentation. | [Software delivery and configuration](2026/12/diagrams/software-delivery.md), [Software localization and documentation](2026/12/diagrams/software-localization.md) |
| `https://yuruna.com/ontology/2026/12/storage#` | `storage:` | 42 | The storage vocabulary: file systems, mounts, network shares, pools, replication, archives, the stash, downloads, and content addressing. | [Storage](2026/12/diagrams/storage.md) |
| `https://yuruna.com/ontology/2026/12/testing#` | `testing:` | 100 | The test automation vocabulary: the runner, its cycles, plans, sequences, steps, pool, console input and recognition, retries, and sequence failures. | [Testing](2026/12/diagrams/testing.md) |
| `https://yuruna.com/ontology/2026/12/examples#` | `examples:` | 95 | The vocabulary of the example projects: the AmisAd matching and settlement example, and the yuruna-project examples with their Text-to-SQL agent and website. | [AmisAd example](2026/12/diagrams/examples-amisad.md), [yuruna-project examples](2026/12/diagrams/examples-yuruna-project.md) |

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna documentation](../README.md)
