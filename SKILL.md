---
name: mim-to-entra-id
description: |
  Analyze Microsoft Identity Manager (MIM) 2016 / FIM 2010 XML configuration exports and recommend
  Entra ID equivalents. Compares current configuration against a baseline to identify only custom
  components. Builds a full dependency graph (MPR → Workflow → Sync Rule → MA chain) and generates
  an interactive HTML migration report with searchable tables, dependency visualization, and
  color-coded recommendations. All parsing, delta computation, cross-referencing, and report
  generation execute in a single PowerShell pipeline to avoid multiple user prompts.
  Triggers on: "analyze MIM config", "MIM to Entra", "MIM migration", "MIM XML",
  "MIM workflow analysis", "MIMWAL analysis", "MIM schema", "FIM to Entra",
  "MIM policy export", "migrate MIM to Entra ID", "MIM2EID", "identity manager migration",
  "MIM configuration analysis", "FIM 2010 migration", "MIM report", "MIM HTML report"
version: 3.2.0
---

# MIM to Entra ID Migration Analyzer

Analyze MIM 2016 / FIM 2010 XML configuration exports, compute the delta against a baseline (only customizations), build a dependency graph across all components, and generate an interactive web-based migration report with per-component Entra ID recommendations.

## Key Principles

1. **Delta-only analysis** — Compare current config against baseline; only analyze customizations
2. **Single execution** — All parsing, transforms, and report generation in ONE PowerShell script
3. **MPR is the unit of analysis (v3.2)** — The Management Policy Rule is the migration unit. Sets, Workflows, and Sync Rules are evidence that feed the MPR recommendation, not independent recommendations. Every MPR is analyzed by first gathering ALL related components (Sets it scopes, Workflows it triggers, Sync Rules those Workflows touch) and reasoning about them as one combined behavior.
4. **Narrative resolution (R1)** — Every MPR detail panel begins with a prose narrative explaining what the MPR + Sets + Workflows + Sync Rules are *currently doing in MIM* end-to-end, with every GUID resolved to actual names, filters, activities, attributes, and connected systems. No placeholders.
5. **Entra feasibility validation (R2)** — Every recommendation is filtered through a hard-coded Entra ID Feasibility Reference before being emitted. If the recommendation hits a known Entra limitation, it is either adjusted to a feasible alternative OR marked as Gap with the specific limitation cited and a custom-build workaround proposed.
6. **Pattern-first classification** — Each MPR is classified into one or more of the patterns P0–P9 (with subpatterns P1a–e, P3a/b, P6a/b). Hybrid MPRs (e.g., Grant + AuthZ + Action) stack patterns in dependency order: AuthN → AuthZ → Action.
7. **Sync Rule two-layer analysis** — Each SR is analyzed in two layers: (1) Object Lifecycle Model (Direction, ConnectedSystem, RelationshipCriteria, Projection, DeletionRule, Scope/ConnectorFilter, Precedence) and (2) Attribute Flow Model (InitialFlow / PersistentFlow / ConditionalFlowRules). Each flow rule receives its own Entra mapping recommendation (direct, expression, constant, scoped).
8. **Dependency chains** — Track full component relationships (MPR → WF → SR → MA → Set → Attribute)
9. **Confidence levels** — Direct Equivalent / Partial Equivalent / No Native Equivalent / Gap / N/A — derived from the feasibility check, not from heuristics
10. **Interactive report** — Modern HTML with search, sort, expandable detail panels, cross-component navigation
11. **Cross-component context-aware recommendations** — Recommendations must NEVER use generic language like "check", "review", "identify", "configure based on", or "consult with" — every conditional is resolved at code time using the actual data (names, filters, attributes, targets, connected systems)

## When to Use This Skill

### In scope

- Parsing MIM Schema and Policy/Data XML exports
- Computing delta between current and baseline configurations
- Building dependency graphs across MPRs, Workflows, Sets, Sync Rules, and MAs
- Generating structured CSV inventories of custom components only
- Providing per-component Entra ID migration recommendations with confidence levels
- Generating an interactive HTML migration report

### Out of scope

- Executing the actual migration
- Analyzing third-party (non-MIMWAL) custom workflow activities
- Modifying source XML files
- Migrating MIM Sync Engine run profiles or connector space data
- Source-of-authority determination (requires additional input)

## Prerequisites

- MIM configuration XML files exported via the MIM portal or PowerShell (`Export-FIMConfig` / `Export-MIGConfig`)
- The XML files must be accessible on the local filesystem
- **Recommended:** Baseline XML files from a vanilla MIM installation (same version/build as the current environment)

## Reference Documentation

- [MIMWAL Wiki — Home](https://github.com/Microsoft/MIMWAL/wiki)
- [MIMWAL Activities Overview](https://github.com/Microsoft/MIMWAL/wiki#features)
- [FIM Workflow Types — Authentication, Authorization, Action](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/forefront-2010/ee652258(v=vs.100))
- [ManagementPolicyRule Schema](https://learn.microsoft.com/en-us/previous-versions/windows/desktop/forefront-2010/ee652266(v=vs.100))
- [Microsoft Entra ID Governance](https://learn.microsoft.com/en-us/entra/id-governance/)
- [Entra Lifecycle Workflows](https://learn.microsoft.com/en-us/entra/id-governance/what-are-lifecycle-workflows)
- [Custom Security Attributes in Entra ID](https://learn.microsoft.com/en-us/entra/fundamentals/custom-security-attributes-overview)
- [Schema Extensions in Microsoft Graph](https://learn.microsoft.com/en-us/graph/extensibility-overview)
- [Entra ID Inbound Provisioning API](https://learn.microsoft.com/en-us/entra/identity/app-provisioning/inbound-provisioning-api-concepts)
- [Administrative Units](https://learn.microsoft.com/en-us/entra/identity/role-based-access-control/administrative-units)
- [Access Packages / Entitlement Management](https://learn.microsoft.com/en-us/entra/id-governance/entitlement-management-overview)
- [MyGroups Portal / Self-Service Group Management](https://learn.microsoft.com/en-us/entra/identity/users/groups-self-service-management)

## Temporary File Policy

Write all generated files under `tmp/MIM2EID/` in the workspace root.

## Skill Files

| File | Purpose |
|---|---|
| `SKILL.md` | This skill definition — instructions and recommendation logic |
| `Run-Pipeline.ps1` | Pre-built PowerShell pipeline script (~60 KB) — handles all parsing, analysis, rich recommendations, cross-navigation, and HTML report generation |

---

## Step-by-Step Workflow

### Step 1: Collect File Paths (Single Prompt)

Ask the user for ALL required file paths in a single prompt:

**Prompt the user:**

> To analyze your MIM configuration, I need the following files:
>
> 1. **Current Schema XML** — Full path to your MIM Schema export (e.g., `C:\MIM\schema.xml`)
> 2. **Current Data/Policy XML** — Full path to your MIM Policy/Data export (e.g., `C:\MIM\Data.xml`)
> 3. **Baseline Schema XML** *(optional)* — Full path to a vanilla MIM baseline schema export
> 4. **Baseline Data/Policy XML** *(optional)* — Full path to a vanilla MIM baseline data export
>
> If you don't have baseline files, I'll use heuristic detection (name prefixes, known built-in object names) to identify customizations.

Validate all provided files exist. Proceed with whatever files are available.

### Step 2: Execute the Analysis Pipeline

Run the pre-built pipeline script located at `.github/skills/MIM2EID/Run-Pipeline.ps1`. This script handles all parsing, delta computation, cross-referencing, recommendations, CSV generation, and HTML report generation in a single execution.

**Invoke the script with the collected file paths:**

```powershell
& ".github/skills/MIM2EID/Run-Pipeline.ps1" `
    -SchemaPath "<user-provided-schema-path>" `
    -DataPath "<user-provided-data-path>" `
    -BaselineSchemaPath "<optional-baseline-schema>" `
    -BaselineDataPath "<optional-baseline-data>" `
    -OutputDir "tmp/MIM2EID"
```

If baseline files were not provided, omit those parameters — the script automatically uses heuristic detection.

**What the script does (8 phases):**

1. **Parse schema** — Extract attribute definitions and bindings (streaming XmlReader)
2. **Parse data** — Extract MPRs, Workflows, Sets, Sync Rules, MAs (streaming XmlReader)
3. **Compute delta** — If baseline files provided, subtract baseline objects; otherwise use heuristic detection
4. **Build dependency graph** — Create edge list connecting all components
5. **Cross-reference attributes** — Populate UsedIn* columns
6. **Apply recommendations** — Using the logic defined in Step 3
7. **Generate CSVs** — Write all output files to the OutputDir
8. **Generate HTML report** — Build the interactive report and open it in the browser

The script outputs progress to the console (e.g., "Phase 2/8: Parsing data XML... 3000 objects"). Wait for it to complete — large files (500MB+) may take 2-5 minutes.

#### Script Parameters

| Parameter | Required | Description |
|---|---|---|
| `-SchemaPath` | Yes | Full path to the MIM Schema XML export |
| `-DataPath` | Yes | Full path to the MIM Policy/Data XML export |
| `-BaselineSchemaPath` | No | Full path to vanilla MIM baseline schema (enables confirmed delta) |
| `-BaselineDataPath` | No | Full path to vanilla MIM baseline data (enables confirmed delta) |
| `-OutputDir` | No | Output directory (default: `tmp/MIM2EID`) |

#### Heuristic Baseline Detection (when no baseline files provided)

When baseline files are not available, classify objects as likely built-in or custom using:

| Signal | Classification |
|---|---|
| Attribute name starts with custom prefix (e.g., `Msc`, `Cust`, org-specific) | **Custom** |
| Object DisplayName matches known MIM built-in names | **Built-in** |
| MPR DisplayName starts with "General:", "Administration:", or system patterns | **Built-in** |
| Workflow DisplayName starts with "Password Reset", "System:", "Expiration:" | **Built-in** |
| Set DisplayName matches "All People", "All Groups", "Administrators", etc. | **Built-in** |
| Object has no custom prefix AND matches known FIM/MIM default | **Built-in** |
| Cannot determine | **Unknown** — include in report with "Review" flag |

Add a `DeltaConfidence` column to every CSV: `Confirmed Custom` (baseline available), `Likely Custom` (heuristic match), `Review` (uncertain).

#### Dependency Graph (Edge List)

Build an in-memory edge list that connects components. Each edge:

```
SourceType | SourceName | EdgeType | TargetType | TargetName
```

**High-value edges to extract:**

| Edge | How to detect |
|---|---|
| MPR → Workflow | MPR's AuthenticationWorkflows / AuthorizationWorkflows / ActionWorkflows fields |
| MPR → Set | MPR's PrincipalSet / ResourceCurrentSet / ResourceFinalSet / TargetBeforeRequest / TargetAfterRequest |
| Workflow → Sync Rule | XOML contains `AddToSynchronizationRuleScope` or references an SR DisplayName |
| Workflow → Attribute | Attributes referenced in XOML (UpdateResources targets, FunctionActivity parameters) |
| Set → Attribute | Attributes used in XPath filter expressions |
| Sync Rule → MA | ConnectedSystem field references an MA |
| Sync Rule → Attribute | FlowRules reference source/target attributes |

Export the edge list as `tmp/MIM2EID/DependencyGraph.csv`.

#### CSV Output Files

Generate these files (delta-only — custom/modified components):

- `tmp/MIM2EID/SchemaAtts.csv` — Custom attribute bindings with cross-references and recommendations
- `tmp/MIM2EID/ManagementPolicyRules.csv` — Custom MPRs with dependency info
- `tmp/MIM2EID/Workflows.csv` — Custom workflows with activity analysis
- `tmp/MIM2EID/Sets.csv` — Custom sets with filter analysis
- `tmp/MIM2EID/SynchronizationRules.csv` — Custom sync rules
- `tmp/MIM2EID/ManagementAgents.csv` — All MAs (always relevant)
- `tmp/MIM2EID/DependencyGraph.csv` — Full edge list

#### Performance Requirements

- Use `[System.Xml.XmlReader]` for streaming — never load full XML with `[xml]`
- Use `[System.Collections.ArrayList]` or `[System.Collections.Generic.List[object]]` — never `+=` array concatenation
- Process objects one-at-a-time with `ReadOuterXml()` per ExportObject
- Build lookup maps (hashtables) for GUID → DisplayName resolution
- Log phase progress to console (e.g., "Phase 1/8: Parsing schema... 731 attributes found")

### Step 3: Recommendation Logic (MPR-Centric, v3.2)

The recommendation engine runs in three layers, in order:

1. **Build an intermediate analysis model**, NOT recommendations directly. For every custom MPR, resolve every related Set (Principal / ResourceCurrent / ResourceFinal / Transition), every related Workflow (AuthN / AuthZ / Action), and (through those Workflows) every related Sync Rule. Resolve every GUID to its display name, filter, activities, attributes, and connected system. Store this as `$mprAnalyses`. Do the same for every Sync Rule (`$syncRuleAnalyses`).
2. **Classify each MPR into a pattern**, then compose a single MPR-level recommendation that explicitly references the resolved Sets/Workflows/SRs.
3. **Run every recommendation through the Entra ID Feasibility Reference** before emitting. The feasibility check produces the final `Confidence` (Direct / Partial / Gap / N/A) and a `Limitations` array that is rendered in the detail panel.

#### 3a. Attribute Recommendations

Attributes are still classified directly (not via MPR), because they are foundational. The recommendations resolve from how the attribute is used (in MPR grant, in Set filter, in Workflow expression).

| Condition | Recommendation | Confidence |
|---|---|---|
| Person/User attribute + used in MPR with `GrantRight=True` | **Custom Security Attribute** — supports per-attribute RBAC. Limited to String/Integer/Boolean types — DateTime must be stored as ISO 8601 string. | Direct or Partial (depends on type) |
| Person/User attribute + used in Set filter (dynamic membership) | **Schema Extension** (on User) — usable in Dynamic Group and Dynamic AU rules | Direct |
| Person/User attribute + not used in MPR or Set | **Schema Extension** via Microsoft Graph | Direct |
| Group attribute + used in Set filter | **Schema Extension on Group** (NOT CSA — CSAs only support User and Service Principal) | Partial |
| Group attribute + not in filter | **Schema Extension** via Microsoft Graph | Direct |
| Custom MIM object type (not User/Group/Device/App/SP/AU/Org) | **External repository** (Dataverse / Cosmos / Azure SQL) + Power Apps UI | Gap |
| Built-in standard attribute | **Built-in Entra ID property** — no migration needed | Direct |

#### 3b. MPR Pattern Taxonomy

Each MPR is classified into one or more of the patterns below. Hybrid MPRs (e.g., `GrantRight=True` AND `AuthorizationWorkflows` AND `ActionWorkflows`) stack patterns in dependency order: **AuthN → AuthZ → Action**.

| ID | Pattern | Detection | Entra Recommendation Family |
|---|---|---|---|
| **P0** | Disabled | `Disabled = true` | Retire (N/A) |
| **P1a** | Permission grant — admin delegation | `GrantRight=true` AND principal set looks like admin/operator (built-in attribute targets) | AU + scoped roles (User Admin / Groups Admin / Helpdesk Admin) |
| **P1b** | Permission grant — user self-service of own profile | `GrantRight=true` AND principal = `//Person[ObjectID=%LoginID%]` (self) | Entra User Settings policy (limited fields) / custom Power App |
| **P1c** | Permission grant — group owner / membership mgmt | `GrantRight=true` AND resource type = Group | MyGroups portal (cloud groups only) / Group owners / Access Package |
| **P1d** | Permission grant — custom attributes | `GrantRight=true` AND target attributes are custom (CSA-eligible) | Custom Security Attributes with Attribute Assignment Admin role scoped to the set |
| **P1e** | Permission grant — service / sync account | `GrantRight=true` AND principal = service account (e.g., MIMService, FIMService) | App permissions (Graph API) OR retire with MIM |
| **P2** | Provisioning via Sync Rule | Action WF activity = `AddToSyncRuleScope` AND linked SR resolved | LCW + Access Package (target = SR's connected app) OR Enterprise App provisioning if SR is pure attribute-mapping |
| **P3a** | Request-driven notification | Action WF activity = `SendEmailNotification` AND MPR is request-driven (not lifecycle) | Power Automate / Logic App email flow triggered by Graph subscription |
| **P3b** | Lifecycle-driven notification | Action WF activity = `SendEmailNotification` AND MPR fires on user/group lifecycle | LCW built-in email task |
| **P3** | Attribute update via Workflow | Action WF activity in {`UpdateResources`, `FunctionActivity`, `RunPowerShellScript`, `GenerateUniqueValue`} AND no SR scope change | LCW built-in task OR LCW custom task extension (Logic App → Graph) |
| **P4** | Notification / Email only | Action WF activity = `SendEmailNotification` ONLY | LCW built-in email task (or Logic App if request-driven) |
| **P5** | Approval / Authorization | AuthZ WF present | Access Package approval policy (max 2 native stages; Logic App for stage 3+; **GAP** for User/Group CRUD approval) |
| **P6a** | AuthN gate — password reset / credential | AuthN WF related to password / credential | SSPR + Authentication Methods + TAP |
| **P6b** | AuthN gate — generic | AuthN WF present (not credential) | Conditional Access + Authentication Strengths |
| **P7** | Set Transition | `MPRType=SetTransition` | Dynamic Group (Users / Devices) or Dynamic AU (Users / Groups) + optional LCW if Action WF present |
| **P8** | Custom object CRUD | MPR target = custom MIM object type (not User/Group/etc.) | Power Apps + Dataverse / custom web app — **GAP** |
| **P9** | Request MPR with no grant / no WFs | `MPRType=Request` AND `GrantRight=false` AND no WFs | Likely retire — manual review |

#### 3c. Sync Rule Two-Layer Recommendations

Each SR is classified into a **category** based on how it is invoked:

| Category | Detection | SR-Level Recommendation |
|---|---|---|
| **MPR-triggered** | Referenced by a Workflow that an active custom MPR triggers | Recommendation is **derived from the parent MPR's pattern** (P2 family). SR detail panel shows the parent MPR(s) and points to their full recommendation. |
| **Baseline sync fabric** | NOT triggered by any custom MPR; runs continuously (e.g., AD ⇄ Metaverse) | Recommendation = **Entra Connect / Cloud Sync** for AD; **Inbound Provisioning API** for HR; **Outbound Provisioning (SCIM)** for SaaS; **ECMA Connector Host** for on-prem non-SCIM |
| **Unresolved reference** | A Workflow references an SR GUID that does not exist in the export | Flag as **Orphan reference** — surface in Gaps section |
| **Unused** | No Workflow / MPR references this SR, but it exists | **Review for retirement** |

Each SR is also analyzed in two layers:

**Layer 1 — Object Lifecycle Model:**
- Direction (Inbound / Outbound)
- ConnectedSystem (MA name)
- ConnectedObjectType ↔ MetaverseObjectType (object mapping)
- Projection (does this SR create new metaverse objects?)
- RelationshipCriteria (join keys)
- DeletionRule (what happens on disconnect?)
- Scope / ConnectorFilter (which objects this SR applies to)
- OutboundScopingFilter / OutboundIsFilterBased
- Precedence

**Layer 2 — Attribute Flow Model:**
- InitialFlow (only on create)
- PersistentFlow (always applies)
- ConditionalFlowRules (with conditions)

Each flow rule receives its own Entra mapping recommendation:

| MIM Flow Type | Entra Equivalent |
|---|---|
| Direct attribute → attribute (no expression) | Direct mapping in app provisioning |
| Function expression (e.g. `IIF`, `Left`, `BitOr`) | Expression mapping in app provisioning |
| Constant value | Constant mapping |
| ImportFlow from custom MA | Inbound Provisioning API attribute |
| ExportFlow to AD | Entra Connect Sync writeback rule |
| ExportFlow to SaaS app | Enterprise App SCIM provisioning attribute mapping |
| ExportFlow to custom on-prem app | ECMA Connector Host attribute mapping OR Logic App + custom SCIM |
| Initial-only flow | "Apply this mapping during object creation only" toggle |
| Conditional flow | Scoping filter + conditional expression |

#### 3d. Workflow Recommendations (Derived)

Workflows do NOT receive an independent recommendation in v3.2. Instead, the WF detail panel shows a **Usage Instances** table — one row per parent MPR, with:
- Parent MPR DisplayName (clickable link)
- Phase the WF runs in (AuthN / AuthZ / Action)
- Principal set name + filter
- Resource set name + filter
- Action type (Create / Modify / Delete / Read)
- Parent MPR's recommendation summary + confidence badge

A Workflow with **no custom parent MPR** is flagged as `"No custom parent MPR — verify before retiring"` (NOT auto-retire — the WF may be referenced by built-in MPRs that were filtered out as baseline).

#### 3e. Set Recommendations (Derived)

Sets do NOT receive an independent recommendation in v3.2. Instead, the Set detail panel shows a **Usage Roles** table — one row per parent MPR, with:
- Parent MPR DisplayName (clickable link)
- Role in the MPR (Principal / Resource / ResourceFinal / Transition)
- Action type
- Parent MPR's recommendation summary + confidence badge

Sets used only as criteria-based filters with no MPR reference are surfaced as candidates for `Dynamic Security Group` (standalone, evaluate for retirement).

#### 3f. Entra ID Feasibility Reference (R2)

Every recommendation is filtered through this hard-coded reference before being emitted. If the recommendation hits a known limitation, it is either adjusted to a feasible alternative OR marked as Gap with the specific limitation cited and a custom-build workaround proposed.

**SUPPORTED (recommend freely):**
| Capability | Supports |
|---|---|
| Lifecycle Workflows tasks | Enable/Disable account, Generate TAP, Send email, Add/Remove from groups, Request Access Package assignment, Run custom task extension (Logic App), Delete user |
| LCW triggers | `employeeHireDate` (Joiner), `employeeLeaveDateTime` (Leaver), attribute change scope-in/scope-out (Mover) |
| LCW scope | Execution condition (attribute filter using `user.*` properties) |
| Access Packages | Resources = groups + apps + SP sites; up to 2 approval stages; auto-assignment via dynamic rule; access reviews |
| Administrative Units | Assigned OR dynamic membership; scoped role assignments (User Admin, Groups Admin, Helpdesk Admin, etc.) |
| Custom Security Attributes | **User and Service Principal only**; types: String / Integer / Boolean; max 500 sets × 500 attrs |
| Schema Extensions | User / Group / Device / Application / Organization / Event / Message / Post; types: String / Integer / DateTime / Binary / Boolean; max 100 per app reg |
| Dynamic Groups | User or Device only (not Group); rules use any user/device attribute incl. extensions |
| Dynamic Administrative Units | User or Group only (not Device) |
| Conditional Access | Targets: users/groups/roles; Conditions: locations/risk/platform/app; Grant: MFA, auth strength, compliant device |
| Entra Connect / Cloud Sync | AD → Entra; expression syntax for attribute transformations |
| Inbound Provisioning API | SCIM bulk from HR/external (NOT from AD — that uses Connect) |
| Outbound Provisioning | SCIM endpoint apps OR pre-built gallery connectors |
| ECMA Connector Host | On-prem non-SCIM targets |
| MyGroups portal | Self-service for cloud-mastered groups only (NOT AD-synced groups without SoA flip) |

**NOT SUPPORTED (recommend gap + custom build):**
| Limitation | Gap recommendation |
|---|---|
| Custom object types (anything beyond User/Group/Device/App/SP/AU/Org) | External repository (Dataverse / Cosmos / Azure SQL) + Power Apps UI |
| DateTime values in CSAs | Store as ISO 8601 String; handle date comparisons in policy / Logic App |
| CSAs on Group objects | Use Schema Extensions on Group instead |
| Approval before User CRUD (create/delete user) | Power Automate approval flow + Graph API call (no native equivalent) |
| Approval before Group CRUD (create/delete group) | Power Automate approval flow + Graph API call |
| 3+ stage approvals in Access Packages | Use Logic App for stage 3+; max 2 native AP stages |
| Per-attribute write grants for non-CSA built-in attributes | Closest is AU-scoped role (role-level, not attribute-level) — flag as Partial |
| Approval before modifying a user attribute | Power Automate trigger on Graph change notifications + approval (not native) |
| MIMWAL function expressions in LCW execution conditions | LCW conditions use simplified syntax; complex logic moves to Logic App custom task |
| RCDC-style dynamic forms | Power Apps canvas app (no native equivalent) |

**CONDITIONAL (recommend with caveats):**
| Capability | Caveat |
|---|---|
| Group attribute writes by owners | Limited to specific properties; AD-synced groups require Source-of-Authority flip first |
| Self-service profile updates | Entra User Settings policy controls only a limited set of fields |
| Cross-tenant sync | Requires cross-tenant access settings + sync configuration in both tenants |
| Password writeback | Requires Entra Connect Sync (not Cloud Sync as of 2025) |

---

### Step 4: Generate Interactive HTML Report

The final output is a **modern, interactive HTML report** saved to `tmp/MIM2EID/MIM2EID-Migration-Report.html`.

#### Report Architecture

The report is a **self-contained single HTML file** (inline CSS + JavaScript, no external dependencies) that functions as an interactive web application:

#### Report Sections

1. **Header & Navigation**
   - Report title: "MIM to Entra ID — Migration Analysis Report"
   - Generation timestamp, source file metadata (names, sizes, object counts)
   - Sticky top navigation bar with section links
   - Dark theme toggle button

2. **Executive Summary Dashboard**
   - Metric cards (grid layout): Total custom components, Components with direct equivalent, Partial equivalents, Gaps
   - Mini donut/pie charts showing recommendation distribution
   - Key findings callout box (e.g., "23 components have no native Entra equivalent")

3. **Dependency Overview**
   - Visual summary of dependency chains
   - Clickable cards for each major chain (MPR → WF → SR → MA)
   - Count of chains by complexity level

4. **Attribute Inventory**
   - Summary cards: Person attrs, Group attrs, Other, total custom
   - Searchable/sortable table with columns: Name, DataType, ObjectType, UsedIn (badges), Recommendation (short, 2-3 lines), Justification (short, 2-3 lines), Confidence
   - Filter by: ObjectType, Recommendation type, UsedIn context
   - Color-coded badges for recommendation type
   - **Clickable row → Expanded Detail Panel**: Shows full recommendation, all MPRs/Sets/Workflows that reference this attribute with their recommendations

5. **Migration Patterns (Management Policy Rules — MPR-centric)**
   - Main section. Renamed from "Management Policy Rules" — labeled "Migration Patterns" in the top nav.
   - Sub-tabs: Request MPRs | Set Transition MPRs | Disabled
   - Table columns: DisplayName, Type (Request/SetTrans), **Pattern badge(s)** (P0–P9 with color), ActionType, GrantRight, Recommendation (short), Confidence
   - **Clickable row → Expanded Detail Panel** with the v3.2 schematic:
     1. **Narrative (R1)** — Prose explaining what the MPR + Sets + Workflows + Sync Rules do together today in MIM. All GUIDs resolved to names/filters/activities/systems.
     2. **Scope** — Principal (set name + filter), Resource (set name + filter), Action, Granted attributes
     3. **Related components (progressive disclosure — collapsed by default)**:
        - ▸ Workflows (n) — each WF with phase, activities, triggered SR refs
        - ▸ Sync Rules (n) — each SR with direction, system, flow-rule count, jump link
        - ▸ Sets used (n) — each set with role and filter
        - ▸ Related MPRs sharing scope (n) — other MPRs with the same ResourceCurrentSet + ActionType
     4. **Entra ID Recommendation (feasibility-checked — R2)**:
        - Pattern ID and name
        - Target Entra capabilities
        - Feasibility verdict: Direct / Partial / Gap
        - Concrete implementation steps with resolved values
        - **Feasibility notes / limitations** — specific Entra constraints cited
        - Alternative if Gap — custom build approach

6. **Workflows (supporting context only — derived from MPR)**
   - Sub-tabs: Action | Authorization | Authentication
   - Table columns: DisplayName, Activities, HasEmbeddedScript, ReferencedAttributes, Recommendation (short summary from primary parent MPR), Confidence
   - **Clickable row → Expanded Detail Panel** with a **Usage Instances** table: one row per parent MPR showing phase, principal set, resource set, action, and a clickable jump-link to that MPR's recommendation. No independent recommendation block.
   - Workflows with no custom parent MPR are flagged "No custom parent MPR — verify before retiring"

7. **Sets (supporting context only — derived from MPR)**
   - Sub-tabs: Criteria-based | Manual | Mixed
   - Table columns: DisplayName, MembershipType, Filter excerpt, Used by (MPRs), Recommendation (short summary from primary parent MPR), Confidence
   - **Clickable row → Expanded Detail Panel** with a **Usage Roles** table: one row per parent MPR showing role (Principal / Resource / ResourceFinal / Transition), action, and a clickable jump-link to that MPR's recommendation. No independent recommendation block.

8. **Synchronization Rules (two-layer analysis)**
   - Table columns: DisplayName, Direction, ConnectedSystem, ObjectTypes, **Category badge** (MPR-triggered / Baseline / Unresolved / Unused), Flow-rule count, Recommendation (short), Confidence
   - Grouped by direction (Inbound / Outbound)
   - **Clickable row → Expanded Detail Panel**:
     - **Lifecycle Model** table (Direction, Connected/Metaverse object types, Projection, RelationshipCriteria, DisconnectRule, DeletionRule, Scope/ConnectorFilter, OutboundScopingFilter, Precedence)
     - **Triggering MPR(s)** table — each MPR that drives this SR with a jump-link
     - **Flow Rules** table — each flow with Source, Destination, Type (Direct/Expression/Constant/Conditional), Expression, **Entra Mapping recommendation**
     - **Full SR Recommendation** with feasibility notes

9. **Management Agents**
   - Table: DisplayName, MAType, ConnectedSystem, Direction
   - Links to related Sync Rules
   - **Clickable row → Expanded Detail Panel**: Shows related sync rules and their recommendations

10. **Migration Gaps & Risks**
    - Table of all components with Confidence = "No Native Equivalent" or "Gap"
    - Suggested custom implementation approach for each
    - Effort estimation: Low / Medium / High based on dependency count and script complexity

11. **Reference Links**
    - All documentation links organized by topic

12. **Footer**
    - Generation timestamp, disclaimer, version

#### Recommendation Display Pattern (applies to ALL component tables)

Every component table follows the same 3-tier information pattern:

1. **In-table columns** (always visible in the row):
   - `Recommendation` — 2-3 short lines summarizing WHAT to use in Entra ID (e.g., "Use Lifecycle Workflows with a Joiner template. Add an Access Package assignment task for provisioning.")
   - `Justification` — 2-3 short lines explaining WHY (e.g., "This MPR triggers provisioning via a Sync Rule. LCW supports event-driven triggers that map to the MPR's Create action type.")
   - `Confidence` — Badge: Direct Equivalent / Partial Equivalent / No Native Equivalent / Gap

2. **Expanded Detail Panel** (shown on row click, slides open below the row):
   - **Full Recommendation Title**: Bold heading describing the target Entra ID configuration
   - **Implementation Steps**: Numbered, actionable steps with specific configuration details:
     - For **Lifecycle Workflows**: Template type (Joiner/Mover/Leaver), trigger conditions (attribute-based or schedule), specific built-in tasks (Generate TAP, Send email, Add to group, Request access package assignment), custom task extension configuration
     - For **Logic Apps**: Required connectors and activities (HTTP action for Graph API, Office 365 Mail Send, Condition, Parse JSON, For Each), MIMWAL function-to-connector mapping, trigger type (HTTP for LCW custom task, Recurrence for batch)
     - For **Access Packages**: Approval policy parameters (stages, approvers, timeout, justification), requestor scope, access review settings, auto-assignment policies, resource roles, separation of duties
     - For **Administrative Units**: AU creation, dynamic membership, scoped role assignment, group self-service configuration
     - For **Custom Security Attributes**: Attribute set creation, RBAC role assignment, value configuration
     - For **Dynamic Groups**: XPath-to-rule translation patterns, supported operators, extension attribute usage
   - **Additional Details**: Best practices, limitations, and considerations for the specific pattern
   - **Related Components**: List of all dependent/connected components, each showing:
     - Component type badge + DisplayName as a **clickable link**
     - That component's short recommendation + confidence badge
     - Clicking the link **scrolls to and expands** that component's detail panel (cross-section navigation)

3. **Cross-Component Navigation** (JavaScript):
   - Every component row has a stable `data-id` attribute (format: `type-guid` or `attr-objectType-name`)
   - Related component names are clickable links (`<a class="cmp-link" data-target="componentId">`)
   - `navTo(id)` function: finds target row by data-id, removes table max-height constraint, scrolls into view, highlights briefly, auto-expands detail panel
   - Delegated click handler on `.cmp-link` elements prevents event bubbling to parent row
   - Accordion behavior: only one detail panel open at a time globally

#### Visual Design

- **Color Palette** (Microsoft Fluent-inspired):
  - Primary: `#0078d4` (blue)
  - Header/Nav: `#1a1a2e` (dark navy)
  - Success/Direct: `#107c10` (green)
  - Partial: `#ff8c00` (orange)
  - Gap/No Native: `#d13438` (red)
  - Review/Unknown: `#8764b8` (purple)
  - Background: `#faf9f8` (light gray)
  - Cards: `#ffffff` with subtle shadow

- **Confidence Badges**:
  - 🟢 Direct Equivalent — green badge
  - 🟠 Partial Equivalent — orange badge
  - 🔴 No Native Equivalent — red badge
  - 🟣 Review — purple badge
  - ⚫ N/A (disabled/retired) — gray badge

- **Component Type Badges**:
  - Blue: Request MPR, Custom Security Attributes, Criteria-based Set
  - Green: Schema Extension, Action Workflow, Dynamic Group
  - Purple: Set Transition MPR, Authorization Workflow, Governance
  - Orange: Authentication Workflow, "See Workflow" cross-ref
  - Red: Disabled, Embedded Script, Gap

- **Interactive Features**:
  - Client-side search boxes per table (JavaScript `filterTable()`)
  - Column sorting (click header to sort asc/desc)
  - Expandable dependency detail panels (click row to expand)
  - Sub-tab navigation within sections
  - Dark mode toggle (CSS custom properties)
  - "Jump to" links from cross-references
  - Export individual tables as CSV (JavaScript)

- **Layout**:
  - Sticky navigation bar
  - Metric cards in responsive CSS Grid
  - Tables with sticky headers, hover highlights, zebra striping
  - Scrollable table containers (max-height with overflow)
  - Responsive design (works on different screen sizes)
  - Print-friendly `@media print` styles

#### Performance Considerations for Report Generation

- Build HTML as string concatenation in phases (header → sections → footer)
- For tables > 500 rows, implement virtual scrolling or paginate (show first 100 + "Load more")
- Embed data as inline JavaScript object for client-side filtering (avoid DOM re-queries)
- Minify inline CSS where practical
- Use `[System.Text.StringBuilder]` for HTML concatenation performance

#### Report Output

```powershell
$ReportPath = "$OutputDir/MIM2EID-Migration-Report.html"
[System.IO.File]::WriteAllText($ReportPath, $htmlContent, [System.Text.Encoding]::UTF8)
Start-Process $ReportPath
```

---

## Troubleshooting

| Issue | Solution |
|---|---|
| XML file path not found | Verify the path exists and the file extension is `.xml` |
| XML is not a valid MIM export | Check that the file contains `<ExportObject>` elements with `<ResourceManagementObject>` |
| XOML is HTML-encoded | Decode HTML entities (`&lt;` → `<`, `&gt;` → `>`, `&amp;` → `&`, `&#xA;` → newline, `&quot;` → `"`) before parsing |
| No baseline files available | Use heuristic detection mode — built-in objects are identified by name patterns |
| Delta produces too many "Review" items | Refine heuristics or ask user for baseline files |
| Memory pressure on large XML (500MB+) | Ensure streaming XmlReader is used; avoid `[xml]` DOM parsing |
| Custom MIMWAL activities not recognized | Third-party activities outside MIMWAL namespace are out of scope — flag as "Custom Activity — Manual Review" |
| Dependency graph has orphan nodes | Some objects may reference GUIDs not present in the export — mark as "External Reference" |
| Report HTML is too large (>5MB) | Paginate large tables; consider splitting into multiple report files |
| Attribute appears in XOML but not in Schema | Mark as built-in; it may not be exported in the Schema file |
