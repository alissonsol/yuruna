<a id="42cc9789-0001"></a>

# Yuruna ontology

This guide describes **version 2026/12** of the ontology in
[yuruna.owl](yuruna.owl): the English vocabulary of Yuruna, covering the kinds
of things the framework talks about, how they relate, and the diagnostic
associations between failure categories, checks, and recovery advice. It is one
self-contained OWL 2 file in RDF/XML with no remote imports, written for
translators, for operators debugging a lab, and for tools that need stable
identifiers. Those identifiers live in namespaces under
`https://yuruna.com/ontology/2026/12/`, one per area of computing; nothing is
served at those addresses.

| Prefix | Namespace | Holds |
| --- | --- | --- |
| `y:` | `https://yuruna.com/ontology/2026/12/yuruna#` | The upper categories every area shares (`y:Entity` and its kinds `y:SystemElement`, `y:InformationArtifact`, `y:Process`, `y:Situation`, with `y:Artifact`, `y:ConfigurationArtifact`, `y:Policy`, `y:Identifier`, `y:Quantity`, `y:State`, `y:SoftwareService`), the relations between them, and the annotation vocabulary. |
| `compute:` | `https://yuruna.com/ontology/2026/12/compute#` | Physical machines, VMs, hypervisors, OSs, firmware, CPUs, RAM, disks, images, snapshots, and guest provisioning. |
| `diagnostics:` | `https://yuruna.com/ontology/2026/12/diagnostics#` | Incidents, failures and their classification, evidence, checks, recovery, telemetry, logs, metrics, dashboards, and alerts. |
| `network:` | `https://yuruna.com/ontology/2026/12/network#` | Protocols, interfaces, links, addressing, name resolution, routing, proxies and caches, and the network conditions, failures, and checks. |
| `security:` | `https://yuruna.com/ontology/2026/12/security#` | Credentials, secrets, authentication, certificates, trust, permissions, and the assessment views and conditions. |
| `software:` | `https://yuruna.com/ontology/2026/12/software#` | Artifacts, releases, container images and registries, configuration, deployment, Kubernetes resources, packages, localization, and documentation. |
| `storage:` | `https://yuruna.com/ontology/2026/12/storage#` | File systems, mounts, network shares, pools, replication, archives, the stash, downloads, and content addressing. |
| `testing:` | `https://yuruna.com/ontology/2026/12/testing#` | The runner, its cycles, plans, sequences, steps, pool, console input and recognition, retries, and sequence failures. |
| `examples:` | `https://yuruna.com/ontology/2026/12/examples#` | The concepts of the example projects: the AmisAd matching and settlement example, and the yuruna-project examples with their Text-to-SQL agent and website. |

A concept belongs to exactly one namespace and keeps its relationships across
them: an example's settlement is still a `y:Process`, and a network failure is
still a `diagnostics:Failure`. A failure, check, or configuration record lives in
the area it is about, so a DHCP lease check is `network:`, not `diagnostics:`.
Every concept's local name is unique within the version, so a reader who knows a
name can find it in any namespace.

The ontology gives the types of items. It contains no data about individual hosts,
persons, accounts, addresses, credentials or incidents.

The 4 views for an assessment are Baseline, Configuration, Implementation
and Telemetry. A **Patch** is the part of a Shortfall that the Implementation
does not include. The other conditions are Authorized, Unavailability, Exposure,
Shortfall, Drift, Finding, Unmonitored and Nonconformity.
See [the definitions](../../../definition.md#42fa6f45-0041) for the sets
that you compare for each condition.

<a id="42cc9789-0002"></a>

## Open and explore it

| Tool | How |
| --- | --- |
| [Protege](https://protege.stanford.edu/) (desktop) | File > Open, choose `yuruna.owl`. The Entities tab lists classes and properties; Edit > Find (Ctrl+F, Cmd+F on macOS) searches labels, definitions, and retired names. Reasoner > HermiT > Start reasoner checks consistency. |
| [WebVOWL](https://service.tib.eu/webvowl/) (browser) | Ontology > Upload ontology, choose `yuruna.owl`, then pan and zoom the graph; selecting a node shows its annotations. |
| Python with [rdflib](https://rdflib.readthedocs.io/) | `python -m pip install rdflib`, then run the query below from this directory. |
| Any text editor | Plain RDF/XML, sorted by class name, one `<owl:Class>` block per concept. |

```python
from rdflib import Graph

g = Graph().parse("yuruna.owl", format="xml")
query = """
PREFIX security: <https://yuruna.com/ontology/2026/12/security#>
PREFIX rdfs: <http://www.w3.org/2000/01/rdf-schema#>
PREFIX skos: <http://www.w3.org/2004/02/skos/core#>
SELECT ?label ?definition WHERE {
  ?condition rdfs:subClassOf security:AssessmentCondition ;
             skos:prefLabel ?label ; skos:definition ?definition .
}
ORDER BY ?label
"""
for row in g.query(query):
    print(f"{row.label}: {row.definition}")
```

The same graph can find the current term for an old name. For example, this
query returns the label `cycle` and the IRI of `testing:TestCycle`.

```python
query = """
PREFIX y: <https://yuruna.com/ontology/2026/12/yuruna#>
PREFIX skos: <http://www.w3.org/2004/02/skos/core#>
SELECT ?concept ?label WHERE {
  ?concept y:retiredLabel "test cycle"@en ; skos:prefLabel ?label .
}
"""
for row in g.query(query):
    print(row.label, row.concept)
```

Use `?concept y:context "AmisAd"@en` to select terms for that example.
The annotation vocabulary stays in the base namespace across all areas.

<a id="42cc9789-0003"></a>

## Reading a concept

| Annotation | Meaning |
| --- | --- |
| `skos:prefLabel`, `rdfs:label` | Preferred English term (both carry the same value). |
| `skos:definition`, `skos:scopeNote` | Meaning in context; distinctions, limits, and translation traps. |
| `y:context` | Shared, Yuruna, AmisAd, or Text-to-SQL example. |
| `y:codeToken`, `y:codeVocabulary` | A machine-facing token and the enum it belongs to; translations preserve it verbatim. |
| `y:retiredLabel` | A former name kept for lookup. Use the preferred label for new text. |
| `y:implementationStatus` | Whether the behavior is implemented, a prototype, planned, or only modeled. |
| `y:evidenceBasis` | Whether the concept is only source-defined or also found in the selected telemetry. |
| `dcterms:source` | A source reference, such as a revision URL or a content hash (`urn:sha256:`). |

A subclass axiom puts a class in the hierarchy.
Each object property has a domain and a range.

The relation `y:diagnosticCheck` identifies a type of check for a symptom.
The class `diagnostics:DiagnosticCheck` identifies the test or observation
that helps you identify the cause. The relation is an annotation between
classes, as are `y:possibleCause`, `y:suggestedRecovery` and `y:relatedConcept`.
You can use these annotations in a query.
They give no diagnosis or authorization for an action.

The ontology uses the open world assumption.
If an assertion is missing, its truth value is unknown.

---

LICENSEURI https://yuruna.link/license

Copyright (c) 2019-2026 by Alisson Sol et al.

Last review: 2026.12.18

Back to [Yuruna ontology versions](../../README.md)
