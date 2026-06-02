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
version: 3.1.0
---

# MIM to Entra ID Migration Analyzer

Analyze MIM 2016 / FIM 2010 XML configuration exports, compute the delta against a baseline (only customizations), build a dependency graph across all components, and generate an interactive web-based migration report with per-component Entra ID recommendations.

## Key Principles

1. **Delta-only analysis** — Compare current config against baseline; only analyze customizations
2. **Single execution** — All parsing, transforms, and report generation in ONE PowerShell script
3. **Dependency chains** — Track full component relationships (MPR → WF → SR → MA)
4. **Confidence levels** — Each recommendation is rated: Direct Equivalent, Partial Equivalent, No Native Equivalent, or Gap
5. **Interactive report** — Modern HTML with search, sort, expandable dependency panels
6. **Cross-component context-aware recommendations** — Every recommendation is built by first gathering ALL related components (MPRs, Workflows, Sets, Sync Rules, Attributes), understanding what they collectively do, and THEN providing a specific recommendation based on the full picture. Recommendations must NEVER use generic language like "check", "review", "identify", "configure based on", or "consult with" — every conditional must be resolved at code time using the available data, stating actual values (names, filters, attributes, targets)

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

### Step 3: Recommendation Logic

#### 3a. Attribute Recommendations

| Condition | Recommendation | Confidence |
|---|---|---|
| Person attribute + Used in MPR to grant permissions (`UsedInRequestMPR` = Yes AND the MPR has `GrantRight` = True) | **Custom Security Attribute** — supports granular RBAC permissions; can control who reads/writes per attribute set | Direct Equivalent |
| Person attribute + Used in Set with dynamic membership (`UsedInSetFilter` = Yes AND Set is criteria-based) | **On-Premises Extension Attribute** (if synced from AD) or **Schema Extension Attribute** — both can be used in Dynamic Group membership rules | Direct Equivalent |
| Person attribute + not used in MPR or Set filter | **Schema Extension Attribute** via Microsoft Graph | Direct Equivalent |
| Group attribute + Used in Set filter | **Schema Extension Attribute** — can be used in dynamic membership rules for Administrative Units | Partial Equivalent |
| Group attribute + not in filter | **Schema Extension Attribute** via Microsoft Graph | Direct Equivalent |
| Custom MIM object type (no Entra equivalent) | **External Repository** (Cosmos DB, Azure SQL, Dataverse) | No Native Equivalent |
| Built-in standard attribute | **Built-in Entra ID property** — no migration needed | Direct Equivalent |

#### 3b. Management Policy Rule Recommendations (Context-Aware)

All MPR recommendations resolve actual component names, Set filters, WF activities, and SR targets. The engine never outputs generic "check" or "review" language — every conditional is resolved from the data.

**Request MPRs with Grant Permissions + NO Workflows:**

These MPRs purely control who can read/write what attributes on which objects. The recommendation depends on the **target object type** and the **requestor set**:

| Target & Scenario | Recommendation | Confidence |
|---|---|---|
| **Users/Groups** — Update/Delete operations | **Entra Portal + Administrative Units** — Scope permissions using AUs that mirror the MPR's requestor set. Assign directory roles scoped to the AU. | Partial Equivalent |
| **Groups** — Requestor set = Group Owners | **MyGroups Portal + Self-Service Group Management Policy** — Enable "Owners can manage group membership requests in MyGroups". Note: if the group's Source of Authority is AD on-premises, it must be flipped to Entra ID cloud mastery first. | Direct Equivalent |
| **Other object types** (custom MIM objects) | **Custom UI with Power Automate** — Build a Power App or Logic App front-end with custom authorization logic. No native Entra equivalent exists. | No Native Equivalent |

**Request MPRs with Action Workflows:**

Analyze the linked workflow to determine the full chain:

| Workflow Action | Recommendation | Confidence |
|---|---|---|
| WF adds Sync Rule to scope (provisioning trigger) | **Lifecycle Workflow** — The MPR action type determines the LCW template (Joiner if Create, Mover if Modify, Leaver if Delete). The WF tasks map to LCW tasks: adding an SR ≈ adding user to an Access Package that manages that application. | Partial Equivalent |
| WF does Notification or MIMWAL custom activities | **Lifecycle Workflow with custom task extensions** — Use LCW with built-in email task for notifications, or custom task extension (calling a Logic App) for complex MIMWAL activities. | Partial Equivalent |
| WF updates attributes on target | **Lifecycle Workflow built-in task** (e.g., "Run a custom task extension") or **Logic App** with Graph API PATCH | Direct Equivalent |
| WF creates/deletes resources | **Lifecycle Workflow** (Joiner/Leaver template) | Direct Equivalent |

**Request MPRs with Authorization/Approval Workflows:**

| What is being authorized | Recommendation | Confidence |
|---|---|---|
| Access to a group or application | **Entitlement Management / Access Packages** with approval policies | Direct Equivalent |
| User lifecycle change (create/modify/delete user) | **GAP — Not currently supported in Entra ID** — User CRUD approval requires a custom solution (Power Automate approval flow + Graph API) | No Native Equivalent |
| Group lifecycle change (create/delete group) | **GAP — Not currently supported in Entra ID** — Group CRUD approval requires custom solution | No Native Equivalent |

**Set Transition MPRs:**

| Scenario | Recommendation | Confidence |
|---|---|---|
| Has Action Workflows | **Lifecycle Workflows** (event-driven) or **Logic App** triggered by dynamic group membership change | Partial Equivalent |
| No Workflows (scope-only) | **Dynamic Groups** or **Dynamic Administrative Units** — Set membership criteria maps to dynamic group/AU rules | Direct Equivalent |

**Disabled MPRs:**

| Scenario | Recommendation | Confidence |
|---|---|---|
| Disabled | Evaluate for retirement — likely not needed in Entra ID | N/A |

**Authentication MPRs:**

| Scenario | Recommendation | Confidence |
|---|---|---|
| AuthN MPR with Authentication Workflows | **Conditional Access + Authentication Strengths** — Map AuthN WFs to CA policies with MFA/FIDO2/Passkey requirements. Scope from resolved PrincipalSet filter. Actual AuthN WF names are listed in the recommendation. | Direct Equivalent |

**Authorization/Approval MPRs (detailed):**

The engine resolves the actual approval WF names from the MPR's AuthorizationWorkflows GUIDs and includes them in the recommendation. For each approval step, the principal set and resource scope are resolved to actual Set names and filters.

#### 3c. Workflow Recommendations (Context-Aware — Parent MPR Resolved)

Every workflow recommendation resolves its parent MPR context (trigger, scope, target object type) and uses actual data — never generic placeholders. The engine:

1. Finds all MPRs referencing this WF (as ActionWorkflows or AuthorizationWorkflows)
2. Resolves the parent MPR's ResourceCurrentSet to get scope filter and target object type
3. Determines LCW template from MPR ActionType (Create→Joiner, Delete→Leaver, Modify→Mover)
4. If target object type is non-standard (not Person/Group), routes to external repository pattern

| MIM/MIMWAL Pattern | Entra ID Equivalent | Confidence |
|---|---|---|
| **RunPowerShellScript** (data sync/update) | **Lifecycle Workflow custom task extension** or **Logic App** with Graph API. LCW template derived from parent MPR action type. | Partial Equivalent |
| **RunPowerShellScript** (remote execution) | **Azure Automation Runbook** or **Azure Function** | Partial Equivalent |
| **UpdateResources** (set attribute on Entra object) | **LCW built-in task** or **Graph API** PATCH. LCW trigger and scope resolved from parent MPR Set filter. | Direct Equivalent |
| **UpdateResources** (set attribute on custom object) | **Logic App** targeting external repository. Not Graph API — custom objects don't exist in Entra. | No Native Equivalent |
| **CreateResource** (provision Entra object) | **LCW Joiner flow**. Scope from parent MPR ResourceCurrentSet filter. | Direct Equivalent |
| **CreateResource** (provision custom object) | **Custom UI (Power Apps)** + Logic App targeting external repository. | No Native Equivalent |
| **DeleteResources** (deprovision Entra object) | **LCW Leaver flow** (disable → delete). Scope from parent MPR Set filter. | Direct Equivalent |
| **DeleteResources** (deprovision custom object) | **Custom UI** + Logic App targeting external repository. | No Native Equivalent |
| **GenerateUniqueValue** | **Inbound Provisioning API** expression with `SelectUniqueValue()` | Direct Equivalent |
| **SendEmailNotification** | **LCW email task** or **Logic App** Office 365 connector. Subject/recipients extracted from WF XOML or inferred from parent MPR context. | Direct Equivalent |
| **RequestApproval / ApprovalActivity** | **Entitlement Management** approval policies. Approver resolved from WF XOML (manager or specific group). Principal Set from parent MPR resolved to AP requestor scope. | Direct Equivalent |
| **AddDelay** | **Logic App Delay** action or **LCW scheduled triggers** | Direct Equivalent |
| **AuthenticationGateActivity** | **Conditional Access** + **Authentication Methods** | Direct Equivalent |
| **AddToSynchronizationRuleScope** | **LCW task: Add user to Access Package**. SR targets resolved (ConnectedSystem, ObjectType). LCW template from parent MPR. Scope from Set filter. | Partial Equivalent |
| **FunctionActivity** (MIMWAL) | **LCW Custom Task Extension (Logic App)**. LCW template from parent MPR action type. Logic App implements equivalent business logic. | Partial Equivalent |

#### 3d. Synchronization Rule Recommendations

| Direction + Source | Recommendation | Confidence |
|---|---|---|
| Inbound from AD | **Entra Connect Sync** / **Cloud Sync** | Direct Equivalent |
| Inbound from HR (SQL, LDAP) | **Entra Inbound Provisioning API** | Direct Equivalent |
| Inbound from ECMA connector | **ECMA Connector Host** or **Inbound Provisioning API** | Partial Equivalent |
| Outbound to AD | **Entra Connect Sync writeback** / **Cloud Sync writeback** | Direct Equivalent |
| Outbound to external system | **Outbound Provisioning (SCIM)** or **Logic App** | Partial Equivalent |
| Cross-forest / cross-tenant | **Cross-Tenant Synchronization** | Direct Equivalent |

#### 3e. Set Recommendations (Context-Aware — MPR-Driven)

Set recommendations are determined by analyzing HOW the Set is used across all MPRs, not just by membership type. For each Set, the engine:

1. Finds ALL MPRs referencing the Set (as PrincipalSet, ResourceCurrentSet, or ResourceFinalSet)
2. Classifies each MPR by usage pattern (permission grant, action WF, approval, transition, principal-only)
3. Resolves related Workflows, Sync Rules, attributes, and approver names
4. Routes the recommendation based on the dominant usage pattern

| Dominant MPR Usage | Target Object | Recommendation | Confidence |
|---|---|---|---|
| Custom/non-standard object type in XPath filter | N/A | **Custom UI (Power Platform)** — Build Power Apps canvas app connected to Dataverse or Azure SQL. Implement RBAC matching original requestor scope. Add Power Automate flows for triggered workflows. | No Native Equivalent |
| Action Workflow MPRs (Set used as scope for WFs) | Any | **Lifecycle Workflow Execution Condition** — Translate Set XPath filter to LCW execution condition. Map WF activities: UpdateResources→Graph PATCH, SendEmail→Email task, AddToSyncRuleScope→Access Package assignment. | Partial Equivalent |
| Permission Grant MPRs on Person/User with **custom** attributes | Person | **Custom Security Attributes (scoped RBAC)** — Create CSA attribute set for the custom attrs. Assign 'Attribute Assignment Administrator' role to the requestor group(s), scoped to the CSA set. | Partial Equivalent |
| Permission Grant MPRs on Person/User with **built-in** attributes only | Person | **Administrative Unit (scoped roles)** — Create dynamic or static AU matching the Set filter. Assign 'User Administrator' to requestor group(s), scoped to the AU. | Partial Equivalent |
| Permission Grant MPRs on non-Person objects (Group, etc.) | Group/Other | **Custom UI (Power Platform)** — Entra scoped roles don't cover granular attribute permissions on non-User objects. Build Power Apps with Graph API and RBAC matching original requestor scope. | No Native Equivalent |
| Authorization/Approval Workflow MPRs | Any | **Access Package (requestor/resource scope)** — Create AP with Dynamic Group matching Set filter. Replicate approval from the resolved AuthZ WF names as AP approval stages. Enable access reviews. | Direct Equivalent |
| Set Transition MPRs with no action WFs | Any | **Dynamic Security Group** — Pure scope gate. Translate XPath filter to Entra dynamic membership rule. Assign downstream access or roles to this group. | Direct Equivalent |
| Principal-only (requestor scope in MPRs) | Any | **Security Group (requestor scope)** — Create dynamic or static Security Group. Use for Entra role assignments (scoped to AUs if needed), Access Package requestor policies, or Conditional Access targeting. | Direct Equivalent |
| Not referenced by any active MPR | Any | **Dynamic or Static Security Group (standalone)** — Evaluate for retirement. If criteria-based, translate to dynamic group. If manual, convert to static group or retire. | Review |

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

5. **Management Policy Rules**
   - Sub-tabs: Request MPRs | Set Transition MPRs | Disabled
   - Searchable table: DisplayName, ActionType, GrantRight, PrincipalSet, Target, Linked Workflows, Recommendation (short), Justification (short), Confidence
   - **Row columns "Recommendation" and "Justification"**: Each shows 2-3 concise lines summarizing the recommendation and why
   - **Clickable row → Expanded Detail Panel**: Clicking a row opens a detail panel below it showing:
     - **Full Recommendation**: Complete detailed recommendation (paragraph form) for this component
     - **Related Components**: List of all dependent/related components (workflows, sets, attributes, sync rules) with their own short recommendation and confidence badge
     - "Jump to" links for each related component that scroll to its row in the corresponding table
   - "See Workflow" links that scroll to the linked workflow row

6. **Workflows**
   - Sub-tabs: Action | Authorization | Authentication
   - Searchable table: DisplayName, Activities, HasEmbeddedScript, ReferencedAttributes, Recommendation (short), Justification (short), Confidence
   - **Row columns**: Recommendation = 2-3 lines of what to use in Entra; Justification = 2-3 lines of why
   - **Clickable row → Expanded Detail Panel**: Shows full recommendation, XOML activity breakdown, and related MPRs/Sets/SyncRules that reference this workflow with their recommendations
   - Red badge on embedded scripts

7. **Sets**
   - Sub-tabs: Criteria-based | Manual | Mixed
   - Searchable table: DisplayName, MembershipType, Filter excerpt, Used by (MPRs), Recommendation (short), Justification (short), Confidence
   - **Clickable row → Expanded Detail Panel**: Shows full recommendation, filter details, and list of MPRs that use this set with their recommendations

8. **Synchronization Rules**
   - Table: DisplayName, Direction, ConnectedSystem, ObjectTypes, Precedence, Recommendation (short), Justification (short), Confidence
   - Grouped by direction (Inbound / Outbound)
   - **Clickable row → Expanded Detail Panel**: Shows full recommendation, flow rules, and related MA + Workflows that add this SR to scope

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
